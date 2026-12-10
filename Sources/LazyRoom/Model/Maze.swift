import Foundation
import simd

/// What makes a room a generated maze. Everything else (walls, pads, decorations)
/// is ordinary furniture, so mazes sync, save and edit like any other room.
struct MazeInfo: Codable, Equatable {
    var seed: UInt32
    var cols: Int
    var rows: Int
}

/// A best time on the room's leaderboard.
struct MazeRecord: Codable, Equatable, Identifiable {
    var name: String
    var seconds: Double     // in parkour rooms: meters; in laser tag rooms: points
    var race: Bool
    var id: String { "\(name)|\(seconds)" }
}

struct MazeFinisher: Codable, Equatable {
    var id: UInt32
    var name: String
    var seconds: Double
}

/// A race in one room, as the host broadcasts it. Times are relative ("seconds left",
/// "seconds elapsed") so the clocks of different Macs never need to agree.
struct MazeRace: Codable, Equatable {
    enum Phase: String, Codable { case lobby, countdown, running, done }
    var phase: Phase
    var organizer: UInt32
    var organizerName: String
    var participants: [UInt32]
    var finishers: [MazeFinisher]
    var remaining: Double       // seconds left in this phase
    var elapsed: Double         // race clock (running / done)
}

let kMazeCell: Float = 1.5
let kMaxRecords = 5
let kRaceLobbySeconds: Double = 12
let kRaceCountdownSeconds: Double = 3.5
let kRaceMaxSeconds: Double = 300
let kRaceResultsSeconds: Double = 20

enum MazeSize: Int, CaseIterable, Identifiable {
    case small = 8, medium = 12, large = 16
    var id: Int { rawValue }
    var label: String {
        switch self {
        case .small: return "Small (8×8, a warm-up)"
        case .medium: return "Medium (12×12)"
        case .large: return "Large (16×16, bring snacks)"
        }
    }
}

extension Room {
    /// Start pad and trophy (any room that has both gets timed runs and races).
    var mazeStart: RoomItem? { items.first { $0.kind == .mazeStart } }
    var mazeGoal: RoomItem? { items.first { $0.kind == .mazeGoal } }
    var hasCourse: Bool { mazeStart != nil && mazeGoal != nil }

    /// Keeps the fastest `kMaxRecords` times.
    mutating func addRecord(_ r: MazeRecord) {
        records.append(r)
        if biggestRecordWins { records.sort { $0.seconds > $1.seconds } } else { records.sort { $0.seconds < $1.seconds } }
        if records.count > kMaxRecords { records.removeLast(records.count - kMaxRecords) }
    }
}

/// Small, fast, seedable PRNG (SplitMix64): the same seed always builds the same maze.
struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Builds maze rooms out of furniture.
///
/// - Carving: a "growing tree" (75% newest cell, 25% random cell), which mixes long
///   winding corridors with lots of short side branches, so it's harder than a plain
///   depth-first maze, where the one long corridor is easy to follow.
/// - A few dead ends get knocked through (braiding), so there are loops and hugging
///   one wall doesn't always work.
/// - Four themed districts (garden hedges, library stacks, warehouse crates with fog,
///   neon arcade) give you landmarks to navigate by.
/// - Open plazas with campfires to regroup at.
/// - Dead ends hide decorations, toys and teleporter pads. Each pad links to the one
///   of the same color somewhere else: some are shortcuts, some send you way back.
/// - The trophy sits at the cell farthest (by walking) from the start.
enum MazeGenerator {
    enum Theme: Int, CaseIterable {
        case garden, library, warehouse, arcade

        var wall: FurnitureKind {
            switch self {
            case .garden: return .hedge
            case .library: return .mazeShelf
            case .warehouse: return .crateWall
            case .arcade: return .arcadeWall
            }
        }

        var pillarColor: RGB {
            switch self {
            case .garden: return RGB(hex: 0x4A8A43)
            case .library: return RGB(hex: 0x5E3F2C)
            case .warehouse: return RGB(hex: 0x77777D)
            case .arcade: return RGB(hex: 0x3A2F5C)
            }
        }

        var decor: [FurnitureKind] {
            switch self {
            case .garden: return [.plant, .plant, .bubbleMachine, .sparkFountain, .beanbag]
            case .library: return [.lamp, .armchair, .chair, .bookshelf, .plant]
            case .warehouse: return [.fogMachine, .fridge, .beanbag, .chair]
            case .arcade: return [.arcadeCabinet, .arcadeCabinet, .confettiCannon, .lamp]
            }
        }
    }

    static func makeRoom(id: UInt32 = randomID(), name: String, size: MazeSize, seed: UInt32 = UInt32.random(in: 1...UInt32.max)) -> Room {
        var rng = SplitMix64(seed: UInt64(seed) &* 0x2545_F491_4F6C_DD1D ^ 0x6A09_E667_F3BC_C908)
        let cols = size.rawValue, rows = size.rawValue
        let cs = kMazeCell
        let W = Float(cols) * cs, D = Float(rows) * cs
        let n = cols * rows
        var east = [Bool](repeating: false, count: n)    // open between (i, j) and (i+1, j)
        var south = [Bool](repeating: false, count: n)   // open between (i, j) and (i, j+1)

        // Directions: 0 east (+x), 1 west, 2 south (+z), 3 north.
        func neighbor(_ c: Int, _ d: Int) -> Int? {
            let i = c % cols, j = c / cols
            switch d {
            case 0: return i + 1 < cols ? c + 1 : nil
            case 1: return i > 0 ? c - 1 : nil
            case 2: return j + 1 < rows ? c + cols : nil
            default: return j > 0 ? c - cols : nil
            }
        }
        func isOpen(_ c: Int, _ d: Int) -> Bool {
            guard let nb = neighbor(c, d) else { return false }
            switch d {
            case 0: return east[c]
            case 1: return east[nb]
            case 2: return south[c]
            default: return south[nb]
            }
        }
        func open(_ c: Int, _ d: Int) {
            guard let nb = neighbor(c, d) else { return }
            switch d {
            case 0: east[c] = true
            case 1: east[nb] = true
            case 2: south[c] = true
            default: south[nb] = true
            }
        }
        func openCount(_ c: Int) -> Int { (0..<4).filter { isOpen(c, $0) }.count }

        // 1. Carve (growing tree).
        var visited = [Bool](repeating: false, count: n)
        let first = Int.random(in: 0..<n, using: &rng)
        visited[first] = true
        var active = [first]
        while !active.isEmpty {
            let k = Int.random(in: 0..<4, using: &rng) == 0 ? Int.random(in: 0..<active.count, using: &rng) : active.count - 1
            let c = active[k]
            let opts = (0..<4).compactMap { d -> (Int, Int)? in
                guard let nb = neighbor(c, d), !visited[nb] else { return nil }
                return (nb, d)
            }
            guard let (nb, d) = opts.randomElement(using: &rng) else { active.remove(at: k); continue }
            open(c, d)
            visited[nb] = true
            active.append(nb)
        }

        // 2. Plazas: 2×2 open squares with a campfire in the middle.
        var plazaCell = [Bool](repeating: false, count: n)
        var plazaCenters: [SIMD2<Float>] = []
        let plazaCount = size == .small ? 1 : size == .medium ? 2 : 3
        var tries = 0
        while plazaCenters.count < plazaCount && tries < 200 {
            tries += 1
            let i = Int.random(in: 1..<(cols - 2), using: &rng), j = Int.random(in: 1..<(rows - 2), using: &rng)
            let block = [j * cols + i, j * cols + i + 1, (j + 1) * cols + i, (j + 1) * cols + i + 1]
            // Keep plazas apart so they stay distinct landmarks.
            let near = block.contains { c in
                (-2...2).contains { dj in (-2...2).contains { di in
                    let ii = c % cols + di, jj = c / cols + dj
                    return ii >= 0 && jj >= 0 && ii < cols && jj < rows && plazaCell[jj * cols + ii]
                } }
            }
            if near { continue }
            for c in block { plazaCell[c] = true }
            open(block[0], 0); open(block[0], 2); open(block[1], 2); open(block[2], 0)
            plazaCenters.append(SIMD2(-W / 2 + Float(i + 1) * cs, -D / 2 + Float(j + 1) * cs))
        }

        // 3. Braid: knock a hole in some dead ends, which makes loops.
        for c in 0..<n where openCount(c) == 1 && !plazaCell[c] && Int.random(in: 0..<100, using: &rng) < 16 {
            let closed = (0..<4).filter { neighbor(c, $0) != nil && !isOpen(c, $0) }
            if let d = closed.randomElement(using: &rng) { open(c, d) }
        }

        // 4. Start on the outer ring; the goal is the cell farthest from it by walking.
        let border = (0..<n).filter { c in
            let i = c % cols, j = c / cols
            return (i == 0 || j == 0 || i == cols - 1 || j == rows - 1) && !plazaCell[c]
        }
        let start = border.randomElement(using: &rng) ?? 0
        var dist = [Int](repeating: -1, count: n)
        dist[start] = 0
        var queue = [start]
        var qi = 0
        while qi < queue.count {
            let c = queue[qi]; qi += 1
            for d in 0..<4 where isOpen(c, d) {
                if let nb = neighbor(c, d), dist[nb] < 0 { dist[nb] = dist[c] + 1; queue.append(nb) }
            }
        }
        let goal = (0..<n).max { dist[$0] < dist[$1] } ?? n - 1

        func theme(_ i: Int, _ j: Int) -> Theme {
            Theme(rawValue: (i >= cols / 2 ? 1 : 0) + (j >= rows / 2 ? 2 : 0))!
        }
        func cellCenter(_ c: Int) -> SIMD2<Float> {
            SIMD2(-W / 2 + (Float(c % cols) + 0.5) * cs, -D / 2 + (Float(c / cols) + 0.5) * cs)
        }

        var items: [RoomItem] = []
        func add(_ k: FurnitureKind, _ p: SIMD2<Float>, rot: Int = 0, color: RGB? = nil, on: Bool? = nil) {
            items.append(RoomItem(id: randomID(), kind: k, x: p.x, z: p.y, rot: rot, color: color ?? k.spec.defaultColor, on: on))
        }

        // 5. Walls (internal edges only; the room's own walls close the outside).
        for j in 0..<rows {
            for i in 0..<cols {
                let c = j * cols + i
                if i + 1 < cols && !east[c] {
                    let t = Bool.random(using: &rng) ? theme(i, j) : theme(i + 1, j)
                    add(t.wall, SIMD2(-W / 2 + Float(i + 1) * cs, -D / 2 + (Float(j) + 0.5) * cs), rot: 1)
                }
                if j + 1 < rows && !south[c] {
                    let t = Bool.random(using: &rng) ? theme(i, j) : theme(i, j + 1)
                    add(t.wall, SIMD2(-W / 2 + (Float(i) + 0.5) * cs, -D / 2 + Float(j + 1) * cs), rot: 0)
                }
            }
        }
        // Pillars at inner corners where any wall meets.
        for j in 1..<rows {
            for i in 1..<cols {
                let ul = (j - 1) * cols + (i - 1), ur = (j - 1) * cols + i, dl = j * cols + (i - 1)
                let anyWall = !east[ul] || !east[dl] || !south[ul] || !south[ur]
                guard anyWall else { continue }
                add(.mazePillar, SIMD2(-W / 2 + Float(i) * cs, -D / 2 + Float(j) * cs), color: theme(i - 1, j - 1).pillarColor)
            }
        }
        for p in plazaCenters { add(.campfire, p) }

        // 6. Start pad (arrow facing the open way in) and trophy.
        let startDir = (0..<4).first { isOpen(start, $0) } ?? 2
        add(.mazeStart, cellCenter(start), rot: [1, 3, 0, 2][startDir])
        add(.mazeGoal, cellCenter(goal))

        // 7. Dead ends: teleporters, toys, decorations.
        var deadEnds = (0..<n).filter { $0 != start && $0 != goal && !plazaCell[$0] && openCount($0) == 1 }
        deadEnds.shuffle(using: &rng)
        var props: [Prop] = []

        let pairColors: [UInt32] = [0x22D3EE, 0xFF4FD8, 0xA3E635]
        let pairs = min(size == .small ? 1 : size == .medium ? 2 : 3, deadEnds.count / 2)
        for p in 0..<pairs {
            // Two dead ends, well apart from each other.
            let a = deadEnds.removeFirst()
            let bi = deadEnds.firstIndex { abs(dist[$0] - dist[a]) >= cols / 2 } ?? 0
            guard bi < deadEnds.count else { break }
            let b = deadEnds.remove(at: bi)
            let col = RGB(hex: pairColors[p % pairColors.count])
            add(.teleporter, cellCenter(a), color: col)
            add(.teleporter, cellCenter(b), color: col)
        }

        var toyKinds: [PropKind] = [.beachBall, .rubberDuck, .frisbee, .sparkler, .balloon, .umbrella].shuffled(using: &rng)
        if size != .small { toyKinds.insert(.droneLauncher, at: 0) }
        let toyCount = min(size == .small ? 2 : size == .medium ? 3 : 4, deadEnds.count)
        for t in 0..<toyCount {
            let c = deadEnds.removeFirst()
            let p = cellCenter(c)
            let k = toyKinds[t % toyKinds.count]
            let y: Float = k == .balloon ? kWallHeight - 0.3 : 0.6
            props.append(Prop(id: randomID(), kind: k, color: k.defaultColor, pos: SIMD3(p.x, y, p.y)))
        }

        var fogCount = 0
        for c in deadEnds where Int.random(in: 0..<100, using: &rng) < 70 {
            let i = c % cols, j = c / cols
            let th = theme(i, j)
            guard var k = th.decor.randomElement(using: &rng) else { continue }
            if k == .fogMachine {
                fogCount += 1
                if fogCount > 3 { k = .chair }
            }
            guard let openDir = (0..<4).first(where: { isOpen(c, $0) }) else { continue }
            // Face the way in, pushed back against the dead end's far wall.
            let rot = [1, 3, 0, 2][openDir]
            let back: SIMD2<Float> = [[-1, 0], [1, 0], [0, -1], [0, 1]][openDir]
            let offset = max(0, 0.56 - k.spec.half.y)
            var color: RGB? = nil
            if k == .lamp && th == .arcade { color = RGB(hex: 0xB48CFF) }
            if k == .beanbag { color = th == .garden ? RGB(hex: 0x7FB069) : RGB(hex: 0x8C8C94) }
            add(k, cellCenter(c) + back * offset, rot: rot, color: color)
        }

        var room = Room(id: id, name: name, width: W, depth: D, wallColor: RGB(hex: 0x56607E), floorColor: RGB(hex: 0x9A917C), items: items, props: props)
        room.maze = MazeInfo(seed: seed, cols: cols, rows: rows)
        return room
    }
}
