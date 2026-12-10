import simd

/// Matches `struct Instance` in the shader (128 bytes).
struct InstanceData {
    var model: M4
    var n0: SIMD4<Float>
    var n1: SIMD4<Float>
    var n2: SIMD4<Float>
    var color: SIMD4<Float>

    init(_ m: M4, _ c: SIMD3<Float>, glow: Float) {
        model = m
        let u = simd_float3x3(SIMD3(m.columns.0.x, m.columns.0.y, m.columns.0.z),
                              SIMD3(m.columns.1.x, m.columns.1.y, m.columns.1.z),
                              SIMD3(m.columns.2.x, m.columns.2.y, m.columns.2.z))
        let nm = u.inverse.transpose
        n0 = SIMD4(nm.columns.0, 0); n1 = SIMD4(nm.columns.1, 0); n2 = SIMD4(nm.columns.2, 0)
        color = SIMD4(c, glow)
    }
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

    var total: Int { lists.reduce(0) { $0 + $1.count } }
}

enum SceneBuilder {
    /// - hidden: furniture not to draw (energy drinks someone already drank).
    static func buildRoom(_ room: Room, selected: UInt32?, ceiling: Bool, hidden: Set<UInt32> = [], into b: inout InstanceBuckets) {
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

        for item in room.items where !hidden.contains(item.id) {
            appendItem(item, highlighted: item.id == selected, into: &b)
        }
    }

    /// Particle emitters for the room's effect furniture (rebuilt with the static geometry).
    static func roomEffects(_ room: Room, hidden: Set<UInt32> = [], into e: inout EmitterBuckets) {
        for item in room.items where !hidden.contains(item.id) { PropRender.appendEffects(item, into: &e) }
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
    static func appendAvatar(_ a: AvatarState, now: Double, held: PropState?, ghost: Bool = false, into b0: inout InstanceBuckets,
                             shadows: inout [SIMD4<Float>], emitters: inout EmitterBuckets) {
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

        var base = T(a.pos + SIMD3(0, bob, 0)) * .rotationY(a.yaw)
        if sway != 0 { base = base * .rotationZ(sway) }
        if let held { PropRender.appendHeld(held, avatarBase: base, into: &b, emitters: &emitters) }

        let body = p.bodyColor.v3, head = p.headColor.v3, hat = p.hatColor.v3
        let black = SIMD3<Float>(0.08, 0.08, 0.1), white = SIMD3<Float>(0.97, 0.97, 0.97)

        b.add(.capsule, base * T(0, 0.5, 0), body)
        b.add(.sphere, base * T(0, 1.3, 0) * S(0.56), head)
        b.add(.sphere, base * T(lh) * S(0.15), p.bodyColor.scaled(0.85).v3)
        b.add(.sphere, base * T(rh) * S(0.15), p.bodyColor.scaled(0.85).v3)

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

        shadows.append(SIMD4(a.pos.x, a.pos.z, max(0.2, 0.5 - (bob + a.pos.y) * 0.2), 0.35 * max(0.3, 1 - a.pos.y * 0.5)))
    }
}
