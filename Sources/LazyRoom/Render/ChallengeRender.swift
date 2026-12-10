import simd

/// A parkour block, ready to draw: where it is right now and what state it's in.
struct ParkourShape {
    var block: ParkourBlock
    var reached = false          // checkpoints: you've been here
    var shaking: Float = 0       // crumbling, 0...1
}

extension GameState {
    /// The stretch of course around the camera, with moving platforms where they are at this moment.
    func parkourBlocksInView(_ now: Double) -> [ParkourShape] {
        guard let pk = parkour, currentRoom?.parkour != nil else { return [] }
        let t = courseTime(now)
        var out: [ParkourShape] = []
        for s in pk.course.stages(from: eye.z + 25, to: eye.z - 100) {
            for b in s.blocks {
                if b.kind == .crumble, pk.gone(b.stage, now) { continue }
                var shape = ParkourShape(block: b.at(t), reached: b.kind == .checkpoint && s.index <= pk.checkpoint)
                if b.kind == .crumble, let began = pk.crumbled[b.stage] { shape.shaking = Float(min(1, (now - began) / ParkourPlay.crumbleAfter)) }
                out.append(shape)
            }
        }
        return out
    }
}

enum ParkourRender {
    /// The top of whatever is below `p`, for the spot that shows where you'd land.
    static func floor(under p: SIMD3<Float>, _ blocks: [ParkourShape]) -> Float? {
        var best: Float?
        for s in blocks {
            let b = s.block
            if b.top <= p.y + 0.3, abs(p.x - b.center.x) < b.half.x + 0.1, abs(p.z - b.center.z) < b.half.z + 0.1, b.top > best ?? -.infinity { best = b.top }
        }
        return best
    }

    static func append(_ s: ParkourShape, now: Double, into b: inout InstanceBuckets) {
        let k = s.block
        var c = k.center
        let size = k.half * 2
        func slab(_ color: SIMD3<Float>, trim: SIMD3<Float>, glow: Float = 0) {
            b.add(.cube, T(c) * S(size), color)
            // A bright edge strip: on a narrow beam in the sky you want to know where it ends.
            let t = min(0.08, size.x * 0.12)
            for side: Float in [-1, 1] {
                b.add(.cube, T(c + SIMD3(side * (k.half.x - t / 2), k.half.y - 0.02, 0)) * S(t, 0.05, size.z), trim, glow: glow)
                b.add(.cube, T(c + SIMD3(0, k.half.y - 0.02, side * (k.half.z - t / 2))) * S(size.x - 2 * t, 0.05, t), trim, glow: glow)
            }
        }
        // The colors wander along the course, so you can tell you're getting somewhere.
        let h = Float(k.stage) * 0.021
        let hue = SIMD3<Float>(0.62 + 0.22 * sin(h * 6.28), 0.60 + 0.2 * sin(h * 6.28 + 2.1), 0.66 + 0.22 * sin(h * 6.28 + 4.2))
        switch k.kind {
        case .platform: slab(hue, trim: simd_min(hue * 1.35, SIMD3(repeating: 1)))
        case .start:
            slab([0.32, 0.72, 0.45], trim: [0.8, 1, 0.85], glow: 0.5)
            b.add(.cylinder, T(c + SIMD3(0, k.half.y + 0.01, 0)) * S(1.6, 0.02, 1.6), [0.9, 1, 0.92], glow: 0.35)
        case .checkpoint:
            let on = s.reached
            slab(on ? [0.25, 0.7, 0.4] : [0.85, 0.87, 0.92], trim: on ? [0.4, 1, 0.55] : [1, 0.85, 0.3], glow: 0.9)
            for x: Float in [-1, 1] {
                let at = c + SIMD3(x * (k.half.x - 0.07), k.half.y + 1.1, 0)
                b.add(.cylinder, T(at) * S(0.09, 2.2, 0.09), [0.9, 0.92, 0.96])
                b.add(.sphere, T(at + SIMD3(0, 1.15, 0)) * S(0.2), on ? [0.35, 1, 0.5] : [1, 0.8, 0.25], glow: 1)
            }
            b.add(.cube, T(c + SIMD3(0, k.half.y + 2.1, 0)) * S(size.x - 0.14, 0.22, 0.05), on ? [0.3, 0.95, 0.5] : [1, 0.78, 0.25], glow: 0.7)
        case .beam: slab([0.66, 0.46, 0.28], trim: [0.92, 0.74, 0.5])
        case .hurdle:
            b.add(.cube, T(c) * S(size), [0.95, 0.5, 0.18])
            b.add(.cube, T(c + SIMD3(0, k.half.y - 0.06, 0)) * S(size.x + 0.02, 0.12, size.z + 0.02), [1, 1, 1], glow: 0.2)
        case .gate:
            b.add(.cube, T(c) * S(size), [0.5, 0.32, 0.75])
            b.add(.cube, T(c - SIMD3(0, k.half.y - 0.05, 0)) * S(size.x + 0.02, 0.1, size.z + 0.02), [1, 0.85, 0.3], glow: 0.8)
            // Posts down to the platform it crosses.
            for x: Float in [-1, 1] { b.add(.cube, T(c + SIMD3(x * (k.half.x + 0.04), -k.half.y - 0.54, 0)) * S(0.08, 1.08, 0.2), [0.4, 0.26, 0.6]) }
        case .mover:
            slab([0.2, 0.62, 0.78], trim: [0.45, 0.95, 1], glow: 0.8)
            b.add(.sphere, T(c - SIMD3(0, 0.2, 0)) * S(0.4, 0.25, 0.4), [0.45, 0.95, 1], glow: 0.9)
        case .bouncer:
            slab([0.85, 0.3, 0.55], trim: [1, 0.6, 0.8], glow: 0.6)
            let beat = 0.03 * sin(Float(now.truncatingRemainder(dividingBy: 100)) * 5)
            b.add(.cylinder, T(c + SIMD3(0, k.half.y + 0.03 + beat, 0)) * S(size.x * 0.75, 0.06, size.x * 0.75), [1, 0.75, 0.88], glow: 0.7)
        case .crumble:
            if s.shaking > 0 {
                let t = Float(now.truncatingRemainder(dividingBy: 100))
                let jy: Float = sin(t * 93) * 0.6 - s.shaking * 2
                let jitter = SIMD3<Float>(sin(t * 71), jy, cos(t * 83))
                let amount: Float = 0.02 + 0.03 * s.shaking
                c += jitter * amount
            }
            // Four loose pieces with gaps between them.
            let tan = simd_mix(SIMD3<Float>(0.8, 0.7, 0.48), SIMD3<Float>(0.85, 0.35, 0.2), SIMD3(repeating: s.shaking))
            for x: Float in [-1, 1] { for z: Float in [-1, 1] {
                b.add(.cube, T(c + SIMD3(x * k.half.x / 2, 0, z * k.half.z / 2)) * S(size.x / 2 - 0.05, size.y, size.z / 2 - 0.05), x == z ? tan : tan * 0.88)
            } }
        }
    }
}

enum LaserRender {
    static func append(_ game: GameState, now: Double, into s: inout SceneSection, lights: inout [PointLight]) {
        guard let room = game.currentRoom, room.laser != nil || !game.laserBeams.isEmpty else { return }
        let info = game.laserHere
        let t = Float(now.truncatingRemainder(dividingBy: 1000))
        for (team, base) in room.laserBases.enumerated() {
            var down = 0.0
            if let info, let b = info.match.bases.first(where: { $0.team == team }) { down = info.down(b, raceClock()) }
            let color = LaserTeam.colors[min(team, 3)].v3
            if down > 0 {
                // Out cold: the core's dark, with a ring that fills up as it comes back.
                s.world.add(.cylinder, T(base.x, 1.15, base.z) * S(0.515, 1.71, 0.515), [0.13, 0.13, 0.15])
                let full: Float = 1.7 * Float(1 - down / kLaserBaseDown)
                s.world.add(.cylinder, T(base.x, 0.3 + full / 2, base.z) * S(0.525, max(0.02, full), 0.525), color * 0.35, glow: 0.4)
                s.emitters.add(.smoke, at: SIMD3(base.x, 2.1, base.z), color: [0.4, 0.4, 0.42], seed: base.id % 100_000)
            } else {
                lights.append(PointLight(SIMD3(base.x, 1.4, base.z), color, radius: 5, power: 0.7))
            }
            for k in 0..<3 {   // circling lights, so you can spot a base over the walls
                let speed: Float = down > 0 ? 0.3 : 1.4
                let a: Float = t * speed + Float(k) * 2.094
                let bob: Float = 0.05 * sin(t * 3 + Float(k))
                let p = SIMD3<Float>(base.x + cos(a) * 0.45, 2.3 + bob, base.z + sin(a) * 0.45)
                s.world.add(.sphere, T(p) * S(0.12), down > 0 ? SIMD3<Float>(0.2, 0.2, 0.22) : color, glow: down > 0 ? 0 : 1)
            }
        }
        for b in game.laserBeams {
            let age = Float((now - b.start) / LaserBeam.life)
            guard age >= 0, age < 1 else { continue }
            let d: SIMD3<Float> = b.to - b.from
            let len: Float = simd_length(d)
            guard len > 0.05 else { continue }
            var way: SIMD3<Float> = d / len
            if way.y < -0.9999 { way = SIMD3<Float>(0.01, -0.99995, 0) }    // straight down has no single shortest turn
            let rot = M4(simd_quatf(from: SIMD3<Float>(0, 1, 0), to: way))
            let wide: Float = 0.05 * (1 - age)
            let c = b.color.v3
            s.hands.add(.cylinder, T(b.from + d / 2) * rot * S(wide, len, wide), c * 1.5, glow: 1)
            s.hands.add(.cylinder, T(b.from + d / 2) * rot * S(wide * 0.4, len, wide * 0.4), [1.6, 1.6, 1.6], glow: 1)
            s.hands.add(.sphere, T(b.to) * S(0.22 * (1 - age)), c * 1.5, glow: 1)
            lights.append(PointLight(b.to - d / len * 0.15, c, radius: 3, power: 1.2 * (1 - age)))
        }
    }

    /// Your own blaster, in the corner of your eye. It kicks when it fires and droops when it's out of action.
    static func viewModel(_ game: GameState, _ look: LaserLook, into b: inout InstanceBuckets) {
        let r = game.camRight, u = game.camUp, f = game.camForward
        let rot = M4(columns: (SIMD4(-r, 0), SIMD4(u, 0), SIMD4(f, 0), SIMD4(0, 0, 0, 1)))
        let kick = game.laserKick
        let at = game.eye + r * 0.27 - u * (look.down ? 0.34 : 0.24) + f * (0.62 - 0.08 * kick)
        PropRender.appendBlaster(at: T(at) * rot * .rotationX((look.down ? 0.5 : 0) - 0.18 * kick) * S(0.85), color: look.color, on: !look.down, into: &b)
    }
}
