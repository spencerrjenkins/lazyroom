import simd

/// Matches `struct Emitter` in the particle shader (64 bytes).
struct EmitterData {
    var pos: SIMD4<Float>     // xyz, w = seed
    var dir: SIMD4<Float>
    var color: SIMD4<Float>
    var misc: SIMD4<Float> = .zero
}

/// Emitters grouped by particle type: one instanced draw per type.
struct EmitterBuckets {
    var lists: [[EmitterData]] = Array(repeating: [], count: ParticleType.allCases.count)

    mutating func add(_ type: ParticleType, at p: SIMD3<Float>, dir: SIMD3<Float> = [0, 1, 0], color: SIMD3<Float> = [1, 1, 1],
                      seed: UInt32, misc: SIMD4<Float> = .zero) {
        // Seeds stay below 2^24 so they survive the trip through a float exactly.
        lists[type.rawValue].append(EmitterData(pos: SIMD4(p, Float(seed % 1_000_003)),
                                                dir: SIMD4(simd_normalize(dir), 0),
                                                color: SIMD4(color, 1),
                                                misc: misc))
    }

    mutating func clear() { for i in lists.indices { lists[i].removeAll(keepingCapacity: true) } }
    var isEmpty: Bool { lists.allSatisfy { $0.isEmpty } }

    mutating func append(_ other: EmitterBuckets) {
        for i in lists.indices { lists[i] += other.lists[i] }
    }
}

extension M4 {
    func transformPoint(_ p: SIMD3<Float>) -> SIMD3<Float> {
        let r = self * SIMD4(p, 1)
        return SIMD3(r.x, r.y, r.z)
    }

    func transformDir(_ d: SIMD3<Float>) -> SIMD3<Float> {
        let r = self * SIMD4(d, 0)
        return SIMD3(r.x, r.y, r.z)
    }
}

enum PropRender {
    /// Where a held toy sits in avatar-local space (front of the avatar is +z).
    static func holdTransform(_ kind: PropKind) -> M4 {
        switch kind {
        case .beachBall: return T(0, 0.95, 0.5)
        case .frisbee: return T(0.38, 0.95, 0.32) * .rotationX(-0.3)
        case .rubberDuck: return T(0.36, 0.95, 0.32)
        case .balloon: return T(0.38, 0.9, 0.15)
        case .umbrella: return T(0.32, 0.95, 0.12)
        case .sparkler: return T(0.38, 0.95, 0.3) * .rotationX(0.5)
        case .droneLauncher: return T(0.34, 0.95, 0.3)
        case .dish: return T(0.3, 0.92, 0.34)
        }
    }

    /// Hand positions (left, right) while holding something.
    static func hands(_ kind: PropKind) -> (SIMD3<Float>, SIMD3<Float>) {
        switch kind {
        case .beachBall: return ([-0.26, 0.92, 0.36], [0.26, 0.92, 0.36])
        default:
            let m = holdTransform(kind)
            return ([-0.4, 0.5, 0], SIMD3(m.columns.3.x, m.columns.3.y, m.columns.3.z))
        }
    }

    /// Draws a toy in its own local frame `m`.
    /// - stringLength: balloon string, which hangs from the balloon down to whoever holds it.
    static func append(_ kind: PropKind, color: RGB, on: Bool, at m: M4, seed: UInt32,
                       highlighted: Bool = false, stringLength: Float = 0.55, dish: Dish? = nil,
                       into b: inout InstanceBuckets, emitters: inout EmitterBuckets) {
        var c = color.v3
        var glow: Float = 0
        if highlighted { c = simd_mix(c, SIMD3(1, 0.85, 0.25), SIMD3(repeating: 0.45)); glow = 0.3 }
        let dark = SIMD3<Float>(0.15, 0.15, 0.17)
        switch kind {
        case .beachBall:
            b.add(.sphere, m * S(0.5), c, glow: glow)
            b.add(.cylinder, m * S(0.506, 0.09, 0.506), [0.97, 0.97, 0.97], glow: glow)
            b.add(.cylinder, m * .rotationZ(.pi / 2) * S(0.506, 0.09, 0.506), [1, 0.85, 0.2], glow: glow)
            b.add(.cylinder, m * .rotationX(.pi / 2) * S(0.506, 0.09, 0.506), [0.25, 0.6, 0.95], glow: glow)
        case .frisbee:
            b.add(.cylinder, m * S(0.3, 0.035, 0.3), c, glow: glow)
            b.add(.cylinder, m * T(0, -0.008, 0) * S(0.315, 0.022, 0.315), color.scaled(0.7).v3, glow: glow)
        case .rubberDuck:
            b.add(.sphere, m * S(0.2, 0.15, 0.26), c, glow: glow)
            b.add(.sphere, m * T(0, 0.11, 0.07) * S(0.14), c, glow: glow)
            b.add(.cube, m * T(0, 0.1, 0.15) * S(0.07, 0.03, 0.07), [1, 0.5, 0.1])
            for x: Float in [-0.04, 0.04] { b.add(.sphere, m * T(x, 0.14, 0.125) * S(0.025), dark) }
        case .balloon:
            b.add(.sphere, m * S(0.34, 0.4, 0.34), c, glow: max(glow, 0.12))
            b.add(.cone, m * T(0, -0.2, 0) * S(0.06, 0.05, 0.06), c)
            b.add(.cube, m * T(0, -0.22 - stringLength / 2, 0) * S(0.008, stringLength, 0.008), [0.9, 0.9, 0.9])
        case .umbrella:
            b.add(.cylinder, m * T(0, 0.45, 0) * S(0.025, 0.9, 0.025), dark)
            b.add(.sphere, m * S(0.06), dark)
            if on {
                b.add(.cone, m * T(0, 0.95, 0) * S(1.3, 0.34, 1.3), c, glow: glow)
                b.add(.sphere, m * T(0, 1.13, 0) * S(0.05), dark)
            } else {
                b.add(.cone, m * T(0, 0.6, 0) * S(0.13, 0.55, 0.13), c, glow: glow)
            }
        case .sparkler:
            b.add(.cylinder, m * T(0, 0.22, 0) * S(0.012, 0.44, 0.012), [0.6, 0.6, 0.6])
            if on {
                b.add(.sphere, m * T(0, 0.44, 0) * S(0.05), [1, 0.9, 0.6], glow: 1)
                emitters.add(.sparkler, at: m.transformPoint([0, 0.45, 0]), seed: seed)
            } else {
                b.add(.cylinder, m * T(0, 0.36, 0) * S(0.024, 0.16, 0.024), [0.35, 0.33, 0.32])
            }
        case .droneLauncher:
            let cyan = SIMD3<Float>(0.45, 0.95, 1.0)
            b.add(.cube, m * S(0.16, 0.17, 0.42), c, glow: glow)
            b.add(.cube, m * T(0, 0.06, 0) * S(0.165, 0.025, 0.3), cyan, glow: 0.9)
            b.add(.cylinder, m * T(0, 0.02, 0.27) * .rotationX(.pi / 2) * S(0.12, 0.16, 0.12), dark)
            b.add(.cylinder, m * T(0, 0.02, 0.355) * .rotationX(.pi / 2) * S(0.13, 0.02, 0.13), cyan, glow: 0.9)
            b.add(.cube, m * T(0, -0.15, -0.09) * .rotationX(-0.3) * S(0.08, 0.2, 0.1), dark)
            // A spare drone riding on top.
            b.add(.sphere, m * T(0, 0.13, -0.06) * S(0.2, 0.07, 0.2), color.scaled(1.25).v3, glow: glow)
            b.add(.sphere, m * T(0, 0.13, 0.03) * S(0.04), [1, 0.25, 0.2], glow: 1)
        case .dish:
            appendDish(dish, at: m, into: &b)
        }
    }

    /// A plate of whatever came off the stove.
    static func appendDish(_ dish: Dish?, at m: M4, into b: inout InstanceBuckets) {
        b.add(.cylinder, m * S(0.26, 0.02, 0.26), [0.95, 0.94, 0.9])
        guard let dish else { return }
        let burnt = dish.quality == .burnt
        let raw = dish.quality == .undercooked
        func tone(_ c: RGB) -> SIMD3<Float> {
            burnt ? simd_mix(c.v3, SIMD3(0.06, 0.05, 0.05), SIMD3(repeating: 0.82)) : raw ? simd_mix(c.v3, SIMD3(0.95, 0.93, 0.85), SIMD3(repeating: 0.4)) : c.v3
        }
        let main = tone(dish.kind.mainColor), top = tone(dish.kind.toppingColor)
        switch dish.kind {
        case .hotCocoa:
            b.add(.cylinder, m * T(0, 0.05, 0) * S(0.1, 0.09, 0.1), [0.85, 0.85, 0.9])
            b.add(.cylinder, m * T(0, 0.095, 0) * S(0.085, 0.01, 0.085), main)
            b.add(.sphere, m * T(0, 0.105, 0) * S(0.06, 0.03, 0.06), top)
        case .tomatoSoup:
            b.add(.cylinder, m * T(0, 0.04, 0) * S(0.17, 0.07, 0.17), [0.92, 0.9, 0.85])
            b.add(.cylinder, m * T(0, 0.075, 0) * S(0.15, 0.01, 0.15), main)
            b.add(.sphere, m * T(0.02, 0.085, 0.01) * S(0.03, 0.012, 0.03), top)
        case .pizza:
            b.add(.cylinder, m * T(0, 0.025, 0) * S(0.22, 0.02, 0.22), RGB(hex: 0xD9A95A).v3)
            b.add(.cylinder, m * T(0, 0.037, 0) * S(0.19, 0.01, 0.19), main)
            for (x, z) in [(0.05, 0.04), (-0.05, 0.03), (0.0, -0.06), (0.06, -0.03)] as [(Float, Float)] {
                b.add(.cylinder, m * T(x, 0.045, z) * S(0.04, 0.006, 0.04), top)
            }
        case .chocolateCake:
            b.add(.cylinder, m * T(0, 0.06, 0) * S(0.16, 0.1, 0.16), main)
            b.add(.cylinder, m * T(0, 0.115, 0) * S(0.165, 0.012, 0.165), top)
        case .pancakes:
            for k in 0..<3 { b.add(.cylinder, m * T(0, 0.022 + Float(k) * 0.022, 0) * S(0.17, 0.02, 0.17), main) }
            b.add(.cube, m * T(0, 0.09, 0) * S(0.05, 0.012, 0.05), top)
        case .fries, .fishAndChips:
            for k in 0..<7 {
                let a = Float(k) * 0.9
                b.add(.cube, m * T(cos(a) * 0.08, 0.04, sin(a) * 0.08) * .rotationY(a) * S(0.11, 0.018, 0.018), tone(RGB(hex: 0xF2C14E)))
            }
            if dish.kind == .fishAndChips { b.add(.sphere, m * T(0, 0.04, 0) * S(0.16, 0.05, 0.07), main) }
        case .roastChicken:
            b.add(.sphere, m * T(0, 0.07, 0) * S(0.2, 0.11, 0.14), main)
            for x: Float in [-0.09, 0.09] { b.add(.sphere, m * T(x, 0.06, 0.06) * S(0.06, 0.05, 0.09), main) }
        case .grilledCheese:
            for y: Float in [0.025, 0.065] { b.add(.cube, m * T(0, y, 0) * S(0.18, 0.025, 0.18), main) }
            b.add(.cube, m * T(0, 0.045, 0) * S(0.19, 0.012, 0.19), tone(RGB(hex: 0xF3B72E)))
        case .mysteryStew:
            b.add(.cylinder, m * T(0, 0.045, 0) * S(0.18, 0.08, 0.18), [0.25, 0.25, 0.28])
            b.add(.cylinder, m * T(0, 0.085, 0) * S(0.16, 0.01, 0.16), main, glow: burnt ? 0 : 0.4)
            b.add(.sphere, m * T(0.04, 0.095, 0.02) * S(0.04), top, glow: 0.5)
            b.add(.sphere, m * T(-0.04, 0.095, -0.03) * S(0.03), top, glow: 0.5)
        default:   // eggs, pasta, rice, mash, risotto: a nice heap
            b.add(.sphere, m * T(0, 0.04, 0) * S(0.2, 0.07, 0.2), main)
            b.add(.sphere, m * T(0.03, 0.07, 0.02) * S(0.08, 0.035, 0.08), top)
        }
    }

    /// A drone from the drone launcher: a little quadcopter with a glowing eye.
    static func appendDrone(pos: SIMD3<Float>, yaw: Float, tilt: Float, color: RGB, now: Double, id: UInt32, into b: inout InstanceBuckets) {
        let m = T(pos) * .rotationY(yaw) * .rotationX(tilt)
        let c = color.v3
        let dark = SIMD3<Float>(0.16, 0.16, 0.18)
        b.add(.sphere, m * S(0.3, 0.11, 0.3), c)
        b.add(.sphere, m * T(0, 0.045, 0) * S(0.17, 0.1, 0.17), color.scaled(1.3).v3)
        b.add(.sphere, m * T(0, 0.0, 0.14) * S(0.075), [1, 0.22, 0.16], glow: 1)
        b.add(.cube, m * .rotationY(.pi / 4) * S(0.62, 0.03, 0.05), dark)
        b.add(.cube, m * .rotationY(-.pi / 4) * S(0.62, 0.03, 0.05), dark)
        let spin = Float((now * 47).truncatingRemainder(dividingBy: 2 * .pi * 100))
        for k in 0..<4 {
            let a = Float.pi / 4 + Float(k) * .pi / 2
            let hub = T(sin(a) * 0.29, 0.03, cos(a) * 0.29)
            b.add(.cylinder, m * hub * S(0.04, 0.05, 0.04), dark)
            b.add(.cube, m * hub * T(0, 0.03, 0) * .rotationY(spin + Float(k) + Float(id % 7)) * S(0.24, 0.008, 0.035), [0.85, 0.87, 0.9])
        }
    }

    /// A toy lying around or flying: orientation comes from the client-side `PropState`.
    static func appendFree(_ s: PropState, now: Double, highlighted: Bool, into b: inout InstanceBuckets, emitters: inout EmitterBuckets) {
        var m: M4
        switch s.kind {
        case .beachBall:
            m = T(s.pos) * M4(s.orientation)
        case .frisbee, .rubberDuck:
            m = T(s.pos) * .rotationY(s.spin)
        case .balloon:
            // Wrapped in Double first: Float(uptime) gets coarse after days of uptime (steppy bobbing).
            let t = Float(now.truncatingRemainder(dividingBy: 36_000))
            m = T(s.pos + SIMD3(0, 0.03 * sin(t * 1.7 + Float(s.id % 97)), 0)) * .rotationZ(0.08 * sin(t * 1.1 + Float(s.id % 13)))
        case .umbrella:
            m = T(s.pos) * .rotationY(s.spin) * .rotationZ(.pi / 2) * T(0, -0.45, 0)
        case .sparkler:
            m = T(s.pos) * .rotationY(s.spin) * .rotationZ(.pi / 2) * T(0, -0.22, 0)
        case .droneLauncher:
            m = T(s.pos + SIMD3(0, 0.1, 0)) * .rotationY(s.spin)
        case .dish:
            m = T(s.pos - SIMD3(0, 0.1, 0)) * .rotationY(s.spin)
        }
        // Lying umbrellas are always drawn closed.
        append(s.kind, color: s.color, on: s.kind == .umbrella ? false : s.on, at: m, seed: s.id,
               highlighted: highlighted, dish: s.dish, into: &b, emitters: &emitters)
    }

    /// A toy in an avatar's hand. `base` is the avatar's transform.
    static func appendHeld(_ s: PropState, avatarBase base: M4, into b: inout InstanceBuckets, emitters: inout EmitterBuckets) {
        let grip = base * holdTransform(s.kind)
        if s.kind == .balloon {
            append(.balloon, color: s.color, on: s.on, at: grip * T(0.05, 1.35, -0.05), seed: s.id,
                   stringLength: 1.13, into: &b, emitters: &emitters)
        } else {
            append(s.kind, color: s.color, on: s.on, at: grip, seed: s.id, dish: s.dish, into: &b, emitters: &emitters)
        }
    }

    /// First person: the held toy drawn in the lower right of the view, like most games show a held item.
    static func appendViewModel(_ s: PropState, eye: SIMD3<Float>, right: SIMD3<Float>, up: SIMD3<Float>, forward: SIMD3<Float>,
                                into b: inout InstanceBuckets, emitters: inout EmitterBuckets) {
        // Columns (-right, up, forward) form a proper rotation whose +z looks where the camera looks.
        let rot = M4(columns: (SIMD4(-right, 0), SIMD4(up, 0), SIMD4(forward, 0), SIMD4(0, 0, 0, 1)))
        func at(_ r: Float, _ u: Float, _ f: Float) -> M4 { T(eye + right * r + up * u + forward * f) * rot }
        switch s.kind {
        case .beachBall:
            append(.beachBall, color: s.color, on: false, at: at(0.05, -0.42, 0.62), seed: s.id, into: &b, emitters: &emitters)
        case .balloon:
            append(.balloon, color: s.color, on: false, at: at(0.62, 0.42, 1.3), seed: s.id, stringLength: 0.75, into: &b, emitters: &emitters)
        case .umbrella:
            append(.umbrella, color: s.color, on: s.on, at: at(0.24, -0.42, 0.5), seed: s.id, into: &b, emitters: &emitters)
        case .frisbee:
            append(.frisbee, color: s.color, on: false, at: at(0.26, -0.3, 0.55) * .rotationX(-0.5), seed: s.id, into: &b, emitters: &emitters)
        case .rubberDuck:
            append(.rubberDuck, color: s.color, on: false, at: at(0.24, -0.27, 0.5), seed: s.id, into: &b, emitters: &emitters)
        case .sparkler:
            append(.sparkler, color: s.color, on: s.on, at: at(0.24, -0.36, 0.5) * .rotationX(0.7), seed: s.id, into: &b, emitters: &emitters)
        case .droneLauncher:
            append(.droneLauncher, color: s.color, on: false, at: at(0.22, -0.26, 0.55), seed: s.id, into: &b, emitters: &emitters)
        case .dish:
            append(.dish, color: s.color, on: false, at: at(0.2, -0.3, 0.55), seed: s.id, dish: s.dish, into: &b, emitters: &emitters)
        }
    }

    /// Particle emitters of effect furniture (fog machine, campfire...).
    static func appendEffects(_ item: RoomItem, into e: inout EmitterBuckets) {
        let spec = item.kind.spec
        guard spec.isEffect, item.isOn else { return }
        let m = item.transform
        for (i, fx) in spec.effects.enumerated() {
            e.add(fx.type, at: m.transformPoint(fx.pos), dir: m.transformDir(fx.dir),
                  color: fx.useItemColor ? item.color.v3 : fx.color, seed: item.id &+ UInt32(i) &* 7919)
        }
    }
}
