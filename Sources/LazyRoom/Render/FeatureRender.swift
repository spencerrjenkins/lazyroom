import simd

/// Avatars are chunky; a true-to-scale cat next to one looks like a mouse.
let kCatScale: Float = 1.5

/// Things drawn every frame that aren't avatars or toys: pool balls, pots on stoves, cats.
enum FeatureRender {
    static func append(_ game: GameState, now: Double, into b: inout InstanceBuckets,
                       shadows: inout [SIMD4<Float>], emitters: inout EmitterBuckets) {
        guard let room = game.currentRoom else { return }
        for table in game.poolTables(room) { appendTable(table, game: game, now: now, into: &b, shadows: &shadows) }
        for item in room.items where item.kind == .stove {
            if let st = game.stoveStates[item.id] { appendPot(item, st, now: now, into: &b, emitters: &emitters) }
        }
        for cat in game.cats.values {
            guard let a = game.avatars[cat.owner], let prof = a.profile.cat else { continue }
            appendCat(cat, prof, now: now, into: &b)
            shadows.append(SIMD4(cat.pos.x, cat.pos.z, 0.26 * prof.size * kCatScale, cat.mode == .lap ? 0 : 0.3))
        }
    }

    private static let idleRack: [PoolBall] = PoolGame(item: 0, seed: 8).info.balls

    static func appendTable(_ table: RoomItem, game: GameState, now: Double, into b: inout InstanceBuckets, shadows: inout [SIMD4<Float>]) {
        let w = game.poolWorld(table)
        let d = PoolTable.ballRadius * 2
        func ball(_ id: Int, _ lp: SIMD3<Float>) {
            let p = w.world(lp)
            if PoolTable.isStripe(id) {
                b.add(.sphere, T(p) * S(d), [0.96, 0.95, 0.9])
                b.add(.sphere, T(p) * S(d * 1.02, d * 0.56, d * 1.02), PoolTable.color(id).v3)
            } else {
                b.add(.sphere, T(p) * S(d), PoolTable.color(id).v3)
            }
        }
        if let list = game.poolBalls[table.id] {
            for s in list where s.on {
                ball(s.id, s.pos)
                if s.escaped {
                    let p = w.world(s.pos)
                    shadows.append(SIMD4(p.x, p.z, 0.08, 0.3))
                }
            }
        } else {
            for r in idleRack where r.onTable { ball(r.id, r.pos) }
        }
        guard game.poolAiming == table.id, game.poolMyTurn, let cue = game.poolBalls[table.id]?.first(where: { $0.id == 0 && $0.on }) else { return }
        let a = game.poolAim
        let dir = w.worldDir(SIMD3(cos(a.angle), 0, sin(a.angle)))
        let at = w.world(cue.pos)
        // A dotted guide along the felt (only so far: no free geometry lessons).
        for k in 1...10 {
            let p = at + dir * Float(k) * 0.07
            b.add(.sphere, T(p) * S(0.012), [1, 1, 1], glow: 0.9)
        }
        // The cue pulls back as power builds, and rises the higher you're striking the ball.
        let power = a.power(now)
        let tilt = a.elevation
        let back = simd_normalize(dir * -cos(tilt) + SIMD3(0, sin(tilt), 0))
        let gap = 0.07 + power * 0.28
        let tip = at + back * gap
        let gag = game.poolInfos[table.id]?.cueGag ?? 0
        let len: Float = 1.3
        let mid = tip + back * (len / 2)
        // Cylinder runs along y.
        let up = SIMD3<Float>(0, 1, 0)
        let axis = simd_cross(up, back)
        let an = acos(min(max(simd_dot(up, back), -1), 1))
        let rot: M4 = simd_length(axis) > 1e-4 ? M4(simd_quatf(angle: an, axis: simd_normalize(axis))) : .identity
        switch gag {
        case 1:   // a rubber duck on a stick
            b.add(.cylinder, T(mid) * rot * S(0.02, len, 0.02), [0.6, 0.45, 0.3])
            PropRender.appendDish(nil, at: M4.identity * T(0, -9, 0), into: &b)
            b.add(.sphere, T(tip) * S(0.16, 0.13, 0.16), PropKind.rubberDuck.defaultColor.v3)
            b.add(.sphere, T(tip + SIMD3(0, 0.1, 0)) * S(0.1), PropKind.rubberDuck.defaultColor.v3)
            b.add(.cube, T(tip + SIMD3(0, 0.1, 0) - back * 0.06) * S(0.05, 0.02, 0.05), [1, 0.5, 0.1])
        case 2:   // a baguette
            b.add(.capsule, T(mid) * rot * S(0.09, 0.8, 0.09), RGB(hex: 0xC98A3F).v3)
        case 3:   // a pool noodle (the pun was unavoidable)
            b.add(.cylinder, T(mid) * rot * S(0.07, len, 0.07), RGB(hex: 0x39E58C).v3, glow: 0.2)
        default:
            b.add(.cylinder, T(mid) * rot * S(0.022, len, 0.022), RGB(hex: 0xC9A06A).v3)
            b.add(.cylinder, T(tip + back * 0.012) * rot * S(0.016, 0.024, 0.016), [0.2, 0.35, 0.8])
        }
    }

    static func appendPot(_ item: RoomItem, _ st: StoveClientState, now: Double, into b: inout InstanceBuckets, emitters: inout EmitterBuckets) {
        guard !st.state.contents.isEmpty else { return }
        let m = item.transform * T(-0.22, 0.93, -0.14)
        let elapsed = st.elapsed(now)
        let burning = st.state.cooking != nil && st.state.quality(at: elapsed) == .burnt
        b.add(.cylinder, m * T(0, 0.07, 0) * S(0.28, 0.14, 0.28), [0.2, 0.2, 0.22])
        let soup = st.state.cooking?.mainColor ?? RGB(hex: 0x9C8B70)
        let shade = burning ? SIMD3<Float>(0.07, 0.06, 0.06) : soup.v3
        b.add(.cylinder, m * T(0, 0.14, 0) * S(0.25, 0.01, 0.25), shade)
        b.add(.cube, m * T(0.2, 0.12, 0) * S(0.16, 0.02, 0.03), [0.12, 0.12, 0.13])
        guard st.state.cooking != nil else { return }
        let seed = item.id % 100_000
        // A quiet wisp of steam while it cooks. Flames are how you find out you forgot it.
        emitters.add(.smoke, at: m.transformPoint([0, 0.16, 0]), color: burning ? [0.12, 0.12, 0.12] : [0.3, 0.3, 0.32], seed: seed)
        if burning { emitters.add(.fire, at: m.transformPoint([0, 0.14, 0]), seed: seed &+ 7) }
    }

    static func appendCat(_ cat: CatState, _ c: CatProfile, now: Double, into b: inout InstanceBuckets) {
        let s = c.size * kCatScale
        let fur = c.fur.v3, accent = c.accent.v3
        let t = Float(now.truncatingRemainder(dividingBy: 1000))
        let napping = cat.mode == .nap
        let m = T(cat.pos) * .rotationY(cat.yaw) * S(s)
        let black = SIMD3<Float>(0.06, 0.06, 0.07)
        if napping || cat.mode == .lap {
            // A loaf with a face.
            b.add(.sphere, m * T(0, 0.11, 0) * S(0.4, 0.22, 0.34), fur)
            b.add(.sphere, m * T(0.12, 0.15, 0.09) * S(0.17), headColor(c))
            ears(m * T(0.12, 0.15, 0.09), c, into: &b)
            for x: Float in [0.09, 0.16] { b.add(.cube, m * T(x, 0.165, 0.175) * S(0.035, 0.008, 0.01), black) }
            b.add(.cylinder, m * T(-0.08, 0.05, 0.16) * .rotationZ(.pi / 2) * S(0.05, 0.3, 0.05), accent)
            return
        }
        // Standing: a body, four little legs that step, a tail with opinions.
        let step = cat.moving ? sin(cat.phase * 2.6) : 0
        b.add(.sphere, m * T(0, 0.2, 0) * S(0.2, 0.18, 0.42), fur)
        for (i, (x, z)) in [(-0.06, 0.13), (0.06, 0.13), (-0.06, -0.13), (0.06, -0.13)].enumerated() as EnumeratedSequence<[(Float, Float)]> {
            let swing = (i == 0 || i == 3 ? step : -step) * 0.04
            b.add(.cube, m * T(x, 0.06, z + swing) * S(0.045, 0.12, 0.045), legColor(c))
        }
        let head = T(0, 0.34, 0.2)
        b.add(.sphere, m * head * S(0.19), headColor(c))
        ears(m * head, c, into: &b)
        for x: Float in [-0.045, 0.045] {
            b.add(.sphere, m * head * T(x, 0.015, 0.085) * S(0.038), c.eyes.v3, glow: 0.35)
            b.add(.sphere, m * head * T(x, 0.015, 0.1) * S(0.016), black)
        }
        b.add(.sphere, m * head * T(0, -0.02, 0.095) * S(0.016), [0.95, 0.55, 0.6])
        // Tail.
        let sw = sin(t * 3 + Float(cat.owner % 7)) * 0.35
        b.add(.cylinder, m * T(sw * 0.1, 0.3, -0.22) * .rotationZ(sw) * .rotationX(-0.45) * S(0.035, 0.26, 0.035), accent)
        // Markings.
        switch c.pattern {
        case .solid: break
        case .tabby:
            for z: Float in [-0.12, -0.03, 0.06] { b.add(.cube, m * T(0, 0.285, z) * S(0.15, 0.012, 0.03), accent) }
        case .tuxedo:
            b.add(.sphere, m * T(0, 0.16, 0.13) * S(0.13, 0.13, 0.16), [0.95, 0.95, 0.93])
        case .calico:
            b.add(.sphere, m * T(0.05, 0.25, 0.06) * S(0.12, 0.09, 0.15), accent)
            b.add(.sphere, m * T(-0.05, 0.24, -0.09) * S(0.11, 0.1, 0.13), [0.95, 0.93, 0.88])
        case .siamese:
            b.add(.sphere, m * head * T(0, -0.01, 0.05) * S(0.13, 0.11, 0.1), accent)
        case .spotted:
            for (x, z) in [(0.06, 0.08), (-0.05, -0.03), (0.04, -0.12), (-0.07, 0.11)] as [(Float, Float)] {
                b.add(.sphere, m * T(x, 0.27, z) * S(0.05, 0.03, 0.05), accent)
            }
        }
        // Collar and accessory.
        b.add(.cylinder, m * T(0, 0.255, 0.19) * .rotationX(0.5) * S(0.13, 0.022, 0.13), c.collar.v3)
        switch c.accessory {
        case .none: break
        case .bell: b.add(.sphere, m * T(0, 0.225, 0.26) * S(0.035), [0.98, 0.82, 0.25], glow: 0.2)
        case .bow:
            for x: Float in [-0.035, 0.035] { b.add(.sphere, m * T(x, 0.235, 0.26) * S(0.055, 0.04, 0.02), c.collar.v3) }
        case .partyHat:
            b.add(.cone, m * head * T(0, 0.15, 0) * S(0.08, 0.12, 0.08), c.collar.v3)
        case .crown:
            b.add(.cylinder, m * head * T(0, 0.105, 0) * S(0.09, 0.04, 0.09), [0.98, 0.8, 0.25], glow: 0.2)
        case .wizardHat:
            b.add(.cone, m * head * T(0, 0.15, 0) * S(0.14, 0.18, 0.14), RGB(hex: 0x4A2F8A).v3)
            b.add(.sphere, m * head * T(0.02, 0.15, 0.05) * S(0.02), [1, 0.9, 0.4], glow: 1)
        }
    }

    private static func headColor(_ c: CatProfile) -> SIMD3<Float> { c.pattern == .siamese ? c.fur.scaled(1.05).v3 : c.fur.v3 }
    private static func legColor(_ c: CatProfile) -> SIMD3<Float> {
        switch c.pattern {
        case .tuxedo: return [0.95, 0.95, 0.93]
        case .siamese: return c.accent.v3
        default: return c.fur.v3
        }
    }

    private static func ears(_ head: M4, _ c: CatProfile, into b: inout InstanceBuckets) {
        let color = c.pattern == .siamese ? c.accent.v3 : c.fur.v3
        for x: Float in [-0.06, 0.06] { b.add(.cone, head * T(x, 0.09, 0) * S(0.06, 0.08, 0.05), color) }
    }
}
