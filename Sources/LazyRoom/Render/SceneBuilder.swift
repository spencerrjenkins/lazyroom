import simd

/// Matches `struct Instance` in the shader (64 bytes): the top three rows of the model matrix and
/// a color. Normals are worked out on the GPU from the same matrix.
struct InstanceData {
    var r0: SIMD4<Float>
    var r1: SIMD4<Float>
    var r2: SIMD4<Float>
    var color: SIMD4<Float>

    @inline(__always) init(_ m: M4, _ c: SIMD3<Float>, glow: Float) {
        let t = m.transpose
        r0 = t.columns.0; r1 = t.columns.1; r2 = t.columns.2
        color = SIMD4(c, glow)
    }

    var model: M4 { M4(columns: (r0, r1, r2, SIMD4(0, 0, 0, 1))).transpose }
}

/// A soft dark spot under something: x, z, radius, darkness, and how high the floor is there.
struct Blob {
    var a: SIMD4<Float>
    var b: SIMD4<Float>
    init(_ x: Float, _ z: Float, _ r: Float, _ dark: Float, y: Float = 0.035) { a = SIMD4(x, z, r, dark); b = SIMD4(y, 0, 0, 0) }
}

/// How someone looks in a game of laser tag.
struct LaserLook {
    var color: RGB
    var down: Bool
}

/// Instances grouped by mesh, so each mesh kind is one instanced draw call.
struct InstanceBuckets {
    var lists: [[InstanceData]] = Array(repeating: [], count: MeshKind.allCases.count)

    mutating func add(_ mesh: MeshKind, _ m: M4, _ c: SIMD3<Float>, glow: Float = 0) {
        lists[mesh.rawValue].append(InstanceData(m, c, glow: glow))
    }

    mutating func clear() {
        for i in lists.indices { lists[i].removeAll(keepingCapacity: true) }
    }

    mutating func append(_ o: InstanceBuckets) {
        for i in lists.indices where !o.lists[i].isEmpty { lists[i] += o.lists[i] }
    }

    var total: Int { lists.reduce(0) { $0 + $1.count } }
}

enum SceneBuilder {
    /// - hidden: furniture not to draw (energy drinks someone already drank).
    static func buildRoom(_ room: Room, selected: UInt32?, ceiling: Bool, hidden: Set<UInt32> = [], into b: inout InstanceBuckets) {
        let items = hidden.isEmpty ? room.items : room.items.filter { !hidden.contains($0.id) }
        // Furniture first, on all cores: a big maze is well over a thousand pieces.
        let n = Par.chunkCount(items.count, grain: 60)
        let parts = Locked([InstanceBuckets?](repeating: nil, count: n))
        Par.chunks(items.count, grain: 60) { k, r in
            var mine = InstanceBuckets()
            for i in r { appendItem(items[i], highlighted: items[i].id == selected, into: &mine) }
            parts.with { $0[k] = mine }
        }
        for p in parts.with({ $0 }) { if let p { b.append(p) } }

        if room.parkour != nil { return }   // nothing but sky
        let w = room.width, d = room.depth, h = kWallHeight
        b.add(.quad, S(w, 1, d), room.floorColor.v3)
        if ceiling {
            // Faces down; softly self-lit so it doesn't read as a dark lid.
            b.add(.quad, T(0, h, 0) * .rotationX(.pi) * S(w, 1, d), room.wallColor.scaled(1.06).v3, glow: 0.45)
        }

        // Walls are one-sided quads facing into the room. Back-face culling hides
        // whichever walls are between the camera and the room for free: a dollhouse view.
        let wall = room.wallColor.v3
        let trim = room.wallColor.scaled(0.72).v3
        let up = M4.rotationX(.pi / 2)
        let walls: [(M4, Float)] = [
            (T(0, 0, -d / 2) * .rotationY(0), w),
            (T(0, 0, d / 2) * .rotationY(.pi), w),
            (T(-w / 2, 0, 0) * .rotationY(.pi / 2), d),
            (T(w / 2, 0, 0) * .rotationY(-.pi / 2), d),
        ]
        for (base, len) in walls {
            b.add(.quad, base * T(0, h / 2, 0) * up * S(len, 1, h), wall)
            b.add(.quad, base * T(0, 0.07, 0.006) * up * S(len, 1, 0.14), trim)
        }
    }

    /// Particle emitters for the room's effect furniture (rebuilt with the static geometry).
    static func roomEffects(_ room: Room, hidden: Set<UInt32> = [], into e: inout EmitterBuckets) {
        // A room full of nothing but fog machines would bring a small GPU to its knees.
        var left = 120
        for item in room.items where left > 0 && !hidden.contains(item.id) && item.kind.spec.isEffect {
            PropRender.appendEffects(item, into: &e)
            if item.isOn { left -= 1 }
        }
    }

    /// Lamps, campfires and pads: what lights up the things around it. (Fires flicker; those are added per frame.)
    static func roomLights(_ room: Room) -> [PointLight] {
        room.items.compactMap { i in
            let p = SIMD3<Float>(i.x, 0, i.z)
            switch i.kind {
            case .lamp: return PointLight(p + SIMD3(0, 1.45, 0), (i.color.v3 + SIMD3<Float>(1, 0.85, 0.6)) * 0.5, radius: 3.6, power: 0.5)
            case .teleporter: return PointLight(p + SIMD3(0, 0.5, 0), i.color.v3, radius: 2.4, power: 0.5)
            case .energyDrink: return PointLight(p + SIMD3(0, 0.6, 0), i.color.v3, radius: 1.8, power: 0.5)
            default: return nil
            }
        }
    }

    static func appendItem(_ item: RoomItem, highlighted: Bool, into b: inout InstanceBuckets) {
        let base = item.transform
        let highlight = SIMD3<Float>(1.0, 0.85, 0.25)
        for part in item.kind.spec.parts {
            var c: SIMD3<Float>
            var glow: Float = 0
            switch part.tint {
            case .primary(let f): c = item.color.scaled(f).v3
            case .fixed(let hex): c = RGB(hex: hex).v3
            case .glow(let hex, let g): c = RGB(hex: hex).v3; glow = g
            case .primaryGlow(let g): c = item.color.v3; glow = g
            }
            if highlighted {
                c = simd_mix(c, highlight, SIMD3(repeating: 0.45))
                glow = max(glow, 0.3)
            }
            var m = base * T(part.pos)
            if part.rotY != 0 { m = m * .rotationY(part.rotY) }
            if part.rotZ != 0 { m = m * .rotationZ(part.rotZ) }
            b.add(part.mesh, m * S(part.size), c, glow: glow)
        }
    }

    /// Avatars are rebuilt every animated frame; ~12 instances each.
    /// - held: the toy this avatar holds, drawn in its hand (nil in first person for yourself).
    static func appendAvatar(_ a: AvatarState, now: Double, held: PropState?, ghost: Bool = false, laser: LaserLook? = nil, floor: Float? = 0, into b0: inout InstanceBuckets,
                             shadows: inout [Blob], emitters: inout EmitterBuckets) {
        var p = a.profile
        if ghost {
            // Caught in a chase: a pale see-you-later version of yourself.
            func pale(_ c: RGB) -> RGB { RGB(0.55 + c.r * 0.3, 0.62 + c.g * 0.3, 0.72 + c.b * 0.28) }
            p.bodyColor = pale(p.bodyColor); p.headColor = pale(p.headColor); p.hatColor = pale(p.hatColor)
        }
        var b = InstanceBuckets()
        defer {
            // Everything drawn for this avatar, squashed if crouching, leaning if sprinting.
            let glow: Float = ghost ? 0.45 : 0
            let pivot = a.pos
            var adjust: M4 = .identity
            if a.crouchAmount > 0.001 {
                adjust = T(pivot) * S(1, 1 - 0.38 * a.crouchAmount, 1) * T(-pivot)
            } else if a.sprinting && a.walking {
                adjust = T(pivot) * .rotationY(a.yaw) * .rotationX(0.16) * .rotationY(-a.yaw) * T(-pivot)
            }
            for (i, list) in b.lists.enumerated() where !list.isEmpty {
                for var inst in list {
                    if a.crouchAmount > 0.001 || (a.sprinting && a.walking) {
                        inst = InstanceData(adjust * inst.model, SIMD3(inst.color.x, inst.color.y, inst.color.z), glow: max(inst.color.w, glow))
                    } else if ghost {
                        inst.color.w = max(inst.color.w, glow)
                    }
                    b0.lists[i].append(inst)
                }
            }
        }
        var bob: Float = 0
        var sway: Float = 0
        var lh = SIMD3<Float>(-0.4, 0.5, 0), rh = SIMD3<Float>(0.4, 0.5, 0)
        let t = Float(now - a.emoteStart)

        if a.walking {
            let s = sin(a.walkPhase)
            bob = abs(s) * 0.07
            lh.z = s * 0.2; rh.z = -s * 0.2
        }
        switch a.emote {
        case .wave:
            rh = SIMD3(0.42, 1.25 + 0.06 * sin(t * 14), 0.12 + 0.06 * sin(t * 14 + 1))
        case .jump:
            // The jump itself is real now (pos.y): just throw the arms up.
            let u = min(t / 0.8, 1)
            let lift = 0.5 * sin(u * .pi)
            lh = SIMD3(-0.42, 0.5 + lift, 0); rh = SIMD3(0.42, 0.5 + lift, 0)
        case .dance:
            let k = sin(t * 7)
            sway = k * 0.18
            bob += abs(k) * 0.08
            lh = SIMD3(-0.42, 0.9 + 0.35 * max(0, k), 0.05)
            rh = SIMD3(0.42, 0.9 + 0.35 * max(0, -k), 0.05)
        case .sit:
            lh = SIMD3(-0.3, 0.52, 0.26); rh = SIMD3(0.3, 0.52, 0.26)
        case .none:
            break
        }
        if let held, a.emote != .wave, a.emote != .dance {
            let hands = PropRender.hands(held.kind)
            if held.kind == .beachBall { lh = hands.0 }
            rh = hands.1
        }

        if laser != nil, a.emote != .wave, a.emote != .dance {
            let m = PropRender.holdTransform(.droneLauncher).columns.3
            rh = SIMD3(m.x, m.y - 0.08, m.z - 0.08)
        }

        var base = T(a.pos + SIMD3(0, bob, 0)) * .rotationY(a.yaw)
        if sway != 0 { base = base * .rotationZ(sway) }
        if let held { PropRender.appendHeld(held, avatarBase: base, into: &b, emitters: &emitters) }

        let body = p.bodyColor.v3, head = p.headColor.v3, hat = p.hatColor.v3
        let black = SIMD3<Float>(0.08, 0.08, 0.1), white = SIMD3<Float>(0.97, 0.97, 0.97)

        b.add(.capsule, base * T(0, 0.5, 0), body)
        b.add(.sphere, base * T(0, 1.3, 0) * S(0.56), head)
        b.add(.sphere, base * T(lh) * S(0.15), p.bodyColor.scaled(0.85).v3)
        b.add(.sphere, base * T(rh) * S(0.15), p.bodyColor.scaled(0.85).v3)

        if let laser {
            // A vest with a light in it, and a blaster. Both go dark while they're out of action.
            let on = !laser.down, c = laser.color.v3
            b.add(.capsule, base * T(0, 0.62, 0) * S(1.1, 0.62, 1.1), RGB(hex: 0x23252E).v3)
            b.add(.cylinder, base * T(0, 0.62, 0) * S(0.675, 0.07, 0.675), on ? c : [0.2, 0.2, 0.22], glow: on ? 0.9 : 0)
            b.add(.sphere, base * T(0, 0.78, 0.27) * S(0.15, 0.15, 0.1), on ? c : [0.25, 0.1, 0.1], glow: on ? 1 : 0.2)
            PropRender.appendBlaster(at: base * PropRender.holdTransform(.droneLauncher), color: laser.color, on: on, into: &b)
        }

        switch p.face {
        case .dots:
            for x: Float in [-0.1, 0.1] { b.add(.sphere, base * T(x, 1.34, 0.245) * S(0.08), black) }
        case .wide:
            for x: Float in [-0.1, 0.1] {
                b.add(.sphere, base * T(x, 1.35, 0.225) * S(0.12), white)
                b.add(.sphere, base * T(x, 1.35, 0.278) * S(0.06), black)
            }
        case .sleepy:
            for x: Float in [-0.1, 0.1] { b.add(.cube, base * T(x, 1.33, 0.255) * S(0.11, 0.025, 0.04), black) }
        case .visor:
            b.add(.cube, base * T(0, 1.35, 0.2) * S(0.46, 0.11, 0.14), RGB(hex: 0x55E0FF).v3, glow: 0.8)
        }
        if p.face != .visor {
            b.add(.cube, base * T(0, 1.21, 0.258) * S(0.09, 0.02, 0.03), black)
        }

        switch p.hat {
        case .none:
            break
        case .cap:
            b.add(.sphere, base * T(0, 1.46, 0) * S(0.58, 0.32, 0.58), hat)
            b.add(.cube, base * T(0, 1.45, 0.28) * S(0.34, 0.03, 0.26), p.hatColor.scaled(0.85).v3)
        case .beanie:
            b.add(.sphere, base * T(0, 1.44, 0) * S(0.6, 0.46, 0.6), hat)
            b.add(.cylinder, base * T(0, 1.38, 0) * S(0.6, 0.08, 0.6), p.hatColor.scaled(0.8).v3)
            b.add(.sphere, base * T(0, 1.69, 0) * S(0.14), p.hatColor.scaled(1.3).v3)
        case .topHat:
            b.add(.cylinder, base * T(0, 1.54, 0) * S(0.62, 0.03, 0.62), hat)
            b.add(.cylinder, base * T(0, 1.75, 0) * S(0.38, 0.4, 0.38), hat)
            b.add(.cylinder, base * T(0, 1.6, 0) * S(0.39, 0.07, 0.39), p.hatColor.scaled(0.5).v3)
        case .party:
            b.add(.cone, base * T(0, 1.74, 0) * S(0.3, 0.42, 0.3), hat)
            b.add(.sphere, base * T(0, 1.96, 0) * S(0.08), white)
        case .crown:
            b.add(.cylinder, base * T(0, 1.6, 0) * S(0.42, 0.14, 0.42), hat, glow: 0.15)
            for i in 0..<5 {
                let ang = Float(i) / 5 * 2 * .pi
                b.add(.cone, base * T(0.17 * cos(ang), 1.72, 0.17 * sin(ang)) * S(0.08, 0.12, 0.08), hat, glow: 0.15)
            }
        case .headphones:
            let dark = SIMD3<Float>(0.15, 0.15, 0.17)
            b.add(.cube, base * T(0, 1.6, 0) * S(0.58, 0.05, 0.1), hat)
            for x: Float in [-0.3, 0.3] {
                b.add(.cube, base * T(x, 1.47, 0) * S(0.04, 0.24, 0.08), hat)
                b.add(.cylinder, base * T(x, 1.32, 0) * .rotationZ(.pi / 2) * S(0.17, 0.09, 0.17), dark)
            }
        }

        if let floor {
            let up = max(0, a.pos.y - floor) + bob
            shadows.append(Blob(a.pos.x, a.pos.z, max(0.2, 0.5 - up * 0.2), 0.35 * max(0.3, 1 - up * 0.5), y: floor + 0.035))
        }
    }
}
