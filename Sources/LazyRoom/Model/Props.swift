import simd

/// GPU particle effect types. Must match the `switch` in the particle shader.
enum ParticleType: Int, CaseIterable {
    case fog = 0, fountain, sparkler, bubbles, confetti, fire, smoke
    case swirl      // teleporter pads (tinted with the pad's color)
    case burst      // one-shot spark pop (a drone getting swatted); emitter misc.x = start time

    /// Particles drawn per emitter.
    var count: Int {
        switch self {
        case .fog: return 40
        case .fountain: return 140
        case .sparkler: return 50
        case .bubbles: return 30
        case .confetti: return 110
        case .fire: return 36
        case .smoke: return 18
        case .swirl: return 44
        case .burst: return 36
        }
    }

    /// Glowing effects add light; the rest are alpha-blended.
    var additive: Bool { self == .fountain || self == .sparkler || self == .fire || self == .swirl || self == .burst }
}

/// A particle emitter attached to a piece of furniture, in the item's local space.
struct Effect {
    var type: ParticleType
    var pos: SIMD3<Float>
    var dir: SIMD3<Float> = [0, 1, 0]
    var color: SIMD3<Float> = [1, 1, 1]
    var useItemColor = false     // take the color from the furniture (teleporter pads)
}

/// Things you can pick up, throw and use.
enum PropKind: String, Codable, CaseIterable, Identifiable {
    case beachBall, frisbee, rubberDuck, balloon, umbrella, sparkler, droneLauncher, dish

    var id: String { rawValue }

    var label: String {
        switch self {
        case .beachBall: return "Beach ball"
        case .frisbee: return "Frisbee"
        case .rubberDuck: return "Rubber duck"
        case .balloon: return "Balloon"
        case .umbrella: return "Umbrella"
        case .sparkler: return "Sparkler"
        case .droneLauncher: return "Drone launcher"
        case .dish: return "Dish"
        }
    }

    var emoji: String {
        switch self {
        case .beachBall: return "🏐"
        case .frisbee: return "🥏"
        case .rubberDuck: return "🦆"
        case .balloon: return "🎈"
        case .umbrella: return "☂️"
        case .sparkler: return "🎇"
        case .droneLauncher: return "🚁"
        case .dish: return "🍽️"
        }
    }

    /// What the "use" key does, for the on-screen hint.
    var useLabel: String {
        switch self {
        case .beachBall: return "toss up"
        case .frisbee: return "spin toss"
        case .rubberDuck: return "squeak"
        case .balloon: return "let go"
        case .umbrella: return "open / close"
        case .sparkler: return "light / put out"
        case .droneLauncher: return "recall your drones"
        case .dish: return "eat"
        }
    }

    var defaultColor: RGB {
        switch self {
        case .beachBall: return RGB(hex: 0xE84A5F)
        case .frisbee: return RGB(hex: 0x3FA7D6)
        case .rubberDuck: return RGB(hex: 0xFFD23F)
        case .balloon: return RGB(hex: 0xEE4266)
        case .umbrella: return RGB(hex: 0x7B5EA7)
        case .sparkler: return RGB(hex: 0x9A9A9A)
        case .droneLauncher: return RGB(hex: 0xF26B1D)
        case .dish: return RGB(hex: 0xF4F1EA)
        }
    }

    var phys: PropPhysics {
        switch self {
        case .beachBall: return PropPhysics(radius: 0.25, gravity: 6.0, restitution: 0.72, drag: 0.35, friction: 0.9, buoyancy: 0, throwSpeed: 8.5)
        case .frisbee: return PropPhysics(radius: 0.05, gravity: 3.2, restitution: 0.25, drag: 0.25, friction: 3.5, buoyancy: 0, throwSpeed: 10)
        case .rubberDuck: return PropPhysics(radius: 0.09, gravity: 9.8, restitution: 0.45, drag: 0.1, friction: 4.0, buoyancy: 0, throwSpeed: 8)
        case .balloon: return PropPhysics(radius: 0.2, gravity: 0, restitution: 0.3, drag: 1.6, friction: 2.0, buoyancy: 0.9, throwSpeed: 2.5)
        case .umbrella: return PropPhysics(radius: 0.06, gravity: 9.8, restitution: 0.2, drag: 0.2, friction: 5.0, buoyancy: 0, throwSpeed: 5)
        case .sparkler: return PropPhysics(radius: 0.03, gravity: 9.8, restitution: 0.25, drag: 0.1, friction: 5.0, buoyancy: 0, throwSpeed: 6)
        case .droneLauncher: return PropPhysics(radius: 0.12, gravity: 9.8, restitution: 0.2, drag: 0.1, friction: 5.0, buoyancy: 0, throwSpeed: 5)
        case .dish: return PropPhysics(radius: 0.13, gravity: 9.8, restitution: 0.15, drag: 0.1, friction: 6.0, buoyancy: 0, throwSpeed: 8)
        }
    }
}

struct PropPhysics {
    let radius: Float
    let gravity: Float
    let restitution: Float
    let drag: Float
    let friction: Float      // horizontal slowdown while resting on something
    let buoyancy: Float      // upward pull (balloons)
    let throwSpeed: Float    // at full charge
}

let kMaxPropsPerRoom = 40

struct Prop: Codable, Equatable, Identifiable {
    var id: UInt32
    var kind: PropKind
    var color: RGB
    var pos: SIMD3<Float>
    var holder: UInt32 = 0   // peer id, 0 = lying around
    var on = false           // umbrella open, sparkler lit
    var dish: Dish? = nil    // what's on the plate (kind == .dish)

    func sanitized(in room: Room) -> Prop {
        var p = self
        let r = kind.phys.radius
        func c(_ v: Float, _ lo: Float, _ hi: Float) -> Float { v.isFinite ? min(max(v, lo), hi) : (lo + hi) / 2 }
        p.pos = SIMD3(c(pos.x, -room.width / 2 + r, room.width / 2 - r),
                      c(pos.y, r, kWallHeight - r),
                      c(pos.z, -room.depth / 2 + r, room.depth / 2 - r))
        p.color = color.sanitized()
        return p
    }
}
