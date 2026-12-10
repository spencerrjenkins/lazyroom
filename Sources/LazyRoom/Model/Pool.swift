import Foundation
import simd

/// Height of the felt above the floor, in the table's local space.
let kPoolFeltY: Float = 0.82

enum PoolTable {
    static let halfX: Float = 1.12
    static let halfZ: Float = 0.56
    static let ballRadius: Float = 0.05
    static let pocketRadius: Float = 0.088
    static let pockets: [SIMD2<Float>] = [[-halfX, -halfZ], [0, -halfZ - 0.01], [halfX, -halfZ], [-halfX, halfZ], [0, halfZ + 0.01], [halfX, halfZ]]
    static let cueSpot = SIMD3<Float>(-0.56, 0, 0)
    static let footSpot = SIMD3<Float>(0.56, 0, 0)
    static let maxSpeed: Float = 9
    static let maxElevation: Float = 1.1
    /// A ball above this clears the cushion (and leaves the table).
    static let clearsCushion: Float = 0.055

    static func color(_ id: Int) -> RGB {
        switch id {
        case 0: return RGB(hex: 0xF6F2E6)
        case 8: return RGB(hex: 0x141416)
        default: return RGB(hex: [0xE8B923, 0x1F4FB5, 0xCC2B2B, 0x5B2A86, 0xE8702A, 0x1E8A4A, 0x7A2230][(id - 1) % 8 % 7])
        }
    }
    static func isStripe(_ id: Int) -> Bool { id >= 9 }
    /// 1: solids, 2: stripes, 0: cue ball and the 8.
    static func group(_ id: Int) -> Int { id >= 1 && id <= 7 ? 1 : id >= 9 ? 2 : 0 }
    static func groupName(_ g: Int) -> String { g == 1 ? "solids" : g == 2 ? "stripes" : "open table" }
}

struct PoolBall: Codable, Equatable {
    var id: Int
    var pos: SIMD3<Float>        // local to the table; y is height above resting on the felt
    var onTable = true           // false: pocketed (or waiting to come back)
    var escaped = false          // loose in the room!
}

/// A game at one table, as the host sends it.
struct PoolInfo: Codable, Equatable {
    enum Phase: String, Codable { case aiming, rolling, over }
    var item: UInt32
    var players: [UInt32] = []
    var names: [String] = []
    var turn = 0
    var groups: [Int] = [0, 0]
    var phase = Phase.aiming
    var winner: UInt32 = 0
    var balls: [PoolBall] = []
    var message = ""
    var shots = 0
    var moon = false             // low gravity this shot (the table feels sorry for you)
    var cueGag = 0               // 0: a cue. 1: rubber duck. 2: baguette. 3: pool noodle.

    var current: UInt32 { players.indices.contains(turn) ? players[turn] : 0 }

    func sanitized() -> PoolInfo? {
        var p = self
        p.players = Array(players.prefix(2))
        p.names = Array(names.prefix(2)).map { $0.limited(20) }
        guard p.names.count == p.players.count else { return nil }
        p.turn = min(max(turn, 0), 1)
        p.groups = groups.count == 2 ? groups.map { min(max($0, 0), 2) } : [0, 0]
        p.balls = Array(balls.prefix(16))
        for i in p.balls.indices {
            guard p.balls[i].pos.x.isFinite, p.balls[i].pos.y.isFinite, p.balls[i].pos.z.isFinite else { return nil }
            p.balls[i].pos = simd_clamp(p.balls[i].pos, SIMD3(repeating: -80), SIMD3(repeating: 80))
            p.balls[i].id = min(max(p.balls[i].id, 0), 15)
        }
        p.message = message.limited(160)
        p.cueGag = min(max(cueGag, 0), 3)
        return p
    }
}

struct PoolEvent: Codable, Equatable {
    enum Kind: String, Codable { case say, foul, crack, bonk, pocket, confetti, catSwat, launch }
    var kind: Kind
    var target: UInt32 = 0
    var text = ""
}

/// Everything the table's physics needs to know about the room around it.
struct PoolWorld {
    var item: RoomItem
    var roomHalf: SIMD2<Float>
    var boxes: [(lo: SIMD3<Float>, hi: SIMD3<Float>, label: String)]
    var people: [(id: UInt32, pos: SIMD3<Float>, name: String)]
    var catOwners: [UInt32]

    private var cs: (Float, Float) { (cos(item.angle), sin(item.angle)) }

    /// Ball center in world space.
    func world(_ l: SIMD3<Float>) -> SIMD3<Float> {
        let (c, s) = cs
        return SIMD3(item.x + l.x * c + l.z * s, kPoolFeltY + PoolTable.ballRadius + l.y, item.z - l.x * s + l.z * c)
    }

    func local(_ w: SIMD3<Float>) -> SIMD3<Float> {
        let (c, s) = cs
        let dx = w.x - item.x, dz = w.z - item.z
        return SIMD3(dx * c - dz * s, w.y - kPoolFeltY - PoolTable.ballRadius, dx * s + dz * c)
    }

    func worldDir(_ l: SIMD3<Float>) -> SIMD3<Float> {
        let (c, s) = cs
        return SIMD3(l.x * c + l.z * s, l.y, -l.x * s + l.z * c)
    }

    func localDir(_ w: SIMD3<Float>) -> SIMD3<Float> {
        let (c, s) = cs
        return SIMD3(w.x * c - w.z * s, w.y, w.x * s + w.z * c)
    }
}

/// One table's game: 8-ball rules and ball physics, run by the host. Kept free of networking,
/// so the self test can play whole games without one.
final class PoolGame {
    private(set) var info: PoolInfo
    private var vel = [SIMD3<Float>](repeating: .zero, count: 16)
    private var rng: SplitMix64
    private var firstHit: Int?
    private var pocketedNow: [Int] = []
    private var cueEscaped = false
    private var shooter: UInt32 = 0
    private var shotPower: Float = 0
    private var shotElevation: Float = 0
    private var cushionHits = 0
    private var escapeAge = [Float](repeating: 0, count: 16)
    private var stuckUntil = [Float](repeating: 0, count: 16)
    private var homing = false
    private var bonked = Set<UInt32>()
    private var scratches: [UInt32: Int] = [:]
    private var catShot = false
    private var gravity: Float = 9.8
    private var rollTime: Float = 0
    private var pocketedNowEscaped: [Int] = []

    init(item: UInt32, seed: UInt64 = UInt64.random(in: 1...UInt64.max)) {
        info = PoolInfo(item: item)
        rng = SplitMix64(seed: seed)
        rack()
    }

    func rack() {
        let r = PoolTable.ballRadius
        var order = [1, 2, 3, 4, 5, 6, 7, 9, 10, 11, 12, 13, 14, 15].shuffled(using: &rng)
        var balls = [PoolBall(id: 0, pos: PoolTable.cueSpot)]
        for row in 0..<5 {
            for k in 0...row {
                let id = row == 2 && k == 1 ? 8 : order.removeLast()
                let x = PoolTable.footSpot.x + Float(row) * r * 1.76
                let z = (Float(k) - Float(row) / 2) * r * 2.04
                balls.append(PoolBall(id: id, pos: SIMD3(x, 0, z)))
            }
        }
        info.balls = balls.sorted { $0.id < $1.id }
        info.groups = [0, 0]
        info.phase = .aiming
        info.winner = 0
        info.shots = 0
        info.moon = false
        info.turn = 0
        info.message = "New rack. Hit the top of the cue ball hard at your own risk."
        rollCueGag()
        vel = [SIMD3<Float>](repeating: .zero, count: 16)
        scratches.removeAll()
    }

    /// Now and then the cue isn't quite a cue.
    private func rollCueGag() {
        info.cueGag = Int.random(in: 0..<100, using: &rng) < 8 ? Int.random(in: 1...3, using: &rng) : 0
    }

    // MARK: Players

    @discardableResult
    func join(_ id: UInt32, name: String) -> Bool {
        if info.players.contains(id) { return true }
        guard info.players.count < 2 else { return false }
        info.players.append(id)
        info.names.append(name)
        // Taking over from someone who left mid-game: you get what the other player isn't shooting at.
        if info.players.count == 2, info.groups.count == 2, info.groups[0] != 0 { info.groups[1] = 3 - info.groups[0] }
        if info.players.count == 2 && info.shots == 0 { info.message = "\(info.names[0]) breaks." }
        return true
    }

    func leave(_ id: UInt32) {
        guard let i = info.players.firstIndex(of: id) else { return }
        info.players.remove(at: i)
        info.names.remove(at: i)
        if i < info.groups.count { info.groups.remove(at: i); info.groups.append(0) }
        if info.turn >= info.players.count { info.turn = 0 } else if i < info.turn { info.turn -= 1 }
    }

    // MARK: Shooting

    /// `angle` is in the table's local space: 0 points along +x, π/2 along +z.
    func shoot(by id: UInt32, angle: Float, power: Float, elevation: Float) -> [PoolEvent] {
        guard info.phase == .aiming, info.current == id, angle.isFinite, power.isFinite, elevation.isFinite,
              let cue = info.balls.firstIndex(where: { $0.id == 0 }), info.balls[cue].onTable else { return [] }
        let p = min(max(power, 0.02), 1), e = min(max(elevation, 0), PoolTable.maxElevation)
        let speed = p * PoolTable.maxSpeed
        vel[0] = SIMD3(cos(angle) * cos(e), sin(e), sin(angle) * cos(e)) * speed
        shooter = id
        shotPower = p
        shotElevation = e
        firstHit = nil
        pocketedNow = []
        cueEscaped = false
        cushionHits = 0
        homing = false
        bonked = []
        catShot = false
        gravity = info.moon ? 2.4 : 9.8
        rollTime = 0
        info.phase = .rolling
        info.shots += 1
        info.message = ""
        return []
    }

    var rolling: Bool { info.phase == .rolling }
    var positions: [(id: Int, pos: SIMD3<Float>, on: Bool, escaped: Bool)] { info.balls.map { ($0.id, $0.pos, $0.onTable, $0.escaped) } }

    /// Advances the balls by `dt`; returns what happened. Call only while `rolling`.
    func step(_ dt: Float, world w: PoolWorld) -> [PoolEvent] {
        guard rolling else { return [] }
        var ev: [PoolEvent] = []
        rollTime += dt
        let r = PoolTable.ballRadius
        for i in info.balls.indices where info.balls[i].onTable {
            if info.balls[i].escaped { stepLoose(i, dt, w, &ev); continue }
            var b = info.balls[i]
            var v = vel[b.id]
            if b.pos.y > 0 || v.y != 0 {     // also one struck downward: it lands at once, then rolls (and slows) as usual
                v.y -= gravity * dt
                b.pos.y += v.y * dt
                if b.pos.y <= 0 {
                    b.pos.y = 0
                    v.y = -v.y * 0.45
                    if v.y < 0.3 { v.y = 0 }
                }
            }
            b.pos.x += v.x * dt
            b.pos.z += v.z * dt
            if b.pos.y == 0 && v.y == 0 {
                let s = simd_length(SIMD2(v.x, v.z))
                if s > 0 {
                    let ns = max(0, s - 0.55 * dt - 0.12 * s * dt)
                    v.x *= ns / s; v.z *= ns / s
                }
            }
            // Pockets, then cushions (a ball heading into a pocket doesn't bounce off the rail beside it).
            let flat = SIMD2(b.pos.x, b.pos.z)
            var nearPocket = false
            if b.pos.y < 0.03 {
                for p in PoolTable.pockets {
                    let d = simd_distance(flat, p)
                    if d < PoolTable.pocketRadius {
                        b.onTable = false
                        v = .zero
                        pocketedNow.append(b.id)
                        ev.append(PoolEvent(kind: .pocket, target: UInt32(b.id)))
                        break
                    }
                    if d < PoolTable.pocketRadius + 0.05 {
                        nearPocket = true
                        // Already past the cushions: it's on the lip, and the lip slopes one way.
                        if abs(flat.x) > PoolTable.halfX - r + 0.004 || abs(flat.y) > PoolTable.halfZ - r + 0.004 {
                            let pull = (p - flat) / d * (3 * dt)
                            v.x += pull.x; v.z += pull.y
                        }
                    }
                }
            }
            if b.onTable {
                let hx = PoolTable.halfX - r, hz = PoolTable.halfZ - r
                let over = b.pos.y > PoolTable.clearsCushion
                if abs(b.pos.x) > hx || abs(b.pos.z) > hz {
                    if over {
                        // Over the rail and off into the room: the foul Wii Play made famous, only worse.
                        if abs(b.pos.x) > PoolTable.halfX + 0.03 || abs(b.pos.z) > PoolTable.halfZ + 0.03 { escape(&b, &v, &ev) }
                    } else if !nearPocket {
                        if abs(b.pos.x) > hx { b.pos.x = hx * (b.pos.x > 0 ? 1 : -1); v.x = -v.x * 0.8; cushionHits += 1 }
                        if abs(b.pos.z) > hz { b.pos.z = hz * (b.pos.z > 0 ? 1 : -1); v.z = -v.z * 0.8; cushionHits += 1 }
                    }
                }
            }
            info.balls[i] = b
            vel[b.id] = v
        }
        // Ball against ball.
        for i in info.balls.indices where info.balls[i].onTable && !info.balls[i].escaped {
            for j in (i + 1)..<max(i + 1, info.balls.count) where info.balls[j].onTable && !info.balls[j].escaped {
                var d = info.balls[j].pos - info.balls[i].pos
                let dist = simd_length(d)
                guard dist < r * 2, dist > 1e-5 else { continue }
                d /= dist
                let a = info.balls[i].id, b = info.balls[j].id
                let rel = simd_dot(vel[a] - vel[b], d)
                let push = (r * 2 - dist) / 2
                info.balls[i].pos -= d * push
                info.balls[j].pos += d * push
                info.balls[i].pos.y = max(info.balls[i].pos.y, 0)
                info.balls[j].pos.y = max(info.balls[j].pos.y, 0)
                if rel > 0 {
                    vel[a] -= d * rel * 0.97
                    vel[b] += d * rel * 0.97
                    if a == 0, firstHit == nil { firstHit = b } else if b == 0, firstHit == nil { firstHit = a }
                }
            }
        }
        let quiet = info.balls.allSatisfy { b in
            !b.onTable || (!b.escaped && b.pos.y == 0 && simd_length(vel[b.id]) < 0.03)
        }
        if quiet || rollTime > 60 {
            for i in vel.indices { vel[i] = .zero }
            finishShot(world: w, &ev)
        }
        return ev
    }

    private func escape(_ b: inout PoolBall, _ v: inout SIMD3<Float>, _ ev: inout [PoolEvent]) {
        b.escaped = true
        escapeAge[b.id] = 0
        stuckUntil[b.id] = 0
        if b.id == 0 { cueEscaped = true }
        let lines = b.id == 0
            ? ["FOUL: BALL LEFT THE TABLE", "FOUL: BALL LEFT THE TABLE. And the building, spiritually.", "FOUL: BALL LEFT THE TABLE. It isn't coming back the same."]
            : ["The \(b.id)-ball has chosen freedom.", "The \(b.id)-ball is exploring other opportunities."]
        ev.append(PoolEvent(kind: b.id == 0 ? .foul : .launch, text: lines.randomElement(using: &rng)!))
        // Mostly it just leaves. Now and then, it remembers who did this.
        if b.id == 0 && shotPower > 0.75 && shotElevation > 0.4 && Int.random(in: 0..<3, using: &rng) == 0 { homing = true }
    }

    /// A ball loose in the room: walls, furniture, the ceiling, and whoever is in the way.
    private func stepLoose(_ i: Int, _ dt: Float, _ w: PoolWorld, _ ev: inout [PoolEvent]) {
        var b = info.balls[i]
        let id = b.id
        escapeAge[id] += dt
        var p = w.world(b.pos)
        var v = w.worldDir(vel[id])
        let r = PoolTable.ballRadius
        if stuckUntil[id] > escapeAge[id] {
            info.balls[i].pos = b.pos   // stuck in the ceiling, thinking about what it did
            return
        }
        if homing && id == 0, let target = w.people.first(where: { $0.id == shooter }) {
            let head = target.pos + SIMD3(0, 1.42, 0)
            // Steer the velocity itself onto the target: a plain pull toward it just orbits your
            // head forever, which is a different, less funny gag.
            let to = head - p
            let len = simd_length(to)
            if len > 1e-3 { v = simd_mix(v, to / len * 7, SIMD3(repeating: min(1, 7 * dt))) }
        } else {
            v.y -= gravity * dt
        }
        p += v * dt
        // The room.
        var bounced = false
        let hx = w.roomHalf.x - r, hz = w.roomHalf.y - r
        if p.x < -hx { p.x = -hx; v.x = abs(v.x) * 0.72; bounced = true } else if p.x > hx { p.x = hx; v.x = -abs(v.x) * 0.72; bounced = true }
        if p.z < -hz { p.z = -hz; v.z = abs(v.z) * 0.72; bounced = true } else if p.z > hz { p.z = hz; v.z = -abs(v.z) * 0.72; bounced = true }
        if p.y > kWallHeight - r {
            p.y = kWallHeight - r
            v.y = -abs(v.y) * 0.6
            bounced = true
            if !homing, Int.random(in: 0..<5, using: &rng) == 0 {
                stuckUntil[id] = escapeAge[id] + 3
                v = SIMD3(0, -0.2, 0)
                ev.append(PoolEvent(kind: .say, text: "The \(id == 0 ? "cue ball" : "\(id)-ball") is now embedded in the ceiling. Everyone act natural."))
            }
        }
        if p.y < r {
            p.y = r
            v.y = abs(v.y) * 0.55
            if v.y < 0.4 { v.y = 0 }
            let f = max(0, 1 - 2.2 * dt)
            v.x *= f; v.z *= f
        }
        // Back onto the felt? A legal landing, against all odds.
        let l = w.local(p)
        if abs(l.x) < PoolTable.halfX - r, abs(l.z) < PoolTable.halfZ - r, l.y <= 0, v.y <= 0 {
            b.escaped = false
            b.pos = SIMD3(l.x, 0, l.z)
            vel[id] = w.localDir(v) * 0.6
            vel[id].y = 0
            homing = false
            if id == 0 { cueEscaped = false }
            info.balls[i] = b
            ev.append(PoolEvent(kind: .say, text: "It came back?! Nobody touch anything."))
            return
        }
        for bb in w.boxes {
            let c = simd_clamp(p, bb.lo, bb.hi)
            let off = p - c
            let dist = simd_length(off)
            guard dist < r else { continue }
            let n: SIMD3<Float> = dist > 1e-5 ? off / dist : SIMD3(0, 1, 0)
            p = (dist > 1e-5 ? c : SIMD3(p.x, bb.hi.y, p.z)) + n * r
            let vn = simd_dot(v, n)
            if vn < 0 {
                if simd_length(v) > 3, !bb.label.isEmpty, Int.random(in: 0..<4, using: &rng) == 0 {
                    ev.append(PoolEvent(kind: .say, text: "The \(bb.label) has filed a formal complaint."))
                }
                v -= 1.6 * vn * n
            }
            bounced = true
        }
        // People.
        for person in w.people where !bonked.contains(person.id) {
            let eye = person.pos + SIMD3(0, 1.42, 0)
            let body = person.pos + SIMD3(0, 0.8, 0)
            let hitHead = simd_distance(p, eye) < 0.42
            let hitBody = simd_distance(p, body) < 0.45
            guard hitHead || hitBody else { continue }
            if homing && person.id == shooter || hitHead {
                bonked.insert(person.id)
                ev.append(PoolEvent(kind: .crack, target: person.id,
                                    text: person.id == shooter ? "\(person.name) has been hit by their own shot. Your warranty is void."
                                                                : "\(person.name) took one to the face. Screen damage is not covered."))
                if person.id == shooter { homing = false }
            } else {
                bonked.insert(person.id)
                ev.append(PoolEvent(kind: .bonk, target: person.id, text: "BONK! \(person.name) is now part of the game."))
            }
            var away = p - body
            away.y = 0
            let al = simd_length(away)
            v = (al > 1e-3 ? away / al : SIMD3(1, 0, 0)) * 3 + SIMD3(0, 2, 0)
        }
        if bounced && id == 0 && homing && simd_length(v) < 2.5 { v = simd_normalize(v + SIMD3(0, 0.01, 0)) * 2.5 }
        b.pos = w.local(p)
        vel[id] = w.localDir(v)
        info.balls[i] = b
        // Comes to rest on the floor, or wanders too long: it goes back at the end of the shot.
        let settled = p.y <= r + 0.001 && simd_length(v) < 0.2
        if settled || escapeAge[id] > 9 {
            homing = id == 0 ? false : homing
            info.balls[i].onTable = false
            info.balls[i].escaped = false
            pocketedNowEscaped.append(id)
            vel[id] = .zero
        }
    }

    // MARK: Rules

    private func respot(_ id: Int) {
        guard let i = info.balls.firstIndex(where: { $0.id == id }) else { return }
        var spot = id == 0 ? PoolTable.cueSpot : PoolTable.footSpot
        // Slide along the table until the spot is free.
        var tries = 0
        while tries < 80, info.balls.contains(where: { $0.id != id && $0.onTable && simd_distance($0.pos, spot) < PoolTable.ballRadius * 2.1 }) {
            spot.x += id == 0 ? -0.04 : 0.04
            if abs(spot.x) > PoolTable.halfX - 0.08 { spot.x = id == 0 ? -0.3 : 0.3; spot.z += 0.11 }
            tries += 1
        }
        info.balls[i].pos = spot
        info.balls[i].onTable = true
        info.balls[i].escaped = false
    }

    private func finishShot(world w: PoolWorld, _ ev: inout [PoolEvent]) {
        let escapedNow = pocketedNowEscaped
        pocketedNowEscaped = []
        // A cat's shot is nobody's shot: whatever it sinks stays sunk, and it's still your turn.
        // The same goes for one whose player left while the balls were rolling.
        if catShot || !info.players.contains(shooter) {
            let cat = catShot
            catShot = false
            info.phase = .aiming
            for id in escapedNow { respot(id) }
            if pocketedNow.contains(0) { respot(0) }
            if pocketedNow.contains(8) { respot(8) }
            guard cat else { info.message = "That shot was taken by someone who has left. It doesn't count."; return }
            info.message = pocketedNow.isEmpty ? "The cat regrets nothing." : "The cat sank the \(pocketedNow.map { "\($0)" }.joined(separator: ", ")). It will not be apologizing."
            ev.append(PoolEvent(kind: .say, text: info.message))
            return
        }
        let me = info.turn
        let solo = info.players.count < 2
        let cueLost = pocketedNow.contains(0) || cueEscaped || escapedNow.contains(0)
        for id in escapedNow where id != 0 { respot(id) }
        let sunk = pocketedNow.filter { $0 != 0 }
        var myGroup = info.groups.indices.contains(me) ? info.groups[me] : 0
        // The 8 only counts if your own were gone before this shot.
        let cleared = myGroup != 0 && !info.balls.contains { ($0.onTable || pocketedNow.contains($0.id)) && PoolTable.group($0.id) == myGroup }
        let wrongFirst = firstHit.map { h in myGroup != 0 && TableGroupClear.notAllowed(h, group: myGroup, balls: info.balls, pocketedNow: pocketedNow) } ?? true
        let foul = cueLost || wrongFirst
        // Solids and stripes get decided by the first ball legally sunk.
        if myGroup == 0, !foul, let first = sunk.first(where: { $0 != 8 }) {
            myGroup = PoolTable.group(first)
            if info.groups.indices.contains(me) { info.groups[me] = myGroup }
            if info.groups.count > 1 { info.groups[1 - me] = myGroup == 1 ? 2 : 1 }
        }
        // The 8-ball ends the game one way or the other.
        if sunk.contains(8), info.shots == 1, cueLost {
            respot(8)       // on the break, with the cue ball right behind it: neither a win nor a loss
        } else if sunk.contains(8) {
            let legal = cleared && !foul
            let name = info.names.indices.contains(me) ? info.names[me] : "Someone"
            let lucky = info.shots == 1
            info.phase = .over
            info.winner = legal || lucky ? info.current : (solo ? 0 : info.players[1 - me])
            info.message = lucky ? "\(name) sank the 8 on the break. Legally questionable. Spiritually perfect."
                : legal ? "\(name) wins! Nobody is more surprised than the table."
                : "\(name) sank the 8 too early. Bold. Wrong, but bold."
            if cueLost { respot(0) }
            ev.append(PoolEvent(kind: legal || lucky ? .confetti : .say, text: info.message))
            return
        }
        // Commentary, because someone has to say it.
        var line = ""
        if cueLost {
            let n = (scratches[shooter] ?? 0) + 1
            scratches[shooter] = n
            respot(0)
            line = n >= 3 ? "That's \(n) in a row. The table feels bad, so gravity is taking the next shot off."
                          : ["Scratch. The cue ball is back, and it remembers.", "Scratch. Technically that's a pocket.", "Foul! Ball in hand… well, on the table."].randomElement(using: &rng)!
            if n >= 3 { info.moon = true; scratches[shooter] = 0 }
        } else {
            scratches[shooter] = 0
            info.moon = false
            if firstHit == nil {
                line = ["Missed everything. A rare and difficult shot.", "A bold decision to hit nothing at all."].randomElement(using: &rng)!
            } else if sunk.count >= 3 {
                line = "\(sunk.count) balls in one shot! Someone call the geometry department."
                ev.append(PoolEvent(kind: .confetti, text: line))
                line = ""
            } else if cushionHits >= 7 {
                line = "\(cushionHits) cushions. It got there in the end, wherever there was."
            } else if foul {
                line = "Wrong ball first. That's a foul."
            } else if sunk.isEmpty, shotPower < 0.08 {
                line = "An extremely polite tap."
            }
        }
        // Next player: you keep shooting if you sank your own without a foul.
        let sankOwn = sunk.contains { myGroup != 0 && PoolTable.group($0) == myGroup }
        if !solo && (foul || !sankOwn) { info.turn = 1 - me }
        info.phase = .aiming
        rollCueGag()
        info.message = line
        if !line.isEmpty { ev.append(PoolEvent(kind: .say, text: line)) }
        if solo, !info.balls.contains(where: { $0.onTable && $0.id != 0 && $0.id != 8 }) {
            // Practice: everything but the 8 is gone.
            info.groups[0] = max(info.groups[0], 1)
        }
        catMischief(w, &ev)
    }

    /// Sometimes the cat decides the table is a toy.
    private func catMischief(_ w: PoolWorld, _ ev: inout [PoolEvent]) {
        guard !w.catOwners.isEmpty, Int.random(in: 0..<100, using: &rng) < 10 else { return }
        let candidates = info.balls.filter { $0.onTable && $0.id != 0 && $0.id != 8 }
        guard let ball = candidates.randomElement(using: &rng), let owner = w.catOwners.randomElement(using: &rng) else { return }
        // Bat it toward the nearest pocket.
        let flat = SIMD2(ball.pos.x, ball.pos.z)
        guard let pocket = PoolTable.pockets.min(by: { simd_distance($0, flat) < simd_distance($1, flat) }) else { return }
        let dir = simd_normalize(pocket - flat + SIMD2(Float.random(in: -0.12...0.12, using: &rng), Float.random(in: -0.12...0.12, using: &rng)))
        vel[ball.id] = SIMD3(dir.x, 0, dir.y) * Float.random(in: 2.0...3.6, using: &rng)
        firstHit = ball.id
        pocketedNow = []
        catShot = true
        rollTime = 0
        info.phase = .rolling
        info.message = ""
        ev.append(PoolEvent(kind: .catSwat, target: owner, text: "Hold on. Is that a cat on the table?"))
    }
}

/// Which balls you may legally hit first.
enum TableGroupClear {
    static func notAllowed(_ hit: Int, group: Int, balls: [PoolBall], pocketedNow: [Int]) -> Bool {
        let ownLeft = balls.contains { b in
            (b.onTable || pocketedNow.contains(b.id)) && PoolTable.group(b.id) == group
        }
        if hit == 8 { return ownLeft }
        return PoolTable.group(hit) != group
    }
}
