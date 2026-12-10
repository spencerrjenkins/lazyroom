import simd

/// Primitive meshes. All furniture and avatars are built from these, so the
/// whole scene renders with one instanced draw call per mesh kind.
enum MeshKind: Int, CaseIterable {
    case cube, cylinder, sphere, cone, capsule, quad
}

enum Tint {
    case primary(Float)          // item color × shade
    case fixed(UInt32)
    case glow(UInt32, Float)     // fixed color, partially self-lit
    case primaryGlow(Float)
}

struct Part {
    var mesh: MeshKind
    var pos: SIMD3<Float>
    var size: SIMD3<Float>
    var tint: Tint
    var rotZ: Float = 0
    var rotY: Float = 0
}

struct FurnitureSpec {
    let label: String
    let symbol: String
    let defaultColor: RGB
    let half: SIMD2<Float>
    let height: Float
    let solid: Bool
    let seats: [SIMD2<Float>]
    let seatHeight: Float
    let parts: [Part]
    var effects: [Effect] = []

    var isEffect: Bool { !effects.isEmpty }
}

enum FurnitureKind: String, Codable, CaseIterable, Identifiable {
    case couch, armchair, beanbag, coffeeTable, diningTable, desk, chair, tv, lamp, plant, rug, bookshelf, bed, kitchenCounter, fridge
    case fogMachine, bubbleMachine, sparkFountain, confettiCannon, campfire
    case arcadeCabinet, stove, poolTable
    case lowWall, crawlWall, energyDrink
    case laserBase
    case hedge, mazeShelf, crateWall, arcadeWall, mazePillar, mazeStart, mazeGoal, teleporter

    var id: String { rawValue }
    var spec: FurnitureSpec { FurnitureCatalog.specs[self]! }

    /// Shown in their own "Maze pieces" section of the editor.
    var isMazePiece: Bool {
        switch self {
        case .hedge, .mazeShelf, .crateWall, .arcadeWall, .mazePillar, .mazeStart, .mazeGoal, .teleporter: return true
        default: return false
        }
    }

    /// Chase arena pieces: their own section of the editor.
    var isArenaPiece: Bool { self == .lowWall || self == .crawlWall || self == .energyDrink }

    /// Only laser tag maps have these; placing one anywhere else would do nothing.
    var isLaserPiece: Bool { self == .laserBase }

    /// Height of the surface you can land on. Backrests, monitors and the like don't count:
    /// you stand on the seat or the desktop.
    var walkTop: Float {
        switch self {
        case .couch, .armchair: return 0.56
        case .beanbag: return 0.5
        case .chair: return 0.52
        case .desk: return 0.77
        case .bed: return 0.66
        case .crawlWall: return 2.3   // climbing over one isn't the point
        default: return spec.height
        }
    }

    /// What clicking it (or E next to it) opens.
    var interaction: Interaction? {
        switch self {
        case .desk, .arcadeCabinet: return .computer
        case .fridge: return .fridge
        case .kitchenCounter: return .counter
        case .stove: return .stove
        case .poolTable: return .pool
        default: return nil
        }
    }

    enum Interaction { case computer, fridge, counter, stove, pool }

    /// Clicking switches it on/off. Pads you walk onto (teleporters, the goal) don't,
    /// or you'd switch them off by clicking where you want to go.
    var clickToggles: Bool { spec.isEffect && spec.solid }
}

private func P(_ m: MeshKind, _ p: SIMD3<Float>, _ s: SIMD3<Float>, _ t: Tint, rotZ: Float = 0, rotY: Float = 0) -> Part {
    Part(mesh: m, pos: p, size: s, tint: t, rotZ: rotZ, rotY: rotY)
}

enum FurnitureCatalog {
    static let specs: [FurnitureKind: FurnitureSpec] = {
        var d: [FurnitureKind: FurnitureSpec] = [:]
        let dark: UInt32 = 0x2A2A2E
        let wood: UInt32 = 0x8B6A4A

        func sofa(width w: Float) -> [Part] {
            var p: [Part] = [
                P(.cube, [0, 0.22, 0.02], [w, 0.34, 0.86], .primary(1.0)),
                P(.cube, [0, 0.62, -0.33], [w, 0.62, 0.22], .primary(0.88)),
                P(.cube, [-(w / 2 - 0.09), 0.38, 0.02], [0.18, 0.42, 0.86], .primary(0.82)),
                P(.cube, [(w / 2 - 0.09), 0.38, 0.02], [0.18, 0.42, 0.86], .primary(0.82)),
            ]
            let inner = w - 0.36
            let n = w > 1.5 ? 2 : 1
            let cw = inner / Float(n)
            for i in 0..<n {
                let x = -inner / 2 + cw * (Float(i) + 0.5)
                p.append(P(.cube, [x, 0.44, 0.08], [cw - 0.04, 0.12, 0.66], .primary(1.12)))
            }
            return p
        }

        d[.couch] = FurnitureSpec(label: "Couch", symbol: "sofa", defaultColor: RGB(hex: 0x5B7DB1),
                                  half: [1.0, 0.45], height: 0.95, solid: true,
                                  seats: [[-0.45, 0.05], [0.45, 0.05]], seatHeight: 0.5, parts: sofa(width: 2.0))
        d[.armchair] = FurnitureSpec(label: "Armchair", symbol: "chair.lounge", defaultColor: RGB(hex: 0xC0703A),
                                     half: [0.5, 0.45], height: 0.95, solid: true,
                                     seats: [[0, 0.05]], seatHeight: 0.5, parts: sofa(width: 1.0))
        d[.beanbag] = FurnitureSpec(label: "Beanbag", symbol: "circle.fill", defaultColor: RGB(hex: 0xE0A030),
                                    half: [0.45, 0.45], height: 0.6, solid: true,
                                    seats: [[0, 0.02]], seatHeight: 0.4, parts: [
                                        P(.sphere, [0, 0.25, 0], [0.95, 0.55, 0.95], .primary(1)),
                                        P(.sphere, [0, 0.42, -0.22], [0.7, 0.5, 0.4], .primary(0.9)),
                                    ])
        d[.coffeeTable] = FurnitureSpec(label: "Coffee table", symbol: "rectangle.fill", defaultColor: RGB(hex: 0x8B5E3C),
                                        half: [0.6, 0.32], height: 0.43, solid: true, seats: [], seatHeight: 0, parts: [
                                            P(.cube, [0, 0.4, 0], [1.2, 0.06, 0.64], .primary(1)),
                                            P(.cylinder, [-0.52, 0.19, -0.25], [0.06, 0.38, 0.06], .primary(0.7)),
                                            P(.cylinder, [0.52, 0.19, -0.25], [0.06, 0.38, 0.06], .primary(0.7)),
                                            P(.cylinder, [-0.52, 0.19, 0.25], [0.06, 0.38, 0.06], .primary(0.7)),
                                            P(.cylinder, [0.52, 0.19, 0.25], [0.06, 0.38, 0.06], .primary(0.7)),
                                        ])
        d[.diningTable] = FurnitureSpec(label: "Table", symbol: "table.furniture", defaultColor: RGB(hex: 0xA0754F),
                                        half: [0.8, 0.45], height: 0.78, solid: true, seats: [], seatHeight: 0, parts: [
                                            P(.cube, [0, 0.75, 0], [1.6, 0.06, 0.9], .primary(1)),
                                            P(.cube, [-0.72, 0.36, -0.37], [0.07, 0.72, 0.07], .primary(0.7)),
                                            P(.cube, [0.72, 0.36, -0.37], [0.07, 0.72, 0.07], .primary(0.7)),
                                            P(.cube, [-0.72, 0.36, 0.37], [0.07, 0.72, 0.07], .primary(0.7)),
                                            P(.cube, [0.72, 0.36, 0.37], [0.07, 0.72, 0.07], .primary(0.7)),
                                        ])
        d[.desk] = FurnitureSpec(label: "Computer desk", symbol: "desktopcomputer", defaultColor: RGB(hex: 0x9C7A54),
                                 half: [0.7, 0.35], height: 1.3, solid: true, seats: [], seatHeight: 0, parts: [
                                     P(.cube, [0, 0.74, 0], [1.4, 0.05, 0.7], .primary(1)),
                                     P(.cylinder, [-0.64, 0.36, -0.29], [0.05, 0.72, 0.05], .fixed(dark)),
                                     P(.cylinder, [0.64, 0.36, -0.29], [0.05, 0.72, 0.05], .fixed(dark)),
                                     P(.cylinder, [-0.64, 0.36, 0.29], [0.05, 0.72, 0.05], .fixed(dark)),
                                     P(.cylinder, [0.64, 0.36, 0.29], [0.05, 0.72, 0.05], .fixed(dark)),
                                     P(.cube, [0, 0.86, -0.2], [0.06, 0.2, 0.06], .fixed(dark)),
                                     P(.cube, [0, 1.08, -0.2], [0.66, 0.4, 0.04], .fixed(0x1C1C20)),
                                     P(.cube, [0, 1.08, -0.177], [0.6, 0.34, 0.01], .glow(0x6FB8FF, 0.85)),
                                     P(.cube, [0, 0.775, 0.1], [0.45, 0.02, 0.15], .fixed(0x444448)),
                                 ])
        d[.chair] = FurnitureSpec(label: "Chair", symbol: "chair", defaultColor: RGB(hex: 0x3A3A44),
                                  half: [0.27, 0.27], height: 1.06, solid: true,
                                  seats: [[0, 0]], seatHeight: 0.52, parts: [
                                      P(.cube, [0, 0.48, 0], [0.5, 0.08, 0.5], .primary(1)),
                                      P(.cube, [0, 0.8, -0.22], [0.48, 0.52, 0.06], .primary(0.9)),
                                      P(.cylinder, [0, 0.25, 0], [0.06, 0.42, 0.06], .fixed(dark)),
                                      P(.cylinder, [0, 0.03, 0], [0.5, 0.05, 0.5], .fixed(dark)),
                                  ])
        d[.tv] = FurnitureSpec(label: "TV", symbol: "tv", defaultColor: RGB(hex: 0x7A5A40),
                               half: [0.8, 0.25], height: 1.4, solid: true, seats: [], seatHeight: 0, parts: [
                                   P(.cube, [0, 0.25, 0], [1.6, 0.5, 0.45], .primary(1)),
                                   P(.cube, [0, 0.98, -0.05], [1.4, 0.8, 0.06], .fixed(0x18181C)),
                                   P(.cube, [0, 0.98, -0.017], [1.32, 0.72, 0.01], .glow(0x3A6EA5, 0.8)),
                               ])
        d[.lamp] = FurnitureSpec(label: "Floor lamp", symbol: "lamp.floor", defaultColor: RGB(hex: 0xF4D9A0),
                                 half: [0.2, 0.2], height: 1.72, solid: true, seats: [], seatHeight: 0, parts: [
                                     P(.cylinder, [0, 0.02, 0], [0.34, 0.04, 0.34], .fixed(dark)),
                                     P(.cylinder, [0, 0.75, 0], [0.04, 1.45, 0.04], .fixed(dark)),
                                     P(.cylinder, [0, 1.55, 0], [0.42, 0.32, 0.42], .primaryGlow(0.75)),
                                 ])
        d[.plant] = FurnitureSpec(label: "Plant", symbol: "leaf", defaultColor: RGB(hex: 0xC4683F),
                                  half: [0.25, 0.25], height: 1.3, solid: true, seats: [], seatHeight: 0, parts: [
                                      P(.cylinder, [0, 0.2, 0], [0.4, 0.4, 0.4], .primary(1)),
                                      P(.sphere, [0, 0.72, 0], [0.62, 0.7, 0.62], .fixed(0x4E9A4A)),
                                      P(.sphere, [0.12, 1.02, 0.06], [0.42, 0.48, 0.42], .fixed(0x62B35A)),
                                      P(.sphere, [-0.14, 0.95, -0.08], [0.36, 0.4, 0.36], .fixed(0x3F8A40)),
                                  ])
        d[.rug] = FurnitureSpec(label: "Rug", symbol: "square.fill", defaultColor: RGB(hex: 0xB04A5A),
                                half: [1.2, 0.8], height: 0.03, solid: false, seats: [], seatHeight: 0, parts: [
                                    P(.cube, [0, 0.01, 0], [2.4, 0.02, 1.6], .primary(1)),
                                    P(.cube, [0, 0.015, 0], [2.0, 0.03, 1.2], .primary(1.22)),
                                ])
        d[.bookshelf] = FurnitureSpec(label: "Bookshelf", symbol: "books.vertical", defaultColor: RGB(hex: 0x7A5236),
                                      half: [0.5, 0.18], height: 1.8, solid: true, seats: [], seatHeight: 0, parts: [
                                          P(.cube, [0, 0.9, 0], [1.0, 1.8, 0.36], .primary(1)),
                                          P(.cube, [-0.24, 0.36, 0.04], [0.4, 0.3, 0.3], .fixed(0xC0504D)),
                                          P(.cube, [0.22, 0.36, 0.04], [0.42, 0.3, 0.3], .fixed(0x4F81BD)),
                                          P(.cube, [-0.22, 0.82, 0.04], [0.44, 0.3, 0.3], .fixed(0x9BBB59)),
                                          P(.cube, [0.25, 0.82, 0.04], [0.38, 0.3, 0.3], .fixed(0xF79646)),
                                          P(.cube, [-0.25, 1.28, 0.04], [0.38, 0.3, 0.3], .fixed(0x8064A2)),
                                          P(.cube, [0.21, 1.28, 0.04], [0.44, 0.3, 0.3], .fixed(0x4BACC6)),
                                      ])
        d[.bed] = FurnitureSpec(label: "Bed", symbol: "bed.double", defaultColor: RGB(hex: 0x6C8EBF),
                                half: [0.75, 1.06], height: 1.0, solid: true,
                                seats: [[-0.3, 0.3], [0.3, 0.3]], seatHeight: 0.6, parts: [
                                    P(.cube, [0, 0.18, 0], [1.5, 0.36, 2.1], .fixed(wood)),
                                    P(.cube, [0, 0.45, 0.02], [1.42, 0.2, 2.0], .fixed(0xF2F2F2)),
                                    P(.cube, [0, 0.5, -1.02], [1.5, 1.0, 0.08], .fixed(0x6E523A)),
                                    P(.cube, [0, 0.6, -0.75], [0.9, 0.12, 0.36], .fixed(0xFFFFFF)),
                                    P(.cube, [0, 0.57, 0.3], [1.46, 0.08, 1.3], .primary(1)),
                                ])
        d[.kitchenCounter] = FurnitureSpec(label: "Counter", symbol: "cabinet", defaultColor: RGB(hex: 0xE8E2D6),
                                           half: [0.92, 0.32], height: 0.93, solid: true, seats: [], seatHeight: 0, parts: [
                                               P(.cube, [0, 0.44, 0], [1.8, 0.88, 0.6], .primary(1)),
                                               P(.cube, [0, 0.905, 0.01], [1.84, 0.05, 0.64], .fixed(0x4A4A4E)),
                                               P(.cube, [0, 0.7, 0.305], [1.6, 0.03, 0.02], .fixed(0x888888)),
                                           ])
        d[.fridge] = FurnitureSpec(label: "Fridge", symbol: "refrigerator", defaultColor: RGB(hex: 0xDADDE2),
                                   half: [0.4, 0.36], height: 1.9, solid: true, seats: [], seatHeight: 0, parts: [
                                       P(.cube, [0, 0.95, 0], [0.8, 1.9, 0.7], .primary(1)),
                                       P(.cube, [0, 1.1, 0.352], [0.78, 0.015, 0.01], .fixed(0x777777)),
                                       P(.cube, [0.3, 1.45, 0.37], [0.04, 0.4, 0.04], .fixed(0x666666)),
                                       P(.cube, [0.3, 0.75, 0.37], [0.04, 0.3, 0.04], .fixed(0x666666)),
                                   ])
        // ---- Effects: furniture with GPU particle emitters. Click one to switch it on/off.
        d[.fogMachine] = FurnitureSpec(label: "Fog machine", symbol: "cloud.fog.fill", defaultColor: RGB(hex: 0x2E2E34),
                                       half: [0.25, 0.3], height: 0.3, solid: true, seats: [], seatHeight: 0, parts: [
                                           P(.cube, [0, 0.14, 0], [0.42, 0.24, 0.55], .primary(1)),
                                           P(.cube, [0, 0.14, 0.3], [0.14, 0.1, 0.08], .fixed(0x777777)),
                                           P(.cube, [0.12, 0.27, -0.12], [0.06, 0.03, 0.06], .glow(0xFF3B30, 0.9)),
                                       ], effects: [Effect(type: .fog, pos: [0, 0.16, 0.36], dir: [0, 0, 1], color: [0.86, 0.88, 0.92])])
        d[.bubbleMachine] = FurnitureSpec(label: "Bubble machine", symbol: "bubbles.and.sparkles", defaultColor: RGB(hex: 0x3FA7D6),
                                          half: [0.2, 0.2], height: 0.5, solid: true, seats: [], seatHeight: 0, parts: [
                                              P(.cylinder, [0, 0.16, 0], [0.36, 0.32, 0.36], .primary(1)),
                                              P(.cube, [0, 0.38, 0.06], [0.2, 0.14, 0.24], .primary(1.25)),
                                              P(.cylinder, [0, 0.4, 0.2], [0.14, 0.02, 0.14], .fixed(0xFFFFFF)),
                                          ], effects: [Effect(type: .bubbles, pos: [0, 0.42, 0.22], dir: [0, 0.3, 1])])
        d[.sparkFountain] = FurnitureSpec(label: "Spark fountain", symbol: "sparkles", defaultColor: RGB(hex: 0xC0392B),
                                          half: [0.15, 0.15], height: 0.35, solid: true, seats: [], seatHeight: 0, parts: [
                                              P(.cylinder, [0, 0.03, 0], [0.32, 0.06, 0.32], .fixed(0x333333)),
                                              P(.cone, [0, 0.2, 0], [0.22, 0.3, 0.22], .primary(1)),
                                              P(.sphere, [0, 0.36, 0], [0.06, 0.06, 0.06], .glow(0xFFE08A, 1)),
                                          ], effects: [Effect(type: .fountain, pos: [0, 0.37, 0])])
        d[.confettiCannon] = FurnitureSpec(label: "Confetti cannon", symbol: "party.popper.fill", defaultColor: RGB(hex: 0x9B5DE5),
                                           half: [0.2, 0.2], height: 0.6, solid: true, seats: [], seatHeight: 0, parts: [
                                               P(.cylinder, [0, 0.05, 0], [0.4, 0.1, 0.4], .fixed(0x444444)),
                                               P(.cylinder, [0, 0.34, 0], [0.2, 0.5, 0.2], .primary(1)),
                                               P(.cylinder, [0, 0.6, 0], [0.24, 0.04, 0.24], .primary(1.3)),
                                           ], effects: [Effect(type: .confetti, pos: [0, 0.62, 0])])
        d[.campfire] = FurnitureSpec(label: "Campfire", symbol: "flame.fill", defaultColor: RGB(hex: 0x6B4A2F),
                                     half: [0.42, 0.42], height: 0.3, solid: true, seats: [], seatHeight: 0, parts: [
                                         P(.cylinder, [0, 0.08, 0], [0.12, 0.7, 0.12], .primary(1), rotZ: .pi / 2),
                                         P(.cylinder, [0, 0.16, 0], [0.12, 0.7, 0.12], .primary(0.85), rotZ: .pi / 2, rotY: .pi / 2),
                                         P(.sphere, [0.4, 0.06, 0], [0.2, 0.14, 0.2], .fixed(0x8A8A8A)),
                                         P(.sphere, [-0.4, 0.06, 0], [0.2, 0.14, 0.2], .fixed(0x7A7A7A)),
                                         P(.sphere, [0, 0.06, 0.4], [0.2, 0.14, 0.2], .fixed(0x8A8A8A)),
                                         P(.sphere, [0, 0.06, -0.4], [0.2, 0.14, 0.2], .fixed(0x7A7A7A)),
                                         P(.sphere, [0, 0.12, 0], [0.3, 0.1, 0.3], .glow(0xFF7A1A, 0.9)),
                                     ], effects: [Effect(type: .fire, pos: [0, 0.12, 0]), Effect(type: .smoke, pos: [0, 0.9, 0])])
        d[.arcadeCabinet] = FurnitureSpec(label: "Arcade cabinet", symbol: "gamecontroller.fill", defaultColor: RGB(hex: 0x3A2D6B),
                                          half: [0.35, 0.32], height: 1.8, solid: true, seats: [], seatHeight: 0, parts: [
                                              P(.cube, [0, 0.9, -0.03], [0.7, 1.8, 0.58], .primary(1)),
                                              P(.cube, [0, 1.3, 0.265], [0.56, 0.44, 0.04], .glow(0x7CF7FF, 0.9)),
                                              P(.cube, [0, 0.95, 0.2], [0.7, 0.08, 0.3], .fixed(dark)),
                                              P(.sphere, [-0.12, 1.03, 0.22], [0.06, 0.06, 0.06], .glow(0xFF3B5C, 1)),
                                              P(.sphere, [0.1, 1.0, 0.24], [0.05, 0.03, 0.05], .glow(0xFFE14D, 1)),
                                              P(.cube, [0, 1.7, 0.27], [0.66, 0.16, 0.05], .glow(0xFF5CD6, 0.9)),
                                          ])
        d[.stove] = FurnitureSpec(label: "Stove", symbol: "oven", defaultColor: RGB(hex: 0xC9CDD2),
                                  half: [0.45, 0.32], height: 0.93, solid: true, seats: [], seatHeight: 0, parts: [
                                      P(.cube, [0, 0.44, 0], [0.9, 0.88, 0.62], .primary(1)),
                                      P(.cube, [0, 0.9, 0], [0.92, 0.04, 0.64], .fixed(0x202024)),
                                      P(.cylinder, [-0.22, 0.925, -0.14], [0.2, 0.012, 0.2], .fixed(0x3A3A40)),
                                      P(.cylinder, [0.22, 0.925, -0.14], [0.2, 0.012, 0.2], .fixed(0x3A3A40)),
                                      P(.cylinder, [-0.22, 0.925, 0.14], [0.2, 0.012, 0.2], .fixed(0x3A3A40)),
                                      P(.cylinder, [0.22, 0.925, 0.14], [0.2, 0.012, 0.2], .fixed(0x3A3A40)),
                                      P(.cube, [0, 0.42, 0.312], [0.66, 0.42, 0.012], .fixed(0x18181C)),
                                      P(.cube, [0, 0.68, 0.33], [0.62, 0.03, 0.03], .fixed(0x88888E)),
                                      P(.cylinder, [-0.28, 0.8, 0.32], [0.06, 0.03, 0.06], .fixed(0x2A2A2E)),
                                      P(.cylinder, [-0.09, 0.8, 0.32], [0.06, 0.03, 0.06], .fixed(0x2A2A2E)),
                                      P(.cylinder, [0.09, 0.8, 0.32], [0.06, 0.03, 0.06], .fixed(0x2A2A2E)),
                                      P(.cylinder, [0.28, 0.8, 0.32], [0.06, 0.03, 0.06], .fixed(0x2A2A2E)),
                                  ])
        // The felt and everything on it line up with PoolTable's constants (local x is the long side).
        var pool: [Part] = [
            P(.cube, [0, 0.7, 0], [2.6, 0.2, 1.44], .primary(1)),
            P(.cube, [0, kPoolFeltY - 0.01, 0], [PoolTable.halfX * 2 + 0.02, 0.02, PoolTable.halfZ * 2 + 0.02], .fixed(0x1E7A4C)),
            P(.cube, [0, 0.85, -(PoolTable.halfZ + 0.08)], [2.56, 0.1, 0.16], .primary(1.14)),
            P(.cube, [0, 0.85, PoolTable.halfZ + 0.08], [2.56, 0.1, 0.16], .primary(1.14)),
            P(.cube, [-(PoolTable.halfX + 0.08), 0.85, 0], [0.16, 0.1, 1.44], .primary(1.14)),
            P(.cube, [PoolTable.halfX + 0.08, 0.85, 0], [0.16, 0.1, 1.44], .primary(1.14)),
        ]
        for x: Float in [-1.16, 1.16] { for z: Float in [-0.6, 0.6] { pool.append(P(.cube, [x, 0.3, z], [0.14, 0.6, 0.14], .primary(0.75))) } }
        for p in PoolTable.pockets { pool.append(P(.cylinder, [p.x, kPoolFeltY + 0.002, p.y], [0.19, 0.02, 0.19], .fixed(0x0A0A0C))) }
        d[.poolTable] = FurnitureSpec(label: "Pool table", symbol: "8.circle.fill", defaultColor: RGB(hex: 0x6A3F24),
                                      half: [1.3, 0.72], height: 0.9, solid: true, seats: [], seatHeight: 0, parts: pool)
        // ---- Chase arena pieces.
        d[.lowWall] = FurnitureSpec(label: "Low wall", symbol: "rectangle.fill", defaultColor: RGB(hex: 0x8D5A3A),
                                    half: [0.62, 0.16], height: 0.72, solid: true, seats: [], seatHeight: 0, parts: [
                                        P(.cube, [0, 0.35, 0], [1.24, 0.7, 0.32], .primary(1)),
                                        P(.cube, [0, 0.71, 0], [1.28, 0.03, 0.36], .glow(0xFFB020, 0.7)),
                                    ])
        d[.crawlWall] = FurnitureSpec(label: "Crawl gap", symbol: "arrow.down.to.line", defaultColor: RGB(hex: 0x1E1B2E),
                                      half: [0.62, 0.14], height: 2.3, solid: true, seats: [], seatHeight: 0, parts: [
                                          P(.cube, [0, 1.52, 0], [1.24, 1.56, 0.26], .primary(1)),
                                          P(.cube, [-0.56, 0.37, 0], [0.12, 0.74, 0.26], .primary(0.8)),
                                          P(.cube, [0.56, 0.37, 0], [0.12, 0.74, 0.26], .primary(0.8)),
                                          P(.cube, [0, 0.76, 0], [1.24, 0.04, 0.28], .glow(0x38F58A, 0.95)),
                                      ])
        d[.energyDrink] = FurnitureSpec(label: "Energy drink", symbol: "bolt.fill", defaultColor: RGB(hex: 0x38F58A),
                                        half: [0.3, 0.3], height: 0.55, solid: false, seats: [], seatHeight: 0, parts: [
                                            P(.cylinder, [0, 0.015, 0], [0.56, 0.03, 0.56], .fixed(0x202028)),
                                            P(.cylinder, [0, 0.3, 0], [0.14, 0.36, 0.14], .primaryGlow(0.85)),
                                            P(.cylinder, [0, 0.49, 0], [0.11, 0.03, 0.11], .fixed(0xC8CCD2)),
                                        ], effects: [Effect(type: .swirl, pos: [0, 0.05, 0], useItemColor: true)])

        // A team's home base: shoot the glowing core.
        d[.laserBase] = FurnitureSpec(label: "Home base", symbol: "target", defaultColor: RGB(hex: 0xFF4B4B),
                                      half: [0.5, 0.5], height: 2.1, solid: true, seats: [], seatHeight: 0, parts: [
                                          P(.cylinder, [0, 0.12, 0], [1.0, 0.24, 1.0], .fixed(0x23252E)),
                                          P(.cylinder, [0, 0.26, 0], [0.86, 0.05, 0.86], .primaryGlow(0.9)),
                                          P(.cylinder, [0, 1.15, 0], [0.5, 1.7, 0.5], .primaryGlow(0.75)),
                                          P(.cylinder, [0, 2.03, 0], [0.8, 0.14, 0.8], .fixed(0x23252E)),
                                          P(.cube, [0.38, 1.1, 0], [0.07, 1.8, 0.07], .fixed(0x3A3D4A)),
                                          P(.cube, [-0.38, 1.1, 0], [0.07, 1.8, 0.07], .fixed(0x3A3D4A)),
                                          P(.cube, [0, 1.1, 0.38], [0.07, 1.8, 0.07], .fixed(0x3A3D4A)),
                                          P(.cube, [0, 1.1, -0.38], [0.07, 1.8, 0.07], .fixed(0x3A3D4A)),
                                      ])

        // ---- Maze pieces. A wall piece fills the gap between two pillars 1.5 m apart.
        let wallHalf: SIMD2<Float> = [0.62, 0.14]
        d[.hedge] = FurnitureSpec(label: "Hedge wall", symbol: "leaf.fill", defaultColor: RGB(hex: 0x5BA653),
                                  half: wallHalf, height: 2.3, solid: true, seats: [], seatHeight: 0, parts: [
                                      P(.cube, [0, 1.1, 0], [1.24, 2.2, 0.28], .primary(1)),
                                      P(.sphere, [-0.36, 2.2, 0], [0.62, 0.34, 0.34], .primary(1.15)),
                                      P(.sphere, [0.34, 2.22, 0], [0.62, 0.3, 0.34], .primary(1.08)),
                                      P(.sphere, [0.18, 0.75, 0.02], [0.6, 0.55, 0.34], .primary(0.86)),
                                      P(.sphere, [-0.25, 1.55, -0.02], [0.55, 0.5, 0.34], .primary(0.92)),
                                  ])
        d[.mazeShelf] = FurnitureSpec(label: "Tall bookcase", symbol: "books.vertical.fill", defaultColor: RGB(hex: 0x7A5238),
                                      half: wallHalf, height: 2.4, solid: true, seats: [], seatHeight: 0, parts: [
                                          P(.cube, [0, 1.2, 0], [1.24, 2.4, 0.28], .primary(1)),
                                          P(.cube, [0, 0.45, 0], [1.08, 0.36, 0.3], .fixed(0xA63D40)),
                                          P(.cube, [0.05, 0.95, 0], [1.0, 0.34, 0.3], .fixed(0x3D6FA6)),
                                          P(.cube, [-0.04, 1.45, 0], [1.04, 0.32, 0.3], .fixed(0x6E9E4A)),
                                          P(.cube, [0.02, 1.93, 0], [1.06, 0.3, 0.3], .fixed(0xD9A441)),
                                      ])
        d[.crateWall] = FurnitureSpec(label: "Crate stack", symbol: "shippingbox.fill", defaultColor: RGB(hex: 0xA07A48),
                                      half: wallHalf, height: 2.3, solid: true, seats: [], seatHeight: 0, parts: [
                                          P(.cube, [-0.31, 0.38, 0], [0.6, 0.76, 0.28], .primary(1)),
                                          P(.cube, [0.31, 0.38, 0], [0.6, 0.76, 0.28], .primary(0.84)),
                                          P(.cube, [-0.29, 1.14, 0], [0.62, 0.76, 0.28], .primary(0.9)),
                                          P(.cube, [0.32, 1.14, 0], [0.58, 0.76, 0.28], .primary(1.08)),
                                          P(.cube, [0, 1.9, 0], [1.24, 0.76, 0.28], .primary(0.95)),
                                          P(.cube, [0, 1.9, 0], [1.26, 0.08, 0.3], .fixed(0x5A4630)),
                                      ])
        d[.arcadeWall] = FurnitureSpec(label: "Neon wall", symbol: "light.panel.fill", defaultColor: RGB(hex: 0x1E1B2E),
                                       half: wallHalf, height: 2.3, solid: true, seats: [], seatHeight: 0, parts: [
                                           P(.cube, [0, 1.15, 0], [1.24, 2.3, 0.26], .primary(1)),
                                           P(.cube, [0, 0.42, 0], [1.24, 0.05, 0.28], .glow(0x22D3EE, 0.95)),
                                           P(.cube, [0, 1.62, 0], [1.24, 0.05, 0.28], .glow(0xFF4FD8, 0.95)),
                                           P(.cube, [0, 2.285, 0], [1.24, 0.05, 0.27], .glow(0xA3E635, 0.8)),
                                       ])
        d[.mazePillar] = FurnitureSpec(label: "Pillar", symbol: "rectangle.portrait.fill", defaultColor: RGB(hex: 0x6B6B70),
                                       half: [0.17, 0.17], height: 2.45, solid: true, seats: [], seatHeight: 0, parts: [
                                           P(.cube, [0, 1.2, 0], [0.34, 2.4, 0.34], .primary(1)),
                                           P(.cube, [0, 2.42, 0], [0.4, 0.07, 0.4], .primary(1.25)),
                                       ])
        d[.mazeStart] = FurnitureSpec(label: "Start pad", symbol: "flag.fill", defaultColor: RGB(hex: 0x2ECC71),
                                      half: [0.6, 0.6], height: 0.06, solid: false, seats: [], seatHeight: 0, parts: [
                                          P(.cylinder, [0, 0.015, 0], [1.2, 0.03, 1.2], .fixed(0x2B2B30)),
                                          P(.cylinder, [0, 0.025, 0], [1.05, 0.03, 1.05], .primaryGlow(0.75)),
                                          P(.cylinder, [0, 0.035, 0], [0.8, 0.03, 0.8], .fixed(0x2B2B30)),
                                          P(.cone, [0, 0.05, 0.22], [0.36, 0.02, 0.3], .primaryGlow(0.9), rotZ: 0, rotY: 0),
                                      ])
        d[.mazeGoal] = FurnitureSpec(label: "Trophy (goal)", symbol: "trophy.fill", defaultColor: RGB(hex: 0xF2C14E),
                                     half: [0.6, 0.6], height: 1.9, solid: false, seats: [], seatHeight: 0, parts: [
                                         P(.cylinder, [0, 0.015, 0], [1.2, 0.03, 1.2], .primaryGlow(0.6)),
                                         P(.cylinder, [0, 1.12, 0], [0.26, 0.05, 0.26], .primaryGlow(0.5)),
                                         P(.cylinder, [0, 1.25, 0], [0.06, 0.22, 0.06], .primaryGlow(0.5)),
                                         P(.sphere, [0, 1.5, 0], [0.36, 0.34, 0.36], .primaryGlow(0.7)),
                                         P(.sphere, [0.2, 1.52, 0], [0.1, 0.16, 0.06], .primaryGlow(0.5)),
                                         P(.sphere, [-0.2, 1.52, 0], [0.1, 0.16, 0.06], .primaryGlow(0.5)),
                                     ], effects: [Effect(type: .fountain, pos: [0, 0.05, 0])])
        d[.teleporter] = FurnitureSpec(label: "Teleporter", symbol: "circle.hexagongrid.fill", defaultColor: RGB(hex: 0x22D3EE),
                                       half: [0.5, 0.5], height: 0.08, solid: false, seats: [], seatHeight: 0, parts: [
                                           P(.cylinder, [0, 0.02, 0], [0.98, 0.04, 0.98], .fixed(0x26262C)),
                                           P(.cylinder, [0, 0.035, 0], [0.86, 0.04, 0.86], .primaryGlow(0.95)),
                                           P(.cylinder, [0, 0.05, 0], [0.66, 0.04, 0.66], .fixed(0x18181D)),
                                           P(.cylinder, [0, 0.06, 0], [0.3, 0.03, 0.3], .primaryGlow(0.7)),
                                       ], effects: [Effect(type: .swirl, pos: [0, 0.06, 0], useItemColor: true)])
        return d
    }()
}
