import AppKit
import SwiftUI
import simd

/// Protocol version; clients and hosts must match.
let kProtocolVersion = 6   // 2: toys + effects, 3: mazes, races, drones, emote sequence bit, 4: real jumps, stances, computers, pool, cooking, cats, chase arenas, 5: parkour, laser tag, CPU players, 6: skipping results, ending and restarting laser tag
let kDefaultPort: UInt16 = 47474
let kServiceType = "_lazyroom._tcp"

/// sRGB color with 0...1 components. Colors are used directly in the
/// (non-sRGB) framebuffer, which keeps the shading math trivial.
struct RGB: Codable, Hashable {
    var r: Float
    var g: Float
    var b: Float

    init(_ r: Float, _ g: Float, _ b: Float) {
        self.r = r; self.g = g; self.b = b
    }

    init(hex: UInt32) {
        r = Float((hex >> 16) & 0xFF) / 255
        g = Float((hex >> 8) & 0xFF) / 255
        b = Float(hex & 0xFF) / 255
    }

    init(_ color: Color) {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? .gray
        r = Float(ns.redComponent); g = Float(ns.greenComponent); b = Float(ns.blueComponent)
    }

    var color: Color { Color(.sRGB, red: Double(r), green: Double(g), blue: Double(b), opacity: 1) }
    var v3: SIMD3<Float> { SIMD3(r, g, b) }

    func scaled(_ f: Float) -> RGB { RGB(min(r * f, 1), min(g * f, 1), min(b * f, 1)) }

    /// Makes values from the network safe to use.
    func sanitized() -> RGB {
        func c(_ v: Float) -> Float { v.isFinite ? min(max(v, 0), 1) : 0.5 }
        return RGB(c(r), c(g), c(b))
    }
}

extension Binding where Value == RGB {
    var asColor: Binding<Color> {
        Binding<Color>(get: { wrappedValue.color }, set: { wrappedValue = RGB($0) })
    }
}

enum Emote: UInt8, CaseIterable {
    case none = 0, wave, jump, dance, sit

    var duration: Double? {
        switch self {
        case .wave: return 2.0
        case .jump: return 0.8
        case .dance: return 4.0
        case .none, .sit: return nil
        }
    }
}

/// Avatar position/orientation as sent over the wire (17 bytes).
struct Pose: Codable, Equatable {
    var x: Float = 0
    var y: Float = 0
    var z: Float = 0
    var yaw: Float = 0
    var flags: UInt8 = 0

    var walking: Bool { flags & 1 != 0 }
    var emote: Emote { Emote(rawValue: (flags >> 1) & 7) ?? .none }
    /// Flips every time a new emote starts, so a second jump right after the
    /// first one is seen as a new jump (the emote value alone would look unchanged).
    var emoteSeq: Bool { flags & 0x10 != 0 }

    var crouching: Bool { flags & 0x20 != 0 }
    var sprinting: Bool { flags & 0x40 != 0 }

    static func flags(walking: Bool, emote: Emote, seq: Bool = false, crouching: Bool = false, sprinting: Bool = false) -> UInt8 {
        (walking ? 1 : 0) | (emote.rawValue << 1) | (seq ? 0x10 : 0) | (crouching ? 0x20 : 0) | (sprinting ? 0x40 : 0)
    }

    func sanitized() -> Pose {
        func c(_ v: Float, _ lim: Float) -> Float { v.isFinite ? min(max(v, -lim), lim) : 0 }
        // Parkour courses go on for a very long way, and some way up.
        return Pose(x: c(x, 50), y: c(y, 60), z: c(z, 100_000), yaw: c(yaw, 100), flags: flags & 0x7F)
    }
}

func randomID() -> UInt32 { UInt32.random(in: 1...UInt32.max) }

extension String {
    /// Makes text from anywhere (the network, the save file, a text field) safe to show:
    ///  - at most `n` characters, and at most 8·n Unicode scalars in total,
    ///  - no control characters (newlines, escapes, NUL…),
    ///  - no bidirectional overrides/isolates, which can make a name display as something
    ///    else entirely ("evil\u{202E}kcap" shows as "evilpack"),
    ///  - no pile-ups of combining marks ("Zalgo" text), which are slow to lay out and draw
    ///    far outside their line. Emoji sequences (ZWJ, skin tones, variation selectors,
    ///    flag tags) are kept intact.
    func limited(_ n: Int) -> String { cleaned(n) }

    /// What a name looks like, roughly: without case, accents, spaces, invisible characters or which alphabet it's from.
    var lookalikeKey: String {
        let swapped = String(lowercased().map { Self.twins[$0] ?? $0 })
        let latin = (swapped.applyingTransform(.toLatin, reverse: false) ?? swapped).folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        let blanks: Set<UInt32> = [0x2800, 0x3164, 0x115F, 0x1160, 0xFFA0, 0x200D, 0x034F]
        return String(String.UnicodeScalarView(latin.unicodeScalars.filter {
            !blanks.contains($0.value) && !$0.properties.isWhitespace && !$0.properties.isVariationSelector && !$0.properties.isDefaultIgnorableCodePoint
        })).lowercased()
    }

    /// Letters (Cyrillic, Greek, and Latin ones in some fonts) drawn just like other letters.
    private static let twins: [Character: Character] = Dictionary(uniqueKeysWithValues: zip("авекмнорстухіјѕԁһαεικνορτυχ01i|", "abekmhopctyxljsdhaelkvoptyxolll"))

    private func cleaned(_ n: Int) -> String {
        var out = String.UnicodeScalarView()
        var total = 0
        var marksInARow = 0
        var looked = 0
        for sc in unicodeScalars {
            // Skipped characters count too: a megabyte of invisible ones is not worth reading to the end.
            looked += 1
            if total >= n * 8 || looked > n * 16 + 64 { break }
            let v = sc.value
            let cat = sc.properties.generalCategory
            if cat == .control || cat == .lineSeparator || cat == .paragraphSeparator || cat == .surrogate || cat == .unassigned { continue }
            if (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) || v == 0x200E || v == 0x200F || v == 0x061C { continue }
            if cat == .format && v != 0x200D && !(0xE0020...0xE007F).contains(v) { continue }   // keep ZWJ and emoji tags
            if cat == .nonspacingMark || cat == .enclosingMark {
                let emojiPart = (0xFE00...0xFE0F).contains(v) || v == 0x20E3
                if !emojiPart {
                    marksInARow += 1
                    if marksInARow > 3 { continue }
                }
            } else {
                marksInARow = 0
            }
            out.append(sc)
            total += 1
        }
        let t = String(out).trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count > n ? String(t.prefix(n)) : t
    }
}

extension Double {
    /// Non-finite and absurd values from the network become something harmless.
    func clamped(_ lo: Double, _ hi: Double) -> Double { isFinite ? Swift.min(Swift.max(self, lo), hi) : lo }
}
