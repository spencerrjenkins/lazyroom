import Foundation
import simd

enum CatPattern: String, Codable, CaseIterable, Identifiable {
    case solid, tabby, tuxedo, calico, siamese, spotted
    var id: String { rawValue }
    var label: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
}

enum CatAccessory: String, Codable, CaseIterable, Identifiable {
    case none, bell, bow, partyHat, crown, wizardHat
    var id: String { rawValue }
    var label: String {
        switch self {
        case .none: return "Just a collar"
        case .bell: return "Bell"
        case .bow: return "Bow tie"
        case .partyHat: return "Party hat"
        case .crown: return "Crown"
        case .wizardHat: return "Wizard hat"
        }
    }
}

enum CatPersonality: String, Codable, CaseIterable, Identifiable {
    case clingy, lazy, curious, zoomies
    var id: String { rawValue }
    var label: String {
        switch self {
        case .clingy: return "Clingy (stays right beside you)"
        case .lazy: return "Lazy (naps whenever it can)"
        case .curious: return "Curious (wanders off to look at things)"
        case .zoomies: return "Zoomies (3 a.m. energy, all day)"
        }
    }
    var speed: Float {
        switch self {
        case .clingy: return 3.6
        case .lazy: return 2.6
        case .curious: return 3.2
        case .zoomies: return 5.0
        }
    }
    var followDistance: Float { self == .clingy ? 0.8 : self == .lazy ? 2.2 : 1.4 }
    var napAfter: Float { self == .lazy ? 10 : self == .zoomies ? 45 : 25 }
}

/// A companion paired to a player. It travels with the avatar profile, so everyone sees it.
struct CatProfile: Codable, Equatable {
    var name = "Mochi"
    var fur = RGB(hex: 0xE8A25C)
    var accent = RGB(hex: 0x9C5A28)
    var eyes = RGB(hex: 0x62C462)
    var collar = RGB(hex: 0xE2574C)
    var pattern = CatPattern.tabby
    var accessory = CatAccessory.bell
    var personality = CatPersonality.curious
    var size: Float = 1

    func sanitized() -> CatProfile {
        var c = self
        c.name = name.limited(16)
        if c.name.isEmpty { c.name = "Cat" }
        c.fur = fur.sanitized(); c.accent = accent.sanitized(); c.eyes = eyes.sanitized(); c.collar = collar.sanitized()
        c.size = size.isFinite ? min(max(size, 0.6), 1.6) : 1
        return c
    }
}

/// Client-side state of a cat. Each Mac runs its own copy from the owner's position: a cat's
/// exact steps don't matter, and this costs no network traffic at all.
final class CatState {
    enum Mode { case follow, idle, wander, nap, zoom, lap, onTable }
    let owner: UInt32
    var pos: SIMD3<Float>
    var yaw: Float = 0
    var mode = Mode.idle
    var modeUntil: Double = 0
    var target = SIMD2<Float>(0, 0)
    var phase: Float = 0
    var moving = false
    var idleTime: Float = 0
    var stuckTime: Float = 0      // chasing its person, getting nowhere
    var hearts: Double = 0        // last petted
    var bubbleText: String?
    var bubbleUntil: Double = 0
    var bubbleKey = ""
    var bubbleLabel: LabelTexture?
    var nameLabel: LabelTexture?
    var nameKey = ""
    var rng: SplitMix64

    init(owner: UInt32, pos: SIMD3<Float>) {
        self.owner = owner
        self.pos = pos
        rng = SplitMix64(seed: UInt64(owner) &* 0x9E37_79B9 &+ 77)
    }
}
