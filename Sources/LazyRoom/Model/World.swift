import Foundation
import simd

let kWallHeight: Float = 2.8
let kRoomSizeRange: ClosedRange<Float> = 4...30
let kMaxItemsPerRoom = 1000   // a large maze uses ~450, a large laser tag map ~600
let kMaxRooms = 20
let kMaxRecordValue: Double = 100_000

struct RoomItem: Codable, Equatable, Identifiable {
    var id: UInt32
    var kind: FurnitureKind
    var x: Float
    var z: Float
    var rot: Int          // quarter turns, 0...3
    var color: RGB
    var on: Bool? = nil   // effects (fog machine etc.); nil means on

    var isOn: Bool { on ?? true }

    var angle: Float { Float(rot & 3) * .pi / 2 }

    /// Half extents of the footprint after rotation (x, z).
    var halfExtents: SIMD2<Float> {
        let h = kind.spec.half
        return rot & 1 == 0 ? h : SIMD2(h.y, h.x)
    }

    var transform: float4x4 { .translation(SIMD3(x, 0, z)) * .rotationY(angle) }

    func sanitized() -> RoomItem {
        var i = self
        // No room is anywhere near this big; numbers that don't fit in an Int crash the pathfinder.
        i.x = x.isFinite ? min(max(x, -60), 60) : 0
        i.z = z.isFinite ? min(max(z, -60), 60) : 0
        i.rot = rot & 3
        i.color = color.sanitized()
        return i
    }
}

struct RoomSettings: Codable, Equatable {
    var id: UInt32
    var name: String
    var width: Float
    var depth: Float
    var wallColor: RGB
    var floorColor: RGB
}

struct Room: Codable, Equatable, Identifiable {
    var id: UInt32
    var name: String
    var width: Float
    var depth: Float
    var wallColor: RGB
    var floorColor: RGB
    var items: [RoomItem]
    var props: [Prop] = []
    var maze: MazeInfo? = nil          // set for generated maze rooms
    var records: [MazeRecord] = []     // best times from start pad to trophy (arenas: longest survivals)
    var arena: ArenaInfo? = nil        // set for generated chase arenas
    var parkour: ParkourInfo? = nil    // set for endless parkour courses (which have no furniture at all)
    var laser: LaserInfo? = nil        // set for generated laser tag maps

    init(id: UInt32, name: String, width: Float, depth: Float, wallColor: RGB, floorColor: RGB, items: [RoomItem], props: [Prop] = []) {
        self.id = id; self.name = name; self.width = width; self.depth = depth
        self.wallColor = wallColor; self.floorColor = floorColor; self.items = items; self.props = props
    }

    /// Lenient decoding so rooms saved before toys existed still load.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UInt32.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        width = try c.decode(Float.self, forKey: .width)
        depth = try c.decode(Float.self, forKey: .depth)
        wallColor = try c.decode(RGB.self, forKey: .wallColor)
        floorColor = try c.decode(RGB.self, forKey: .floorColor)
        items = try c.decode([RoomItem].self, forKey: .items)
        props = try c.decodeIfPresent([Prop].self, forKey: .props) ?? []
        maze = try c.decodeIfPresent(MazeInfo.self, forKey: .maze)
        records = try c.decodeIfPresent([MazeRecord].self, forKey: .records) ?? []
        arena = try c.decodeIfPresent(ArenaInfo.self, forKey: .arena)
        parkour = try c.decodeIfPresent(ParkourInfo.self, forKey: .parkour)
        laser = try c.decodeIfPresent(LaserInfo.self, forKey: .laser)
    }

    /// Generated challenge maps: their layout is the game, so it can't be edited.
    var isChallenge: Bool { maze != nil || arena != nil || parkour != nil || laser != nil }
    /// Seeing over the walls would give the game away.
    var firstPersonOnly: Bool { maze != nil || arena != nil || laser != nil }
    /// Records here are big-is-best numbers (seconds survived, meters, points).
    var biggestRecordWins: Bool { arena != nil || parkour != nil || laser != nil }

    var settings: RoomSettings {
        RoomSettings(id: id, name: name, width: width, depth: depth, wallColor: wallColor, floorColor: floorColor)
    }

    /// Deterministic: host and clients apply the same settings and get the same room.
    /// - clampContents: pull furniture and toys inside the (possibly smaller) walls. Only the host
    ///   does that: it's lossy (shrink then grow leaves things moved), so a client that clamped on
    ///   its own would drift from the host whenever settings arrive coalesced or in another order.
    ///   The host sends whatever it moved.
    mutating func apply(_ s: RoomSettings, clampContents: Bool = true) {
        name = s.name.limited(32)
        if name.isEmpty { name = "Room" }
        if !isChallenge {   // a maze's size is fixed by its grid, an arena's by its layout
            width = s.width.isFinite ? min(max(s.width, kRoomSizeRange.lowerBound), kRoomSizeRange.upperBound) : 8
            depth = s.depth.isFinite ? min(max(s.depth, kRoomSizeRange.lowerBound), kRoomSizeRange.upperBound) : 8
        }
        wallColor = s.wallColor.sanitized()
        floorColor = s.floorColor.sanitized()
        guard clampContents else { return }
        for i in items.indices { items[i] = clampedIntoRoom(items[i]) }
        let me = self
        for i in props.indices { props[i] = props[i].sanitized(in: me) }
    }

    func clampedIntoRoom(_ item: RoomItem) -> RoomItem {
        var it = item.sanitized()
        let h = it.halfExtents
        let mx = max(width / 2 - h.x, 0), mz = max(depth / 2 - h.y, 0)
        it.x = min(max(it.x, -mx), mx)
        it.z = min(max(it.z, -mz), mz)
        return it
    }

    /// Bounds everything about a room that came from outside (the network or the save file).
    /// - keepHolders: true for rooms received from a host (who holds what is live state);
    ///   false when a host loads rooms (nobody holds anything in a fresh session).
    func sanitized(keepHolders: Bool = false) -> Room {
        var r = self
        var seen = Set<UInt32>()
        r.items = Array(items.filter { seen.insert($0.id).inserted }.prefix(kMaxItemsPerRoom))
        seen.removeAll()
        r.props = Array(props.filter { seen.insert($0.id).inserted }.prefix(kMaxPropsPerRoom))
        if !keepHolders { for i in r.props.indices { r.props[i].holder = 0 } }
        r.records = Array(records.filter { $0.seconds.isFinite && $0.seconds > 0 }.prefix(kMaxRecords))
        for i in r.records.indices {
            r.records[i].name = r.records[i].name.limited(24)
            r.records[i].seconds = min(r.records[i].seconds, kMaxRecordValue)
        }
        // One kind of challenge per room: each would otherwise regenerate the map under the other.
        if laser != nil { r.arena = nil; r.maze = nil } else if arena != nil { r.maze = nil }
        if let m = r.maze {
            // Size comes from the grid; reject anything that doesn't fit the room size limits.
            let w = Float(m.cols) * kMazeCell, d = Float(m.rows) * kMazeCell
            if kRoomSizeRange.contains(w) && kRoomSizeRange.contains(d) { r.width = w; r.depth = d } else { r.maze = nil }
        }
        if let a = r.arena {
            let s = Float(a.size)
            if kRoomSizeRange.contains(s) { r.width = s; r.depth = s } else { r.arena = nil }
        }
        if let l = laser { r.laser = l.sanitized(); r.width = Float(r.laser!.size); r.depth = r.width }
        if let p = parkour {
            r.parkour = p.sanitized()
            r.maze = nil; r.arena = nil; r.laser = nil
            r.items = []; r.props = []
            r.width = 8; r.depth = 8
        }
        r.apply(r.settings)
        return r
    }

    /// Furniture and toys are looked up by id alone, house-wide: a room from outside can't bring ids that
    /// are already in use (by a pool table being played on, say).
    func withFreshIDs(avoiding taken: (_ id: UInt32) -> Bool) -> Room {
        var r = self
        for i in r.items.indices where taken(r.items[i].id) { r.items[i].id = randomID() }
        for i in r.props.indices where taken(r.props[i].id) { r.props[i].id = randomID() }
        return r
    }

    /// Where newcomers appear: on the start pad if there is one, otherwise a random
    /// point near the middle of the room that isn't inside solid furniture.
    func spawnPoint() -> SIMD2<Float> {
        if let s = mazeStart {
            return SIMD2(s.x, s.z) + SIMD2(Float.random(in: -0.25...0.25), Float.random(in: -0.25...0.25))
        }
        if parkour != nil { return SIMD2(Float.random(in: -1...1), Float.random(in: 0.2...1.2)) }
        for _ in 0..<40 {
            let p = SIMD2<Float>(Float.random(in: -width * 0.3...width * 0.3), Float.random(in: -depth * 0.3...depth * 0.3))
            if !items.contains(where: { $0.kind.spec.solid && $0.contains(p, margin: 0.35) }) { return p }
        }
        return .zero
    }

    // MARK: Templates

    static func blank(id: UInt32 = randomID(), name: String) -> Room {
        Room(id: id, name: name, width: 8, depth: 7, wallColor: RGB(hex: 0xE9E4DA), floorColor: RGB(hex: 0xB08B62), items: [])
    }

    static func livingRoom(id: UInt32 = randomID(), name: String = "Living Room") -> Room {
        var r = Room(id: id, name: name, width: 10, depth: 8, wallColor: RGB(hex: 0xE8DFD0), floorColor: RGB(hex: 0xA9804F), items: [])
        func add(_ k: FurnitureKind, _ x: Float, _ z: Float, _ rot: Int = 0, _ c: UInt32? = nil) {
            r.items.append(RoomItem(id: randomID(), kind: k, x: x, z: z, rot: rot, color: c.map(RGB.init(hex:)) ?? k.spec.defaultColor))
        }
        add(.rug, 0, -0.6)
        add(.couch, 0, -2.6)
        add(.coffeeTable, 0, -0.9)
        add(.tv, 0, 3.7, 2)
        add(.armchair, 3.0, -0.6, 3)
        add(.beanbag, -2.8, 0.6, 1)
        add(.lamp, -4.4, -3.5)
        add(.plant, 4.5, -3.5)
        add(.plant, 4.5, 3.4)
        add(.bookshelf, -4.78, -1.4, 1)
        add(.bookshelf, -4.78, 1.6, 1, 0x5E4A3A)
        add(.diningTable, 3.2, 2.6)
        add(.chair, 2.6, 1.9, 0, 0x8B6A4A)
        add(.chair, 3.8, 1.9, 0, 0x8B6A4A)
        r.props = [
            Prop(id: randomID(), kind: .beachBall, color: PropKind.beachBall.defaultColor, pos: [1.2, 0.25, 0.8]),
            Prop(id: randomID(), kind: .rubberDuck, color: PropKind.rubberDuck.defaultColor, pos: [0.3, 0.52, -0.9]),
            Prop(id: randomID(), kind: .umbrella, color: PropKind.umbrella.defaultColor, pos: [-3.6, 0.06, -2.2]),
        ]
        return r
    }

    static func gamingDen(id: UInt32 = randomID(), name: String = "Gaming Den") -> Room {
        var r = Room(id: id, name: name, width: 9, depth: 9, wallColor: RGB(hex: 0x3D4466), floorColor: RGB(hex: 0x4A4E5A), items: [])
        func add(_ k: FurnitureKind, _ x: Float, _ z: Float, _ rot: Int = 0, _ c: UInt32? = nil) {
            r.items.append(RoomItem(id: randomID(), kind: k, x: x, z: z, rot: rot, color: c.map(RGB.init(hex:)) ?? k.spec.defaultColor))
        }
        add(.rug, 0, 2.3, 0, 0x2E8B8B)
        add(.desk, -2.4, -4.1, 0)
        add(.chair, -2.4, -3.3, 2)
        add(.desk, 0, -4.1, 0)
        add(.chair, 0, -3.3, 2)
        add(.desk, 2.4, -4.1, 0)
        add(.chair, 2.4, -3.3, 2)
        add(.poolTable, 0, -0.6)
        add(.tv, 0, 4.2, 2)
        add(.beanbag, -1.2, 2.4, 2, 0xE05A8A)
        add(.beanbag, 1.2, 2.4, 2, 0x5AA0E0)
        add(.lamp, 4.1, 4.1, 0, 0xB48CFF)
        add(.plant, -4.1, 4.0)
        add(.fogMachine, -3.9, 2.0, 1)
        add(.sparkFountain, 3.8, 2.6)
        r.props = [
            Prop(id: randomID(), kind: .sparkler, color: PropKind.sparkler.defaultColor, pos: [0.8, 0.03, 1.4]),
            Prop(id: randomID(), kind: .frisbee, color: PropKind.frisbee.defaultColor, pos: [-0.6, 0.05, 1.2]),
            Prop(id: randomID(), kind: .balloon, color: PropKind.balloon.defaultColor, pos: [3.0, kWallHeight - 0.2, 0.5]),
        ]
        return r
    }

    static func kitchen(id: UInt32 = randomID(), name: String = "Kitchen") -> Room {
        var r = Room(id: id, name: name, width: 7, depth: 6, wallColor: RGB(hex: 0xDDE8E0), floorColor: RGB(hex: 0xCFC7B8), items: [])
        func add(_ k: FurnitureKind, _ x: Float, _ z: Float, _ rot: Int = 0, _ c: UInt32? = nil) {
            r.items.append(RoomItem(id: randomID(), kind: k, x: x, z: z, rot: rot, color: c.map(RGB.init(hex:)) ?? k.spec.defaultColor))
        }
        add(.kitchenCounter, -1.6, -2.65)
        add(.kitchenCounter, 0.3, -2.65)
        add(.fridge, 2.2, -2.6)
        add(.stove, -3.0, -2.65)
        add(.diningTable, 0, 0.6)
        add(.chair, -0.5, -0.1, 0, 0x8B6A4A)
        add(.chair, 0.5, -0.1, 0, 0x8B6A4A)
        add(.chair, -0.5, 1.3, 2, 0x8B6A4A)
        add(.chair, 0.5, 1.3, 2, 0x8B6A4A)
        add(.plant, 3.0, 2.5)
        return r
    }

    /// Kitchens saved before cooking existed have a fridge and counters but nowhere to cook.
    /// Called when a host loads the house: finds a free spot next to a counter for a stove.
    func addingMissingStove() -> Room {
        guard !isChallenge, !items.contains(where: { $0.kind == .stove }), items.count < kMaxItemsPerRoom,
              items.contains(where: { $0.kind == .fridge }), let counter = items.first(where: { $0.kind == .kitchenCounter }) else { return self }
        var r = self
        let along: SIMD2<Float> = counter.rot & 1 == 0 ? [1, 0] : [0, 1]
        let h = SIMD2<Float>(counter.rot & 1 == 0 ? 0.45 : 0.32, counter.rot & 1 == 0 ? 0.32 : 0.45)
        let solids = items.filter { $0.kind.spec.solid }
        var spots: [SIMD2<Float>] = []
        for k in 0..<40 {
            let d = 1.4 + Float(k / 2) * 0.25
            spots.append(SIMD2(counter.x, counter.z) + along * (k % 2 == 0 ? d : -d))
        }
        for k in 0..<30 { spots.append(SIMD2(-width * 0.4 + Float(k % 6) * width * 0.16, -depth * 0.4 + Float(k / 6) * depth * 0.2)) }
        for p in spots where abs(p.x) + h.x < width / 2 && abs(p.y) + h.y < depth / 2 {
            let clear = !solids.contains { abs($0.x - p.x) < $0.halfExtents.x + h.x && abs($0.z - p.y) < $0.halfExtents.y + h.y }
            if clear {
                r.items.append(RoomItem(id: randomID(), kind: .stove, x: p.x, z: p.y, rot: counter.rot, color: FurnitureKind.stove.spec.defaultColor))
                return r
            }
        }
        return self
    }

    static func defaultHouse() -> [Room] {
        [livingRoom(), gamingDen(), kitchen()]
    }
}

extension RoomItem {
    func contains(_ p: SIMD2<Float>, margin: Float) -> Bool {
        let h = halfExtents + margin
        return abs(p.x - x) < h.x && abs(p.y - z) < h.y
    }

    /// World-space bounding box for picking.
    var aabb: (lo: SIMD3<Float>, hi: SIMD3<Float>) {
        let h = halfExtents
        return (SIMD3(x - h.x, 0, z - h.y), SIMD3(x + h.x, kind.spec.height, z + h.y))
    }

    /// Seat positions (world x/z), seat height and facing yaw.
    var seats: [(pos: SIMD2<Float>, height: Float, yaw: Float)] {
        let s = kind.spec
        let c = cos(angle), sn = sin(angle)
        return s.seats.map { local in
            // rotationY: x' = x*c + z*s, z' = -x*s + z*c
            let wx = local.x * c + local.y * sn
            let wz = -local.x * sn + local.y * c
            return (SIMD2(x + wx, z + wz), s.seatHeight, angle)
        }
    }
}
