import AppKit
import Foundation
import simd

/// What makes a room a generated chase arena. Like mazes, it's ordinary furniture underneath.
struct ArenaInfo: Codable, Equatable {
    var seed: UInt32
    var size: Int
}

enum ArenaSize: Int, CaseIterable, Identifiable {
    case small = 18, medium = 24, large = 30
    var id: Int { rawValue }
    var label: String {
        switch self {
        case .small: return "Small (18 m, nowhere to hide)"
        case .medium: return "Medium (24 m)"
        case .large: return "Large (30 m, room to run)"
        }
    }
}

let kChaseGraceSeconds: Double = 3
let kLurkerStartSpeed: Float = 4.3
let kLurkerTopSpeed: Float = 6.3
let kLurkerRampSeconds: Float = 180
let kLurkerCatchRadius: Float = 0.62
let kLurkerExtraEvery: Double = 30
let kLurkerMax = 8
let kSprintStaminaSeconds: Float = 6
let kDrinkBonusSeconds: Double = 5
let kDrinkRespawnSeconds: Double = 20   // an emptied stand gets a new can after this long
let kLurkerFaces = 5

/// Builds chase arenas out of furniture: scattered cover you can run around, low walls to jump
/// over (lurkers have to go around), and crawl gaps only a crouching player fits through.
enum ArenaGenerator {
    static func makeRoom(id: UInt32 = randomID(), name: String, size: ArenaSize, seed: UInt32 = UInt32.random(in: 1...UInt32.max)) -> Room {
        var rng = SplitMix64(seed: UInt64(seed) &* 0x2545_F491_4F6C_DD1D ^ 0x13C6_EF37_2FE9_4F82)
        let W = Float(size.rawValue)
        let cell: Float = 3
        let n = Int(W / cell)
        var items: [RoomItem] = []
        func add(_ k: FurnitureKind, _ p: SIMD2<Float>, rot: Int = 0, color: RGB? = nil) {
            items.append(RoomItem(id: randomID(), kind: k, x: p.x, z: p.y, rot: rot, color: color ?? k.spec.defaultColor))
        }
        let neon = RGB(hex: 0x1E1B2E)
        add(.mazeStart, .zero)
        var drinks: [SIMD2<Float>] = []
        var fog = 0
        for j in 0..<n {
            for i in 0..<n {
                let c = SIMD2(-W / 2 + (Float(i) + 0.5) * cell, -W / 2 + (Float(j) + 0.5) * cell)
                if simd_length(c) < cell * 1.2 { continue }   // a clear plaza around the start pad
                let horizontal = Bool.random(using: &rng)
                let rot = horizontal ? 0 : 1
                let along: SIMD2<Float> = horizontal ? [1, 0] : [0, 1]
                let across: SIMD2<Float> = horizontal ? [0, 1] : [1, 0]
                switch Int.random(in: 0..<100, using: &rng) {
                case 0..<14:
                    for dx: Float in [-0.8, 0.8] { for dz: Float in [-0.8, 0.8] { add(.mazePillar, c + SIMD2(dx, dz), color: RGB(hex: 0x3A2F5C)) } }
                case 14..<32:   // an L of solid wall
                    add(.arenaWallPiece, c - along * 0.63, rot: rot, color: neon)
                    add(.arenaWallPiece, c + along * 0.63, rot: rot, color: neon)
                    add(.arenaWallPiece, c + along * 1.0 + across * 0.74, rot: 1 - rot, color: neon)
                case 32..<52:   // low walls: jump over them, lurkers must go around
                    add(.lowWall, c - along * 0.63, rot: rot)
                    add(.lowWall, c + along * 0.63, rot: rot)
                case 52..<64:   // a wall you can only get through crouching
                    add(.arenaWallPiece, c - along * 0.63, rot: rot, color: neon)
                    add(.crawlWall, c + along * 0.63, rot: rot, color: neon)
                case 64..<72:   // parkour: a table to hop up on
                    add(.diningTable, c, rot: rot, color: RGB(hex: 0x4A4E5A))
                case 72..<78:
                    add(.kitchenCounter, c, rot: rot, color: RGB(hex: 0x4A4E5A))
                case 78..<82:
                    if fog < 3 { add(.fogMachine, c, rot: rot); fog += 1 } else { add(.lamp, c, color: RGB(hex: 0xFF4A4A)) }
                case 82..<86:
                    add(.lamp, c, color: RGB(hex: 0xFF4A4A))
                default:
                    drinks.append(c)
                }
            }
        }
        drinks.shuffle(using: &rng)
        for p in drinks.prefix(size == .small ? 4 : size == .medium ? 7 : 10) { add(.energyDrink, p) }
        var room = Room(id: id, name: name, width: W, depth: W, wallColor: RGB(hex: 0x3A1E2C), floorColor: RGB(hex: 0x2A2A33), items: items)
        room.arena = ArenaInfo(seed: seed, size: size.rawValue)
        return room
    }

    /// Where lurkers appear: the free spot of each corner region, far from everyone.
    static func spawnPoints(_ room: Room, grid: NavGrid) -> [SIMD2<Float>] {
        let h = room.width / 2 - 0.8
        return [SIMD2<Float>(-h, -h), SIMD2(h, -h), SIMD2(-h, h), SIMD2(h, h), SIMD2(0, -h), SIMD2(0, h), SIMD2(-h, 0), SIMD2(h, 0)]
            .compactMap { p in grid.nearestFree(p).map(grid.center) }
    }
}

extension FurnitureKind {
    /// The solid wall arena layouts use.
    static var arenaWallPiece: FurnitureKind { .arcadeWall }
}

/// The lurkers' faces: original, flat, deliberately awful, drawn with Core Graphics so they
/// work both as billboards in the world and as the full-screen jump scare.
enum LurkerArt {
    private static var cache: [Int: CGImage] = [:]

    static func image(_ face: Int, pixels: Int = 512) -> CGImage? {
        let f = abs(face) % kLurkerFaces
        if pixels == 512, let c = cache[f] { return c }
        let S = CGFloat(pixels)
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: pixels * 4, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        else { return nil }
        ctx.scaleBy(x: S / 100, y: S / 100)
        func color(_ hex: UInt32) -> CGColor {
            CGColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
        }
        func oval(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ c: UInt32) {
            ctx.setFillColor(color(c)); ctx.fillEllipse(in: CGRect(x: x - w / 2, y: y - h / 2, width: w, height: h))
        }
        func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ c: UInt32) {
            ctx.setFillColor(color(c)); ctx.fill(CGRect(x: x, y: y, width: w, height: h))
        }
        func teeth(_ x0: CGFloat, _ x1: CGFloat, _ y: CGFloat, _ h: CGFloat, count: Int, down: Bool = true) {
            ctx.setFillColor(color(0xF8F4E6))
            let w = (x1 - x0) / CGFloat(count)
            for i in 0..<count {
                let x = x0 + CGFloat(i) * w
                ctx.move(to: CGPoint(x: x, y: y)); ctx.addLine(to: CGPoint(x: x + w, y: y)); ctx.addLine(to: CGPoint(x: x + w / 2, y: y + (down ? -h : h)))
                ctx.closePath(); ctx.fillPath()
            }
        }
        // (y is up.) Each face: a torn paper head, mismatched eyes, a mouth with opinions.
        switch f {
        case 0:   // Grinning Gary: all teeth
            oval(50, 50, 94, 94, 0xF3D34A)
            oval(30, 66, 24, 30, 0xFFFFFF); oval(31, 62, 7, 7, 0x000000)
            oval(70, 68, 30, 22, 0xFFFFFF); oval(76, 70, 5, 5, 0x000000)
            oval(50, 30, 68, 34, 0x1A0508)
            teeth(18, 82, 45, 13, count: 8); teeth(22, 78, 14, 11, count: 7, down: false)
        case 1:   // The Accountant: tiny glasses, huge disappointment
            rect(8, 6, 84, 88, 0x7FA6C9)
            oval(34, 62, 22, 22, 0xFFFFFF); oval(66, 62, 22, 22, 0xFFFFFF)
            oval(34, 58, 8, 8, 0x000000); oval(66, 58, 8, 8, 0x000000)
            ctx.setStrokeColor(color(0x101014)); ctx.setLineWidth(3)
            ctx.strokeEllipse(in: CGRect(x: 22, y: 50, width: 24, height: 24)); ctx.strokeEllipse(in: CGRect(x: 54, y: 50, width: 24, height: 24))
            ctx.stroke(CGRect(x: 46, y: 62, width: 8, height: 0.1))
            oval(50, 24, 14, 26, 0x220A0A)
        case 2:   // Soup Face: melting, sad, fast
            oval(50, 56, 88, 76, 0xC23B6C)
            for (x, h) in [(16.0, 44.0), (32, 30), (54, 48), (74, 34), (88, 42)] as [(CGFloat, CGFloat)] { rect(x - 6, 8, 12, h, 0xC23B6C) }
            oval(32, 66, 18, 26, 0x000000); oval(68, 66, 18, 26, 0x000000)
            oval(30, 72, 6, 8, 0xFFFFFF); oval(66, 72, 6, 8, 0xFFFFFF)
            oval(50, 34, 36, 22, 0x2A0612)
        case 3:   // Mr. Static: an old TV that has seen you
            rect(6, 6, 88, 88, 0x2B2B2F)
            var r = SplitMix64(seed: 4242)
            for _ in 0..<420 {
                let g = UInt32.random(in: 60...240, using: &r)
                rect(CGFloat.random(in: 10...88, using: &r), CGFloat.random(in: 10...88, using: &r), 2.4, 2.4, g << 16 | g << 8 | g)
            }
            oval(50, 58, 40, 40, 0xE01B24); oval(50, 58, 24, 24, 0xFFFFFF); oval(50, 58, 12, 12, 0x000000)
            rect(26, 20, 48, 8, 0x000000)
        default:  // Big Baby: terrifyingly happy
            oval(50, 50, 94, 94, 0xFFC2B0)
            oval(14, 52, 16, 22, 0xF0A58F); oval(86, 52, 16, 22, 0xF0A58F)
            oval(32, 64, 12, 18, 0x000000); oval(68, 64, 12, 18, 0x000000)
            oval(20, 42, 16, 10, 0xFF8C82); oval(80, 42, 16, 10, 0xFF8C82)
            oval(50, 27, 54, 28, 0x6A0E1E); oval(50, 18, 28, 12, 0xF06A78)
            rect(36, 36, 8, 7, 0xFFFFFF); rect(56, 36, 8, 7, 0xFFFFFF)
        }
        guard let img = ctx.makeImage() else { return nil }
        if pixels == 512 { cache[f] = img }
        return img
    }
}
