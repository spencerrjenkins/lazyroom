import Foundation
import simd

let kLaserMaxPlayers = 20
let kLaserMatchSeconds: Double = 300
let kLaserLobbySeconds: Double = 20
let kLaserResultsSeconds: Double = 25
let kLaserPlayerDown: Double = 5
let kLaserBaseDown: Double = 30
let kLaserBasePoints = 50
let kLaserBaseHitsToWin = 3
let kLaserCooldown: Double = 0.35
let kLaserGunHeight: Float = 1.2
let kFirstBotID: UInt32 = 0x8000_0000

/// What makes a room a generated laser tag map.
struct LaserInfo: Codable, Equatable {
    var seed: UInt32
    var size: Int       // meters, 24 or 30
    var teams: Int      // how many home bases it has: 0, 2, 3 or 4

    func sanitized() -> LaserInfo {
        LaserInfo(seed: seed, size: size <= 24 ? 24 : 30, teams: [0, 2, 3, 4].contains(teams) ? teams : 0)
    }
}

/// What the person starting a match picks.
struct LaserConfig: Codable, Equatable {
    var teams = 2           // 0 = everyone for themselves
    var perTeam = 4
    var solo = 8            // players when there are no teams
    var fill = true         // CPU players take the empty places
    var skill = 1           // 0...2

    static func maxPerTeam(_ teams: Int) -> Int { kLaserMaxPlayers / max(teams, 1) }
    var capacity: Int { teams == 0 ? solo : teams * perTeam }

    func sanitized() -> LaserConfig {
        var c = self
        if ![0, 2, 3, 4].contains(c.teams) { c.teams = 2 }
        c.perTeam = min(max(perTeam, 1), Self.maxPerTeam(c.teams))
        c.solo = min(max(solo, 2), kLaserMaxPlayers)
        c.skill = min(max(skill, 0), 2)
        return c
    }
}

struct LaserPlayer: Codable, Equatable, Identifiable {
    var id: UInt32
    var name: String
    var team: Int           // -1 when there are no teams
    var cpu = false
    var score = 0
    var tags = 0            // players hit
    var tagged = 0          // times hit
    var downFor: Double = 0 // seconds until this blaster works again
}

struct LaserBaseState: Codable, Equatable {
    var team: Int
    var item: UInt32
    var downFor: Double = 0
    var hitsBy: [Int]       // per attacking team
}

struct LaserMatch: Codable, Equatable {
    typealias Phase = MazeRace.Phase
    var phase: Phase
    var organizer: UInt32
    var organizerName: String
    var config: LaserConfig
    var players: [LaserPlayer] = []
    var bases: [LaserBaseState] = []
    var teamScores: [Int]
    var remaining: Double
    var winners: [Int] = []         // team numbers, or indexes into `players`; several = a tie
    var verdict = ""

    func player(_ id: UInt32) -> LaserPlayer? { players.first { $0.id == id } }

    func sanitized() -> LaserMatch {
        var m = self
        m.config = config.sanitized()
        m.organizerName = organizerName.limited(20)
        var seen = Set<UInt32>()
        m.players = Array(players.filter { seen.insert($0.id).inserted }.prefix(kLaserMaxPlayers))
        for i in m.players.indices {
            m.players[i].name = m.players[i].name.limited(20)
            m.players[i].team = m.config.teams == 0 ? -1 : min(max(m.players[i].team, 0), m.config.teams - 1)
            m.players[i].downFor = m.players[i].downFor.clamped(0, 60)
            m.players[i].score = min(max(m.players[i].score, 0), 1_000_000)
        }
        m.teamScores = (0..<m.config.teams).map { teamScores.indices.contains($0) ? min(max(teamScores[$0], 0), 1_000_000) : 0 }
        m.bases = Array(bases.filter { $0.team >= 0 && $0.team < m.config.teams }.prefix(4))
        for i in m.bases.indices {
            m.bases[i].downFor = m.bases[i].downFor.clamped(0, 60)
            m.bases[i].hitsBy = (0..<m.config.teams).map { b in m.bases[i].hitsBy.indices.contains(b) ? min(max(m.bases[i].hitsBy[b], 0), 99) : 0 }
        }
        m.remaining = remaining.clamped(0, 3600)
        let limit = m.config.teams == 0 ? m.players.count : m.config.teams
        m.winners = winners.filter { $0 >= 0 && $0 < limit }
        m.verdict = verdict.limited(120)
        return m
    }
}

enum LaserTeam {
    static let names = ["Red", "Blue", "Green", "Yellow"]
    static let colors: [RGB] = [RGB(hex: 0xFF4B4B), RGB(hex: 0x4B8DFF), RGB(hex: 0x3DDC6B), RGB(hex: 0xFFD23F)]
}

enum LaserPart: Int, Codable {
    case torso = 0, limb, head
    var points: Int { self == .head ? 20 : self == .torso ? 10 : 5 }
    var label: String { self == .head ? "Headshot" : self == .torso ? "Body" : "Arm or leg" }
}

/// What a beam ended on, as broadcast to the room.
struct LaserShot: Codable, Equatable {
    var shooter: UInt32
    var from: SIMD3<Float>
    var to: SIMD3<Float>
    var player: UInt32 = 0      // who it hit, if anyone
    var part: LaserPart = .torso
    var base: Int = -1          // which team's base it hit, if any
    var points: Int = 0         // 0: a miss, or the target was already down
}

// MARK: - Map

/// Like a chase arena (cover to run around, low walls, crawl gaps, tables), with dense, maze-like
/// blocks in between. Symmetric, so no side gets the better half.
enum LaserMapGenerator {
    static func size(for c: LaserConfig) -> Int { c.capacity <= 8 ? 24 : 30 }

    static func baseSpots(teams: Int, size: Int) -> [SIMD2<Float>] {
        let r = Float(size) / 2 - 2
        switch teams {
        case 2: return [[-r, -r], [r, r]]
        case 3: return [[0, -r], [r * 0.866, r / 2], [-r * 0.866, r / 2]]   // the same distance from each other
        case 4: return [[-r, -r], [r, r], [-r, r], [r, -r]]
        default: return []
        }
    }

    static func makeRoom(id: UInt32 = randomID(), name: String, info raw: LaserInfo) -> Room {
        let info = raw.sanitized()
        for attempt in 0..<40 {
            let room = build(id: id, name: name, info: info, attempt: UInt64(attempt))
            if playable(room) { return room }
        }
        return build(id: id, name: name, info: info, attempt: 0, sparse: true)
    }

    /// Everything walkable is connected, for people and CPU players alike (who never jump or crawl).
    static func playable(_ room: Room) -> Bool {
        let grid = NavGrid(room: room, clearance: 0.3, cell: 0.3)
        let starts = room.laserBases.isEmpty ? [SIMD2<Float>(0, 0)] : room.laserBases.map { SIMD2($0.x, $0.z) }
        guard let first = grid.nearestFree(starts[0]) else { return false }
        let seen = grid.reachable(from: first)
        for s in starts { guard let c = grid.nearestFree(s), seen[c] else { return false } }
        let free = grid.blocked.reduce(0) { $0 + ($1 ? 0 : 1) }, got = seen.reduce(0) { $0 + ($1 ? 1 : 0) }
        return Float(got) > Float(free) * 0.97
    }

    private static func build(id: UInt32, name: String, info: LaserInfo, attempt: UInt64, sparse: Bool = false) -> Room {
        var rng = SplitMix64(seed: UInt64(info.seed) &* 0x2545_F491_4F6C_DD1D ^ (attempt &* 0x9E37_79B9_7F4A_7C15) ^ 0x1A5E_12)
        let W = Float(info.size), H = W / 2
        var items: [RoomItem] = []
        let mirror = info.teams == 3
        let bases = baseSpots(teams: info.teams, size: info.size)
        // Kept clear whichever corners are in use, so the map is equally fair to everyone.
        let keepClear = bases.isEmpty || mirror ? bases : baseSpots(teams: 4, size: info.size)

        // One piece, and its copies on the other sides.
        func add(_ k: FurnitureKind, _ p: SIMD2<Float>, rot: Int = 0, color: RGB? = nil) {
            let c = color ?? k.spec.defaultColor
            if mirror {
                items.append(RoomItem(id: randomID(), kind: k, x: p.x, z: p.y, rot: rot, color: c))
                items.append(RoomItem(id: randomID(), kind: k, x: -p.x, z: p.y, rot: rot, color: c))
            } else {
                var q = p
                for turn in 0..<4 {
                    items.append(RoomItem(id: randomID(), kind: k, x: q.x, z: q.y, rot: (rot + turn) & 3, color: c))
                    q = SIMD2(q.y, -q.x)
                }
            }
        }
        let neon = RGB(hex: 0x1E1B2E)

        // ---- Maze blocks (1.5 m corridors). Walls: solid, some low, some with a crawl gap.
        var blocks: [(lo: SIMD2<Float>, n: Int)] = []
        let big = info.size > 24
        if !sparse {
            if mirror {
                blocks = big ? [([2.5, -10.5], 6), ([1.5, 5], 4)] : [([2, -8], 4), ([1, 3.5], 3)]
            } else {
                // One in three maps is mostly maze; the others leave room for a ring of cover around it.
                let dense = Int.random(in: 0..<3, using: &rng) == 0
                let n = (big ? 5 : 3) + (dense ? 1 : 0)
                let a: Float = Bool.random(using: &rng) ? 1.5 : 3
                blocks = [([a, 4.5 - a], n)]
            }
        }
        let themes: [FurnitureKind] = [.arcadeWall, .crateWall, .hedge]
        let cs = kMazeCell
        for b in blocks {
            let n = b.n
            var east = [Bool](repeating: false, count: n * n), south = east     // open?
            var visited = east
            var active = [Int.random(in: 0..<(n * n), using: &rng)]
            visited[active[0]] = true
            while !active.isEmpty {
                let k = Bool.random(using: &rng) ? active.count - 1 : Int.random(in: 0..<active.count, using: &rng)
                let c = active[k], i = c % n, j = c / n
                var opts: [(Int, () -> Void)] = []
                if i + 1 < n, !visited[c + 1] { opts.append((c + 1, { east[c] = true })) }
                if i > 0, !visited[c - 1] { opts.append((c - 1, { east[c - 1] = true })) }
                if j + 1 < n, !visited[c + n] { opts.append((c + n, { south[c] = true })) }
                if j > 0, !visited[c - n] { opts.append((c - n, { south[c - n] = true })) }
                guard let o = opts.randomElement(using: &rng) else { active.remove(at: k); continue }
                o.1(); visited[o.0] = true; active.append(o.0)
            }
            // Plenty of loops: dead ends are no fun with someone behind you.
            for c in 0..<(n * n) {
                if !east[c], Int.random(in: 0..<100, using: &rng) < 34 { east[c] = true }
                if !south[c], Int.random(in: 0..<100, using: &rng) < 34 { south[c] = true }
            }
            let theme = themes.randomElement(using: &rng)!
            func wall(_ p: SIMD2<Float>, rot: Int) {
                let r = Int.random(in: 0..<100, using: &rng)
                if r < 16 { add(.lowWall, p, rot: rot) }
                else if r < 26 { add(.crawlWall, p, rot: rot, color: neon) }
                else { add(theme, p, rot: rot) }
            }
            var posts = Set<Int>()
            func post(_ i: Int, _ j: Int) { posts.insert(j * (n + 1) + i) }
            for j in 0..<n { for i in 0..<n {
                let c = j * n + i
                if i + 1 < n, !east[c] { wall(b.lo + SIMD2(Float(i + 1), Float(j) + 0.5) * cs, rot: 1); post(i + 1, j); post(i + 1, j + 1) }
                if j + 1 < n, !south[c] { wall(b.lo + SIMD2(Float(i) + 0.5, Float(j + 1)) * cs, rot: 0); post(i, j + 1); post(i + 1, j + 1) }
            } }
            // The outside, with several ways in on each side.
            for k in 0..<n {
                let edges: [(SIMD2<Float>, Int, (Int, Int), (Int, Int))] = [
                    ([Float(k) + 0.5, 0], 0, (k, 0), (k + 1, 0)), ([Float(k) + 0.5, Float(n)], 0, (k, n), (k + 1, n)),
                    ([0, Float(k) + 0.5], 1, (0, k), (0, k + 1)), ([Float(n), Float(k) + 0.5], 1, (n, k), (n, k + 1)),
                ]
                for e in edges where Int.random(in: 0..<100, using: &rng) < 58 {
                    wall(b.lo + e.0 * cs, rot: e.1); post(e.2.0, e.2.1); post(e.3.0, e.3.1)
                }
            }
            for p in posts.sorted() { add(.mazePillar, b.lo + SIMD2(Float(p % (n + 1)), Float(p / (n + 1))) * cs, color: RGB(hex: 0x3A2F5C)) }
        }

        // ---- A screen in the middle of each side: no shooting from one corner base to the next.
        if !mirror { for k in 0..<3 { add(.arcadeWall, [0, H - 0.65 - Float(k) * 1.25], rot: 1, color: neon) } }

        // ---- Arena cover everywhere else, one obstacle per 3 m cell.
        let cell: Float = 3
        let nx = Int(H / cell), nz = mirror ? Int(W / cell) : nx
        var bare = 0
        for j in 0..<nz { for i in 0..<nx {
            let c = SIMD2((Float(i) + 0.5) * cell, (mirror ? -H : 0) + (Float(j) + 0.5) * cell)
            if simd_length(c) < 2.4 { continue }
            if !mirror, min(c.x, c.y) < 3, max(c.x, c.y) > H - 4 { continue }
            if keepClear.contains(where: { simd_distance($0, c) < 3.2 }) { continue }
            if blocks.contains(where: { b in
                let hi = b.lo + Float(b.n) * cs
                return c.x > b.lo.x - 1.45 && c.x < hi.x + 1.45 && c.y > b.lo.y - 1.45 && c.y < hi.y + 1.45
            }) { continue }
            let horizontal = Bool.random(using: &rng)
            let rot = horizontal ? 0 : 1
            let along: SIMD2<Float> = horizontal ? [1, 0] : [0, 1], across: SIMD2<Float> = horizontal ? [0, 1] : [1, 0]
            var roll = Int.random(in: 0..<100, using: &rng)
            if roll >= 90 { bare += 1; if bare > 1 { roll = Int.random(in: 0..<90, using: &rng) } }     // not too many empty spots
            switch roll {
            case 0..<14: for dx: Float in [-0.7, 0.7] { add(.mazePillar, c + along * dx, color: RGB(hex: 0x3A2F5C)) }
            case 14..<38:
                add(.arcadeWall, c - along * 0.62, rot: rot, color: neon)
                add(.arcadeWall, c + along * 0.62, rot: rot, color: neon)
                if Bool.random(using: &rng) { add(.arcadeWall, c + along * 1.0 + across * 0.74, rot: 1 - rot, color: neon) }
            case 38..<60:
                add(.lowWall, c - along * 0.63, rot: rot)
                add(.lowWall, c + along * 0.63, rot: rot)
            case 60..<70:
                add(.arcadeWall, c - along * 0.63, rot: rot, color: neon)
                add(.crawlWall, c + along * 0.63, rot: rot, color: neon)
            case 70..<80: add(.crateWall, c, rot: rot)
            case 80..<87: add(.diningTable, c, rot: rot, color: RGB(hex: 0x4A4E5A))
            case 87..<90: add(.lamp, c, color: RGB(hex: 0xB48CFF))
            default: break
            }
        } }

        for (t, p) in bases.enumerated() {
            items.append(RoomItem(id: randomID(), kind: .laserBase, x: p.x, z: p.y, rot: 0, color: LaserTeam.colors[t]))
        }
        var room = Room(id: id, name: name, width: W, depth: W, wallColor: RGB(hex: 0x1F2440), floorColor: RGB(hex: 0x262A3A), items: Array(items.prefix(kMaxItemsPerRoom)))
        room.laser = info
        return room
    }

    /// Where everyone starts: each team around its base, or as far apart as possible without teams.
    static func spawns(_ room: Room, config c: LaserConfig, grid: NavGrid) -> [[Pose]] {
        func pose(_ p: SIMD2<Float>, toward t: SIMD2<Float>) -> Pose { Pose(x: p.x, y: 0, z: p.y, yaw: atan2(t.x - p.x, t.y - p.y), flags: 0) }
        guard c.teams > 0 else {
            guard let first = grid.nearestFree([0, 0]) else { return [[Pose()]] }
            let seen = grid.reachable(from: first)
            let cells = seen.indices.filter { seen[$0] && $0 % 5 == 0 }.map(grid.center)
            var picked: [SIMD2<Float>] = []
            var dist = [Float](repeating: .infinity, count: cells.count)
            var next = cells.indices.max { simd_length(cells[$0]) < simd_length(cells[$1]) } ?? 0
            for _ in 0..<kLaserMaxPlayers where !cells.isEmpty {
                picked.append(cells[next])
                for i in cells.indices { dist[i] = min(dist[i], simd_distance_squared(cells[i], cells[next])) }
                next = dist.indices.max { dist[$0] < dist[$1] } ?? 0
            }
            // (Only in a walled-in map somebody made by hand: no cell was picked. Never an empty list.)
            if picked.isEmpty { picked = [grid.center(first)] }
            return [picked.map { pose($0, toward: .zero) }]
        }
        return baseSpots(teams: c.teams, size: room.laser?.size ?? 30).map { b in
            let inward = atan2(-b.x, -b.y)
            var out: [SIMD2<Float>] = []
            for ring: Float in [1.3, 2.0, 2.7] {
                for k in 0..<9 {
                    let a = inward + (Float(k) - 4) * 0.42
                    let p = b + SIMD2(sin(a), cos(a)) * ring
                    if !grid.isBlocked(p), !out.contains(where: { simd_distance($0, p) < 0.55 }) { out.append(p) }
                }
            }
            if out.isEmpty { out = [grid.nearestFree(b).map(grid.center) ?? b] }
            return (0..<10).map { pose(out[$0 % out.count], toward: .zero) }
        }
    }
}

extension Room {
    var laserBases: [RoomItem] { laser == nil ? [] : items.filter { $0.kind == .laserBase } }
}

extension NavGrid {
    /// Every free cell you can walk to from `start` (no cutting corners).
    func reachable(from start: Int) -> [Bool] {
        var seen = [Bool](repeating: false, count: nx * nz)
        guard !blocked[start] else { return seen }
        seen[start] = true
        var stack = [start]
        while let c = stack.popLast() {
            let i = c % nx, j = c / nx
            if i > 0, !blocked[c - 1], !seen[c - 1] { seen[c - 1] = true; stack.append(c - 1) }
            if i + 1 < nx, !blocked[c + 1], !seen[c + 1] { seen[c + 1] = true; stack.append(c + 1) }
            if j > 0, !blocked[c - nx], !seen[c - nx] { seen[c - nx] = true; stack.append(c - nx) }
            if j + 1 < nz, !blocked[c + nx], !seen[c + nx] { seen[c + nx] = true; stack.append(c + nx) }
        }
        return seen
    }
}

// MARK: - Beams

struct LaserTarget {
    var id: UInt32
    var team: Int
    var pos: SIMD3<Float>
    var yaw: Float
    var crouching = false
    var down = false
}

struct LaserBaseTarget { var team: Int; var lo: SIMD3<Float>; var hi: SIMD3<Float>; var down: Bool }

enum LaserMath {
    /// What stops a beam. Crawl gaps and tables let one through underneath, like they look.
    static func boxes(_ room: Room) -> [(lo: SIMD3<Float>, hi: SIMD3<Float>)] {
        room.items.filter { $0.kind.spec.solid && $0.kind != .laserBase }.map { it in
            var bb = it.aabb
            if it.kind == .crawlWall { bb.lo.y = 0.74 }
            if it.kind == .diningTable { bb.lo.y = 0.7 }
            if it.kind == .lamp { bb.lo.x = it.x - 0.05; bb.hi.x = it.x + 0.05; bb.lo.z = it.z - 0.05; bb.hi.z = it.z + 0.05 }
            return bb
        }
    }

    static func rayCapsule(_ o: SIMD3<Float>, _ d: SIMD3<Float>, _ a: SIMD3<Float>, _ b: SIMD3<Float>, _ r: Float) -> Float? {
        let ba = b - a, oa = o - a
        let baba = simd_dot(ba, ba), bard = simd_dot(ba, d), baoa = simd_dot(ba, oa), rdoa = simd_dot(d, oa), oaoa = simd_dot(oa, oa), dd = simd_dot(d, d)
        let A = baba * dd - bard * bard
        let B = baba * rdoa - baoa * bard
        let C = baba * oaoa - baoa * baoa - r * r * baba
        var best: Float?
        if A > 1e-7 {
            let h = B * B - A * C
            if h < 0 { return nil }
            let t = (-B - h.squareRoot()) / A
            let y = baoa + t * bard
            if y > 0, y < baba, t > 0 { best = t }
        }
        for c in [a, b] where best == nil || A <= 1e-7 {
            let oc = o - c
            let b2 = simd_dot(d, oc), c2 = simd_dot(oc, oc) - r * r
            let h = b2 * b2 - dd * c2
            guard h >= 0 else { continue }
            let t = (-b2 - h.squareRoot()) / dd
            if t > 0, best == nil || t < best! { best = t }
        }
        return best
    }

    /// The nearest part of a player a ray meets. Same proportions as the avatar on screen.
    static func hit(_ t: LaserTarget, _ o: SIMD3<Float>, _ d: SIMD3<Float>) -> (Float, LaserPart)? {
        // Quick reject: nowhere near.
        let mid = t.pos + SIMD3(0, 0.8, 0)
        let along = simd_dot(mid - o, d)
        if along < -1.2 || simd_distance_squared(o + d * along, mid) > 1.3 { return nil }
        let c = cos(-t.yaw), s = sin(-t.yaw)
        func local(_ v: SIMD3<Float>) -> SIMD3<Float> { SIMD3(v.x * c + v.z * s, v.y, -v.x * s + v.z * c) }
        var lo = local(o - t.pos), ld = local(d)
        if t.crouching { lo.y /= 0.62; ld.y /= 0.62 }     // drawn 38% shorter
        var best: (Float, LaserPart)?
        func test(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ r: Float, _ part: LaserPart) {
            if let h = rayCapsule(lo, ld, a, b, r), best == nil || h < best!.0 { best = (h, part) }
        }
        test([0, 1.3, 0], [0, 1.301, 0], 0.29, .head)
        test([0, 0.66, 0], [0, 0.8, 0], 0.27, .torso)
        for x: Float in [-1, 1] {
            test([0.34 * x, 0.84, 0], [0.42 * x, 0.52, 0.02], 0.1, .limb)
            test([0.13 * x, 0.06, 0], [0.13 * x, 0.42, 0], 0.13, .limb)
        }
        return best
    }

    struct Result { var t: Float; var player: UInt32 = 0; var part = LaserPart.torso; var base = -1 }

    /// Where a beam ends. Teammates don't stop it.
    static func cast(_ o: SIMD3<Float>, _ d: SIMD3<Float>, shooter: UInt32, team: Int, half: SIMD2<Float>,
                     boxes: [(lo: SIMD3<Float>, hi: SIMD3<Float>)], players: [LaserTarget], bases: [LaserBaseTarget]) -> Result {
        // Walls, floor and ceiling.
        var end: Float = 80
        if d.x > 1e-6 { end = min(end, (half.x - o.x) / d.x) } else if d.x < -1e-6 { end = min(end, (-half.x - o.x) / d.x) }
        if d.z > 1e-6 { end = min(end, (half.y - o.z) / d.z) } else if d.z < -1e-6 { end = min(end, (-half.y - o.z) / d.z) }
        if d.y > 1e-6 { end = min(end, (kWallHeight - o.y) / d.y) } else if d.y < -1e-6 { end = min(end, -o.y / d.y) }
        var r = Result(t: max(end, 0))
        for b in boxes { if let t = rayAABB(origin: o, dir: d, lo: b.lo, hi: b.hi), t < r.t { r.t = t } }
        for b in bases { if let t = rayAABB(origin: o, dir: d, lo: b.lo, hi: b.hi), t < r.t { r = Result(t: t, base: b.team) } }
        for p in players where p.id != shooter && (team < 0 || p.team != team) {
            if let (t, part) = hit(p, o, d), t < r.t { r = Result(t: t, player: p.id, part: part) }
        }
        return r
    }

    static func clear(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ boxes: [(lo: SIMD3<Float>, hi: SIMD3<Float>)]) -> Bool {
        let d = b - a
        let len = simd_length(d)
        guard len > 1e-4 else { return true }
        let n = d / len
        return !boxes.contains { bb in rayAABB(origin: a, dir: n, lo: bb.lo, hi: bb.hi).map { $0 < len } ?? false }
    }
}

// MARK: - CPU players

struct LaserBot {
    enum Role: Int { case roam, attack, defend }
    var id: UInt32
    var team: Int
    var skill: Int
    var role: Role
    var pos: SIMD2<Float>
    var yaw: Float
    var walking = false
    var sprinting = false
    var path: [SIMD2<Float>] = []
    var goal: SIMD2<Float>?
    var repathAt: Double = 0
    var thinkAt: Double = 0
    var target: UInt32 = 0          // a player id
    var targetBase = -1
    var seenSince: Double = 0
    var nextShot: Double = 0
    var strafe: Float = 1
    var strafeUntil: Double = 0
    var rng: SplitMix64

    var pose: Pose { Pose(x: pos.x, y: 0, z: pos.y, yaw: wrapAngle(yaw), flags: Pose.flags(walking: walking, emote: .none, sprinting: sprinting)) }
}

/// Everything CPU players may look at during one tick. Nothing in here changes while they think,
/// so they all think at the same time, on different cores.
struct LaserWorld {
    var grid: NavGrid
    var boxes: [(lo: SIMD3<Float>, hi: SIMD3<Float>)]
    var half: SIMD2<Float>
    var players: [LaserTarget]
    var bases: [LaserBaseTarget]
    var now: Double
    var dt: Float
}

enum LaserBrain {
    /// One tick for one CPU player. Returns where it fires, if it does.
    static func step(_ b: inout LaserBot, _ w: LaserWorld) -> (origin: SIMD3<Float>, dir: SIMD3<Float>)? {
        func rnd(_ a: Float, _ z: Float) -> Float { Float.random(in: a...z, using: &b.rng) }
        let down = w.players.first { $0.id == b.id }?.down ?? false
        let gun = SIMD3(b.pos.x, kLaserGunHeight, b.pos.y)

        // Look around a few times a second, not every tick (people don't either).
        if w.now >= b.thinkAt {
            b.thinkAt = w.now + Double(rnd(0.12, 0.22))
            var best: (id: UInt32, score: Float)?
            for p in w.players where p.id != b.id && !p.down && (b.team < 0 || p.team != b.team) {
                let d = SIMD2(p.pos.x, p.pos.z) - b.pos
                let dist = simd_length(d)
                guard dist < 22 else { continue }
                // In front of it, or close enough to hear.
                let ahead = simd_dot(d / max(dist, 1e-3), SIMD2(sin(b.yaw), cos(b.yaw)))
                guard ahead > 0.2 || dist < (p.crouching ? 1.5 : 4) else { continue }
                let score = dist - (p.id == b.target ? 3 : 0)
                if let s = best, s.score <= score { continue }
                guard LaserMath.clear(gun, p.pos + SIMD3(0, p.crouching ? 0.6 : 1.0, 0), w.boxes) else { continue }
                best = (p.id, score)
            }
            let chosen = best?.id ?? 0
            if chosen != b.target { b.target = chosen; b.seenSince = w.now; b.nextShot = max(b.nextShot, w.now + reaction(&b)) }
            b.targetBase = -1
            if chosen == 0 {
                for base in w.bases where base.team != b.team && !base.down {
                    let c = (base.lo + base.hi) / 2
                    if simd_distance(SIMD2(c.x, c.z), b.pos) < 14, LaserMath.clear(gun, c, w.boxes) { b.targetBase = base.team; break }
                }
            }
        }

        // Aim and fire.
        var aim: SIMD3<Float>?
        if let p = w.players.first(where: { $0.id == b.target }), b.target != 0, !p.down { aim = p.pos + SIMD3(0, p.crouching ? 0.6 : 0.95, 0) }
        else if b.targetBase >= 0, let base = w.bases.first(where: { $0.team == b.targetBase && !$0.down }) { aim = (base.lo + base.hi) / 2 }
        var shot: (SIMD3<Float>, SIMD3<Float>)?
        if let a = aim, !down {
            let want = atan2(a.x - b.pos.x, a.z - b.pos.y)
            b.yaw = lerpAngle(b.yaw, want, 1 - exp(-w.dt * (5 + Float(b.skill) * 4)))
            if w.now >= b.nextShot, angleDiff(b.yaw, want) < 0.25 {
                let spread: Float = [0.085, 0.05, 0.026][b.skill]
                let dist = simd_distance(a, gun)
                var d = simd_normalize(a - gun)
                // Two dice, so most shots are near the middle.
                let e1 = (rnd(-1, 1) + rnd(-1, 1)) * spread, e2 = (rnd(-1, 1) + rnd(-1, 1)) * spread
                let side = simd_normalize(simd_cross(d, SIMD3(0, 1, 0)))
                d = simd_normalize(d + side * e1 + SIMD3(0, 1, 0) * e2)
                shot = (gun, d)
                b.nextShot = w.now + Double([1.5, 1.0, 0.65][b.skill]) * Double(rnd(0.8, 1.4)) + Double(dist) * 0.01
            }
        }

        // Feet.
        let before = b.pos
        if aim != nil, !down, b.target != 0 {
            // Fighting: keep moving sideways.
            if w.now > b.strafeUntil { b.strafe = rnd(0, 1) < 0.5 ? -1 : 1; b.strafeUntil = w.now + Double(rnd(0.5, 1.4)) }
            let side = SIMD2(cos(b.yaw), -sin(b.yaw)) * b.strafe
            let p = b.pos + side * 2.2 * w.dt
            if w.grid.lineFree(b.pos, b.pos + side * 0.35) { b.pos = p } else { b.strafe = -b.strafe }
            b.sprinting = false
            b.repathAt = 0
            b.path = []
        } else {
            if b.goal == nil || simd_distance(b.goal!, b.pos) < 1.2 || (b.path.isEmpty && w.now >= b.repathAt) { b.goal = pickGoal(&b, w, down: down); b.repathAt = 0 }
            if w.now >= b.repathAt, let g = b.goal {
                b.repathAt = w.now + 4 + Double(rnd(0, 1))
                b.path = w.grid.findPath(from: b.pos, to: g, maxExpansions: 12_000)?.points ?? []
                if b.path.isEmpty { b.goal = nil; b.repathAt = w.now + 0.3 }
            }
            b.sprinting = down
            var left = (down ? 4.4 : 3.0) * w.dt
            while left > 0, let t = b.path.first {
                let d = t - b.pos
                let len = simd_length(d)
                if len > 1e-3, aim == nil || down { b.yaw = lerpAngle(b.yaw, atan2(d.x, d.y), 1 - exp(-w.dt * 9)) }
                if len <= left { b.pos = t; left -= len; b.path.removeFirst() } else { b.pos += d / len * left; left = 0 }
            }
        }
        b.walking = simd_distance(before, b.pos) > 0.004
        return shot.map { (origin: $0.0, dir: $0.1) }
    }

    private static func reaction(_ b: inout LaserBot) -> Double {
        Double([0.75, 0.45, 0.25][b.skill]) * Double.random(in: 0.8...1.5, using: &b.rng)
    }

    private static func pickGoal(_ b: inout LaserBot, _ w: LaserWorld, down: Bool) -> SIMD2<Float> {
        func near(_ c: SIMD2<Float>, _ r: Float) -> SIMD2<Float> {
            let a = Float.random(in: 0..<(2 * .pi), using: &b.rng), d = Float.random(in: 1.2...r, using: &b.rng)
            return c + SIMD2(cos(a), sin(a)) * d
        }
        func center(_ t: LaserBaseTarget) -> SIMD2<Float> { SIMD2(t.lo.x + t.hi.x, t.lo.z + t.hi.z) / 2 }
        var g: SIMD2<Float>
        let mine = w.bases.first { $0.team == b.team }
        if let home = mine, down || b.role == .defend {
            g = near(center(home), down ? 3 : 6)
        } else if b.role == .attack, let enemy = w.bases.filter({ $0.team != b.team && !$0.down }).randomElement(using: &b.rng) {
            g = near(center(enemy), 5)
        } else {
            g = SIMD2(Float.random(in: -1...1, using: &b.rng), Float.random(in: -1...1, using: &b.rng)) * (w.half - 1.5)
        }
        g = simd_clamp(g, -(w.half - 0.6), w.half - 0.6)
        return w.grid.nearestFree(g).map(w.grid.center) ?? g
    }

    static let names = ["Beep", "Pixel", "Widget", "Gizmo", "Sprocket", "Bolt", "Static", "Modem", "Cache", "Kernel",
                        "Dongle", "Toaster", "Glitch", "Buffer", "Lumen", "Photon", "Diode", "Servo", "Nacho", "Waffle"]

    static func profile(_ n: Int, team: Int) -> AvatarProfile {
        let color = team >= 0 ? LaserTeam.colors[team] : RGB(hex: AvatarProfile.palette[n % AvatarProfile.palette.count])
        let hats = HatStyle.allCases
        return AvatarProfile(name: names[n % names.count], bodyColor: color, headColor: RGB(hex: 0xB9C2CC), hatColor: color.scaled(0.7),
                             hat: hats[n % hats.count], face: .visor, statusEmoji: "🤖", statusText: "")
    }
}
