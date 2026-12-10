import Foundation
import simd

/// An endless parkour course. Nothing about it is stored except this: every Mac builds the same
/// platforms from the same seed, as far ahead as anyone gets.
struct ParkourInfo: Codable, Equatable {
    var seed: UInt32
    var level: Int          // 1...10
    var ramp: Bool          // gets harder the farther you go

    static let levels = 1...10
    func sanitized() -> ParkourInfo { ParkourInfo(seed: seed, level: min(max(level, 1), 10), ramp: ramp) }

    static func levelName(_ l: Int) -> String {
        switch l {
        case ...2: return "Stroll"
        case 3...4: return "Easy"
        case 5...6: return "Tricky"
        case 7...8: return "Hard"
        case 9: return "Brutal"
        default: return "Unreasonable"
        }
    }
}

let kParkourLives = 3
let kParkourCheckpointEvery = 8
let kParkourFallDepth: Float = 5
let kParkourMaxMeters: Float = 90_000   // a Float still has centimeters there; about 4½ hours of sprinting
let kParkourStandHeight: Float = 1.6
let kParkourCrouchHeight: Float = 1.0
let kParkourBounce: Float = 8.4
let kSkyColor = SIMD3<Float>(0.50, 0.70, 0.92)

struct ParkourBlock {
    enum Kind: UInt8 { case platform, start, checkpoint, beam, hurdle, gate, mover, bouncer, crumble }
    var stage: Int
    var kind: Kind
    var center: SIMD3<Float>
    var half: SIMD3<Float>
    var sway: Float = 0          // movers: how far sideways
    var period: Float = 4
    var phase: Float = 0

    var top: Float { center.y + half.y }
    var bottom: Float { center.y - half.y }
    var standable: Bool { kind != .gate }

    /// Where it is at course time `t` (only movers move, sideways).
    func offset(_ t: Double) -> Float {
        guard kind == .mover else { return 0 }
        let cycle = (t / Double(period)).truncatingRemainder(dividingBy: 1)
        return sway * sin(Float(cycle) * 2 * .pi + phase)
    }

    func at(_ t: Double) -> ParkourBlock {
        var b = self
        b.center.x += offset(t)
        return b
    }
}

struct ParkourStage {
    var index: Int
    var blocks: [ParkourBlock]
    var entry: SIMD3<Float>      // on top of the platform, at its near edge
    var exit: SIMD3<Float>       // at its far edge
    var spawn: SIMD3<Float>      // where a checkpoint puts you back
    var isCheckpoint: Bool
}

/// The course runs toward -z. Stages are made in order, on demand, and kept.
final class ParkourCourse {
    let info: ParkourInfo
    private(set) var stages: [ParkourStage] = []
    private var rng: SplitMix64
    private var lastKind = 0

    init(_ info: ParkourInfo) {
        self.info = info.sanitized()
        rng = SplitMix64(seed: UInt64(info.seed) &* 0x9E37_79B9_7F4A_7C15 ^ 0xA5A5_1234)
        let start = ParkourBlock(stage: 0, kind: .start, center: [0, -0.25, 0], half: [2.2, 0.25, 2.2])
        stages.append(ParkourStage(index: 0, blocks: [start], entry: [0, 0, 2.2], exit: [0, 0, -2.2], spawn: [0, 0, 0.6], isCheckpoint: true))
    }

    /// 0 (a stroll) ... 1 (unreasonable) at a given stage.
    func difficulty(_ stage: Int) -> Float {
        let base = Float(info.level - 1) / 9
        return info.ramp ? min(1, base + Float(stage) * 0.0025) : base
    }

    /// How far a sprinting jump carries while rising `h` meters (with these physics).
    static func reach(rise h: Float, speed: Float = kSprintSpeed, launch: Float = kJumpVelocity) -> Float {
        let d = launch * launch - 2 * kGravity * h
        guard d > 0 else { return 0 }
        return speed * (launch + d.squareRoot()) / kGravity
    }

    /// Makes sure the course exists out to `z` and returns the stages between two depths.
    func stages(from zNear: Float, to zFar: Float) -> ArraySlice<ParkourStage> {
        while let last = stages.last, last.exit.z > zFar, -last.exit.z < kParkourMaxMeters { grow() }
        // Exits only ever get farther away, so both ends can be searched for.
        func firstIndex(past z: Float) -> Int {
            var lo = 0, hi = stages.count
            while lo < hi {
                let m = (lo + hi) / 2
                if stages[m].exit.z <= z { hi = m } else { lo = m + 1 }
            }
            return lo
        }
        let a = min(firstIndex(past: zNear), stages.count - 1)
        let b = min(firstIndex(past: zFar) + 1, stages.count)
        return stages[a..<max(b, a + 1)]
    }

    func stage(_ i: Int) -> ParkourStage {
        while stages.count <= i { grow() }
        return stages[i]
    }

    private func grow() {
        let i = stages.count
        let prev = stages[i - 1]
        let d = difficulty(i)
        func r(_ a: Float, _ b: Float) -> Float { a + (b - a) * Float(rng.next() >> 40) / Float(1 << 24) }
        func mix(_ a: Float, _ b: Float) -> Float { a + (b - a) * d }

        let checkpoint = i % kParkourCheckpointEvery == 0
        // What's next: plain 0, beam 1, hurdle 2, gate 3, mover 4, stairs 5, bouncer 6, crumble 7.
        let weights: [Float] = [mix(40, 14), mix(6, 16), 12, mix(8, 11), mix(5, 16), 9, 8, mix(2, 15)]
        var kind = 0
        if !checkpoint {
            for _ in 0..<2 {   // rarely the same thing twice in a row
                var pick = r(0, weights.reduce(0, +))
                kind = 0
                for (k, w) in weights.enumerated() { if pick < w { kind = k; break }; pick -= w }
                if kind != lastKind { break }
            }
            // Nobody can wait for a moving platform on one that's falling apart.
            if kind == 4, lastKind == 7 { kind = 0 }
        }
        lastKind = kind

        var rise = r(-0.5, 0.3 + 0.35 * d)
        // Stay between "ground" and a dozen meters up, so nobody needs to look at their feet for perspective.
        if prev.exit.y > 12 { rise = -abs(rise) } else if prev.exit.y < 0.5 { rise = abs(rise) }

        var halfW = mix(1.3, 0.45) * r(0.85, 1.15)
        var length = mix(3.0, 1.1) * r(0.85, 1.25)
        switch kind {
        case 1: halfW = mix(0.32, 0.2); length = r(4, 6.5)
        case 2, 3: halfW = max(halfW, 0.8); length = r(4.4, 5.4)
        case 5: halfW = max(halfW, 0.7); length = 1.2
        case 6: halfW = 0.75; length = 1.5
        case 4: length = max(length, 1.5); halfW = max(halfW, 0.7)
        default: break
        }
        if checkpoint { halfW = 1.4; length = 2.8 }

        // The gap is a share of what a sprinting jump can do at this rise, never all of it.
        var share = mix(0.34, 0.82) * r(0.82, 1)
        if kind == 4 { share *= 0.72 }
        if kind == 1 { share *= 0.85 }
        let gap = max(0.5, Self.reach(rise: rise) * share)
        let prevHalfW = prev.blocks.last(where: { $0.standable })?.half.x ?? 1
        var shift = r(-1, 1) * (0.4 + 1.3 * d)
        if abs(prev.exit.x + shift) > 5 { shift = -shift }
        let sideGap = max(0, abs(shift) - prevHalfW - halfW)
        let forward = max(0.3, (max(gap * gap - sideGap * sideGap, 0.1)).squareRoot())

        let x = prev.exit.x + shift, y = prev.exit.y + rise
        var zNear = prev.exit.z - forward
        var blocks: [ParkourBlock] = []
        func slab(_ k: ParkourBlock.Kind, y: Float, near: Float, length: Float, halfW: Float) -> ParkourBlock {
            ParkourBlock(stage: i, kind: k, center: [x, y - 0.2, near - length / 2], half: [halfW, 0.2, length / 2])
        }
        let entry = SIMD3(x, y, zNear)
        var exit = SIMD3(x, y, zNear - length)
        switch kind {
        case _ where checkpoint:
            blocks = [slab(.checkpoint, y: y, near: zNear, length: length, halfW: halfW)]
        case 1:
            blocks = [slab(.beam, y: y, near: zNear, length: length, halfW: halfW)]
        case 2:
            blocks = [ParkourBlock(stage: i, kind: .hurdle, center: [x, y + 0.32, zNear - length / 2], half: [halfW, 0.32, 0.14]),
                      slab(.platform, y: y, near: zNear, length: length, halfW: halfW)]
        case 3:
            blocks = [ParkourBlock(stage: i, kind: .gate, center: [x, y + 1.08 + 0.8, zNear - length / 2], half: [halfW + 0.05, 0.8, 0.2]),
                      slab(.platform, y: y, near: zNear, length: length, halfW: halfW)]
        case 4:
            var b = slab(.mover, y: y, near: zNear, length: length, halfW: halfW)
            b.sway = mix(0.8, 1.9)
            b.period = mix(6, 3.4)
            b.phase = r(0, 2 * .pi)
            blocks = [b]
        case 5:
            var step = y
            for _ in 0..<3 {
                blocks.append(slab(.platform, y: step, near: zNear, length: length, halfW: halfW))
                exit = SIMD3(x, step, zNear - length)
                zNear -= length + mix(0.5, 1.3)
                step += mix(0.35, 0.7)
            }
        case 6:
            blocks = [slab(.bouncer, y: y, near: zNear, length: length, halfW: halfW)]
            // It throws you up: the far side is a ledge you couldn't have jumped to.
            let up = r(1.3, 1.9)
            let land = exit.z - r(0.8, 1.6)
            blocks.append(slab(.platform, y: y + up, near: land, length: 2, halfW: max(halfW, 0.9)))
            exit = SIMD3(x, y + up, land - 2)
        case 7:
            blocks = [slab(.crumble, y: y, near: zNear, length: length, halfW: halfW)]
        default:
            blocks = [slab(.platform, y: y, near: zNear, length: length, halfW: halfW)]
        }
        stages.append(ParkourStage(index: i, blocks: blocks, entry: entry, exit: exit,
                                   spawn: SIMD3(x, y, zNear - length / 2), isCheckpoint: checkpoint))
    }
}

/// Feet, on blocks in the air. Kept apart from the game so the tests can play it too.
struct ParkourBody {
    var pos: SIMD3<Float>
    var vy: Float = 0
    var grounded: (stage: Int, kind: ParkourBlock.Kind)?
    var bounced = false

    static let radius: Float = 0.28
    static let foothold: Float = 0.1      // how far past an edge you can still stand

    /// - move: this step's own horizontal movement.
    /// - gone: crumbled stages that aren't there at the moment.
    mutating func step(_ move: SIMD2<Float>, dt: Float, height: Float, blocks: [ParkourBlock], t0: Double, t1: Double, gone: (Int) -> Bool) {
        bounced = false
        let near = blocks.filter { !($0.kind == .crumble && gone($0.stage)) }
        // Riding a moving platform.
        if let g = grounded, g.kind == .mover, let b = near.first(where: { $0.stage == g.stage && $0.kind == .mover }) {
            pos.x += b.offset(t1) - b.offset(t0)
        }
        let live = near.map { $0.at(t1) }
        pos.x += move.x
        pos.z += move.y
        for _ in 0..<2 {
            for b in live where b.top > pos.y + kStepUp && b.bottom < pos.y + height {
                let hx = b.half.x + Self.radius, hz = b.half.z + Self.radius
                let dx = pos.x - b.center.x, dz = pos.z - b.center.z
                guard abs(dx) < hx, abs(dz) < hz else { continue }
                let px = hx - abs(dx), pz = hz - abs(dz)
                if px < pz { pos.x += dx >= 0 ? px : -px } else { pos.z += dz >= 0 ? pz : -pz }
            }
        }
        func floorUnder(_ feet: Float) -> ParkourBlock? {
            live.filter { b in
                b.standable && b.top <= feet + kStepUp && abs(pos.x - b.center.x) < b.half.x + Self.foothold && abs(pos.z - b.center.z) < b.half.z + Self.foothold
            }.max { $0.top < $1.top }
        }
        let before = pos.y
        let under = floorUnder(before)
        if vy == 0, let u = under, before <= u.top + 0.001 {
            pos.y = u.top
            land(on: u)
            return
        }
        vy -= kGravity * dt
        pos.y += vy * dt
        grounded = nil
        if vy > 0 {
            // Heads hit the undersides of things.
            for b in live where b.bottom >= before + height - 0.02 && pos.y + height > b.bottom
                && abs(pos.x - b.center.x) < b.half.x + 0.15 && abs(pos.z - b.center.z) < b.half.z + 0.15 {
                pos.y = b.bottom - height
                vy = 0
            }
        }
        // Compared with where the feet were, not only where they are: at 30 fps a fall covers more
        // than a step's height per frame and would otherwise go straight through.
        if vy <= 0, let u = under, pos.y <= u.top {
            pos.y = u.top
            vy = 0
            land(on: u)
        }
    }

    private mutating func land(on b: ParkourBlock) {
        grounded = (b.stage, b.kind)
        if b.kind == .bouncer {
            vy = kParkourBounce
            grounded = nil
            bounced = true
        }
    }

    mutating func jump() {
        guard grounded != nil else { return }
        vy = kJumpVelocity
        grounded = nil
    }

    /// Something's right above: no standing up here.
    static func cramped(_ p: SIMD3<Float>, blocks: [ParkourBlock], t: Double) -> Bool {
        blocks.contains { raw in
            let b = raw.at(t)
            return b.bottom > p.y + 0.5 && b.bottom < p.y + kParkourStandHeight && abs(p.x - b.center.x) < b.half.x + 0.28 && abs(p.z - b.center.z) < b.half.z + 0.28
        }
    }
}

extension Room {
    static func parkourRoom(id: UInt32 = randomID(), name: String, info: ParkourInfo) -> Room {
        var r = Room(id: id, name: name, width: 8, depth: 8, wallColor: RGB(hex: 0x8FB8DE), floorColor: RGB(hex: 0x6FA8DC), items: [])
        r.parkour = info.sanitized()
        return r
    }
}
