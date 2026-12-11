import AppKit
import Foundation
import Metal
import QuartzCore
import simd
import SwiftUI

/// Parkour, laser tag, depth of field and the parallel/GPU engine: the second half of `--featuretest`.
extension FeatureTest {
    // MARK: Parkour

    /// A careful robot that plays the real course with the real physics. Returns the stage it reached.
    static func playParkour(_ info: ParkourInfo, stages goal: Int) -> (reached: Int, seconds: Double) {
        let course = ParkourCourse(info)
        var body = ParkourBody(pos: [0, 0, 0.6])
        var t = 10.0
        var crumbled: [Int: Double] = [:]
        let h: Float = 1 / 120
        var hopping = false      // over a hurdle: land on this platform first
        var last: ParkourBlock?
        var aimed: ParkourBlock?
        while t < 10 + Double(goal) * 14 {
            let blocks = course.stages(from: body.pos.z + 10, to: body.pos.z - 16).flatMap(\.blocks)
            let steps = blocks.filter { $0.kind != .gate && $0.kind != .hurdle }
            if body.grounded != nil {
                last = steps.filter { abs(body.pos.z - $0.center.z) < $0.half.z + 0.12 && abs($0.top - body.pos.y) < 0.05 }.max { $0.center.z > $1.center.z } ?? last
                if let l = last { if l.stage >= goal { return (l.stage, t - 10) }; aimed = steps.filter { $0.center.z < l.center.z - 0.1 }.max { $0.center.z < $1.center.z } }
            }
            guard let here = last ?? steps.first, let next = aimed else { body.step([0, -kWalkSpeed * h], dt: h, height: kParkourStandHeight, blocks: blocks, t0: t, t1: t + Double(h)) { _ in false }; t += Double(h); continue }
            let edge = here.center.z - here.half.z
            var move = SIMD2<Float>(0, 0)
            var height = kParkourStandHeight
            if body.grounded != nil {
                let gate = blocks.first { $0.kind == .gate && $0.stage == here.stage && abs($0.center.z - body.pos.z) < 1.4 }
                let hurdle = blocks.first { $0.kind == .hurdle && $0.stage == here.stage && $0.center.z < body.pos.z && body.pos.z - $0.center.z < 0.75 }
                if gate != nil { height = kParkourCrouchHeight }
                let speed = gate != nil ? kCrouchSpeed : kSprintSpeed
                let wait = next.kind == .mover && body.pos.z < edge + 0.35
                let flight = 2 * kJumpVelocity / kGravity
                let landing = next.at(t + Double(flight)).center.x
                let lineX = min(max(next.kind == .mover ? landing : next.center.x, here.at(t).center.x - here.half.x * 0.8), here.at(t).center.x + here.half.x * 0.8)
                let dx = lineX - body.pos.x
                move.x = max(-speed * h, min(speed * h, dx)) * (abs(body.pos.z - edge) < 1.2 ? 0.75 : 0.6)
                if wait, abs(landing - body.pos.x) > next.half.x + 0.9 || abs(dx) > 0.25 { move.y = 0 } else { move.y = -((speed * h) * (speed * h) - move.x * move.x).squareRoot() }
                if body.pos.z + move.y <= edge - 0.05 || hurdle != nil { hopping = hurdle != nil; body.jump() }
            } else {
                // In the air: cover what's left of the gap in the time that's left.
                let rise = next.top - body.pos.y
                let under = body.vy * body.vy - 2 * kGravity * rise
                let left = under > 0 ? max((body.vy + under.squareRoot()) / kGravity, 0.02) : 0.02
                let goalZ = hopping ? edge + 0.4 : next.center.z + next.half.z - min(next.half.z, 0.5)
                let tx = hopping ? here.center.x : next.at(t + Double(left)).center.x
                move = SIMD2(tx - body.pos.x, goalZ - body.pos.z) / left * h
                let len = simd_length(move), top = kSprintSpeed * h
                if len > top { move *= top / len }
            }
            body.step(move, dt: h, height: height, blocks: blocks, t0: t, t1: t + Double(h)) { s in crumbled[s].map { t - $0 > ParkourPlay.crumbleAfter } ?? false }
            if let g = body.grounded, g.kind == .crumble, crumbled[g.stage] == nil { crumbled[g.stage] = t }
            if body.bounced, let b = steps.first(where: { $0.kind == .bouncer && abs(body.pos.z - $0.center.z) < $0.half.z + 0.12 && abs($0.top - body.pos.y) < 0.1 }) {
                last = b; aimed = steps.filter { $0.center.z < b.center.z - 0.1 }.max { $0.center.z < $1.center.z }
            }
            t += Double(h)
            if body.pos.y < min(here.top, next.top) - kParkourFallDepth {
                if CommandLine.arguments.contains("--trace") { print("  fell: L\(info.level) seed \(info.seed) from \(here.kind) \(here.stage) to \(next.kind), at \(body.pos - here.center), next is \(next.center - here.center) ±\(next.half), here ±\(here.half)") }
                return (here.stage, t - 10)
            }
        }
        return (last?.stage ?? 0, t - 10)
    }

    static func parkour() {
        for level in [1, 3, 5, 8, 10] {
            let runs = Par.map(8) { s in playParkour(ParkourInfo(seed: UInt32(s) * 7919 + 3, level: level, ramp: false), stages: 60).reached }
            let made = runs.filter { $0 >= 60 }.count
            expect(made >= (level < 10 ? 7 : 6), "level \(level) can be done: a robot clears 60 platforms on \(made) of 8 courses (stages reached: \(runs))")
        }
        let a = ParkourCourse(ParkourInfo(seed: 5, level: 4, ramp: true)), b = ParkourCourse(ParkourInfo(seed: 5, level: 4, ramp: true))
        _ = a.stages(from: 0, to: -3000)
        for k in 0..<600 { _ = b.stage(k) }
        expect((0..<600).allSatisfy { a.stage($0).exit == b.stage($0).exit }, "every Mac builds the same course, however far ahead it looks")
        expect(a.difficulty(400) > a.difficulty(0) + 0.5, "it gets harder the farther you go")
        let easy = ParkourCourse(ParkourInfo(seed: 9, level: 1, ramp: false)), hard = ParkourCourse(ParkourInfo(seed: 9, level: 10, ramp: false))
        func gaps(_ c: ParkourCourse) -> Float { (1..<300).reduce(Float(0)) { $0 + c.stage($1 - 1).exit.z - c.stage($1).entry.z } / 299 }
        expect(gaps(hard) > gaps(easy) * 1.5, "harder means longer jumps (\(gaps(easy)) m against \(gaps(hard)) m on average)")
        let t0 = ProcessInfo.processInfo.systemUptime
        let far = ParkourCourse(ParkourInfo(seed: 1, level: 5, ramp: true))
        let s = far.stages(from: -20_000, to: -20_100)
        expect(s.first.map { $0.exit.z < -19_900 } ?? false, "it's still going after 20 km (built in \(Int((ProcessInfo.processInfo.systemUptime - t0) * 1000)) ms)")

        // The same thing through the real game: keys, checkpoints, lives.
        let g = GameState()
        g.loadDemo()
        g.rooms[0] = .parkourRoom(id: g.rooms[0].id, name: "P", info: ParkourInfo(seed: 3, level: 1, ramp: false))
        g.drones.removeAll(); g.propStates.removeAll(); g.rooms[0].props = []
        g.roomEnteredChallenges()
        guard let pk = g.parkour, let me = g.me else { expect(false, "parkour starts in the game"); return }
        g.firstPerson = true
        g.putOnCourse(me, at: [0, 0, 0.6])
        let c = Clock()
        g.keyPressed(Key.w, now: c.t)
        for _ in 0..<120 where !pk.running { frames(g, c, 1) }
        expect(pk.running && me.pos.z < -2, "walking off the start platform starts a run")
        frames(g, c, 400)
        expect(pk.lives < kParkourLives || !pk.running, "walking straight off the edge costs a life")
        g.forgetHeldKeys()
        pk.running = true; pk.lives = 2
        g.putOnCourse(me, at: pk.course.stage(8).spawn)
        frames(g, c, 5)
        expect(pk.checkpoint == 8, "the arch at stage 8 saves your place")
        me.pos.y -= 30; pk.body.pos.y -= 30
        frames(g, c, 3)
        expect(pk.lives == 1 && simd_distance(me.pos, pk.course.stage(8).spawn) < 1, "falling puts you back there, one life down")
        pk.body.pos.y -= 30
        frames(g, c, 3)
        expect(!pk.running && me.pos.z > -1 && g.parkourHUD.last != nil, "out of lives: back to the start, distance kept")
    }

    // MARK: Laser tag

    static func laser() {
        for teams in [0, 2, 3, 4] {
            for size in [24, 30] {
                let bad = Par.map(10) { s -> String? in
                    let room = LaserMapGenerator.makeRoom(name: "L", info: LaserInfo(seed: UInt32(s) * 99_991 + 7, size: size, teams: teams))
                    guard room.laserBases.count == teams else { return "bases" }
                    guard room.items.count <= kMaxItemsPerRoom, LaserMapGenerator.playable(room) else { return "unplayable" }
                    let grid = NavGrid(room: room, clearance: 0.3, cell: 0.3)
                    var c = LaserConfig(); c.teams = teams; c.perTeam = LaserConfig.maxPerTeam(teams); c.solo = 20
                    for team in LaserMapGenerator.spawns(room, config: c, grid: grid) {
                        for p in team {
                            guard !grid.isBlocked(SIMD2(p.x, p.z)), let first = team.first else { return "someone starts inside something" }
                            if teams == 0, grid.findPath(from: SIMD2(first.x, first.z), to: SIMD2(p.x, p.z), maxExpansions: 60_000) == nil { return "cut off" }
                        }
                    }
                    // Nobody can shoot a base from where they start.
                    let boxes = LaserMath.boxes(room)
                    for (i, a) in room.laserBases.enumerated() { for (j, b) in room.laserBases.enumerated() where i < j {
                        if LaserMath.clear(SIMD3(a.x, 1.2, a.z), SIMD3(b.x, 1.2, b.z), boxes) { return "bases see each other" }
                    } }
                    return try! JSONDecoder().decode(Room.self, from: JSONEncoder().encode(room)).laser == room.laser ? nil : "coding"
                }.compactMap { $0 }
                expect(bad.isEmpty, "\(size) m laser maps for \(teams == 0 ? "no teams" : "\(teams) teams"): connected, clear starts, no base-to-base shots \(Set(bad))")
            }
        }
        // Hit zones, seen from the front at 5 m.
        let t = LaserTarget(id: 2, team: 1, pos: .zero, yaw: 0)
        func shoot(_ x: Float, _ y: Float, _ target: LaserTarget) -> LaserPart? { LaserMath.hit(target, [x, y, 5], [0, 0, -1])?.1 }
        expect(shoot(0, 1.35, t) == .head && LaserPart.head.points == 20, "head: 20")
        expect(shoot(0, 0.75, t) == .torso && LaserPart.torso.points == 10, "body: 10")
        expect(shoot(0.4, 0.65, t) == .limb && shoot(0.13, 0.2, t) == .limb && LaserPart.limb.points == 5, "arms and legs: 5")
        expect(shoot(0.8, 1, t) == nil && shoot(0, 1.7, t) == nil, "near misses miss")
        var low = t; low.crouching = true
        expect(shoot(0, 1.35, low) == nil && shoot(0, 0.82, low) == .head, "crouching gets your head out of the way")
        let wall: [(lo: SIMD3<Float>, hi: SIMD3<Float>)] = [([-1, 0, 2], [1, 2.3, 2.3])]
        let blocked = LaserMath.cast([0, 1.3, 5], [0, 0, -1], shooter: 1, team: 0, half: [10, 10], boxes: wall, players: [t], bases: [])
        let mate = LaserMath.cast([0, 1.3, 5], [0, 0, -1], shooter: 1, team: 1, half: [10, 10], boxes: [], players: [t], bases: [])
        expect(blocked.player == 0 && abs(blocked.t - 2.7) < 0.01 && mate.player == 0, "walls stop beams; teammates can't be hit")
        for teams in [0, 2, 3, 4] { var c = LaserConfig(); c.teams = teams; c.perTeam = 99; c.solo = 99; expect(c.sanitized().capacity <= 20, "never more than 20 players (\(teams) teams: \(c.sanitized().capacity))") }
    }

    /// Two real players, a real host.
    static func laserNetwork(_ A: GameState, _ B: GameState) {
        let both = [A, B]
        guard let server = A.server else { expect(false, "there's a host"); return }
        A.createRoom(name: "Lasers", template: .laser)
        guard wait(both, 4, until: { A.currentRoom?.laser != nil && B.rooms.contains { $0.laser != nil } }) else { expect(false, "a laser tag room is made"); return }
        let rid = A.currentRoomID
        var duel = LaserConfig(); duel.teams = 2; duel.perTeam = 1; duel.fill = false
        A.startLaser(duel)
        expect(wait(both, 3) { B.laserMatches[rid]?.match.phase == .lobby }, "everyone in the house hears about a match")
        B.joinLaser(rid)
        expect(wait(both, 3) { B.currentRoomID == rid && A.laserHere?.match.players.count == 2 }, "joining from another room takes you there")
        A.laserGo()
        expect(wait(both, 3) { A.laserFrozen && B.laserFrozen }, "a countdown, with everyone in place")
        let base = A.currentRoom!.laserBases[A.laserHere!.match.player(A.myID)!.team]
        expect(simd_distance(SIMD2(A.me!.pos.x, A.me!.pos.z), SIMD2(base.x, base.z)) < 3.5, "you start at your own base")
        expect(wait(both, 6) { A.laserHere?.match.phase == .running && B.laserHere?.match.phase == .running }, "go")

        func stand(_ g: GameState, _ p: SIMD3<Float>, yaw: Float) {
            g.me!.pos = p; g.me!.targetPos = p; g.me!.yaw = yaw; g.me!.targetYaw = yaw
            g.camYaw = wrapAngle(yaw + .pi); g.fpPitch = 0
        }
        stand(A, [0, 0, 1.6], yaw: .pi); stand(B, [0, 0, -1.6], yaw: 0)
        wait(both, 0.8) { false }
        stand(A, [0, 0, 1.6], yaw: .pi)
        wait(both, 0.1) { false }
        A.fireLaser()
        expect(wait(both, 2) { (A.laserHere?.match.player(A.myID)?.score ?? 0) == 20 && B.laserMyDown() > 3.5 && B.laserMyDown() <= 5 }, "a shot between the eyes: 20 points, and their blaster's out for 5 seconds (\(String(format: "%.1f", B.laserMyDown())))")
        stand(B, [0, 0, -1.6], yaw: 0)
        B.laserLastShot = -10
        B.client?.send(.laserFire(rid, origin: B.eye, dir: [0, 0, 1]))
        A.laserLastShot = -10
        wait(both, 0.5) { false }
        A.fireLaser()
        wait(both, 0.6) { false }
        expect(A.laserHere?.match.player(B.myID)?.score == 0, "a dead blaster can't shoot, whatever the client says")
        expect(A.laserHere?.match.player(A.myID)?.score == 20, "and someone who's already down is worth nothing")

        // The rival base, three times. (The test's host skips the half-minute waits.)
        let enemy = A.laserHere!.match.player(B.myID)!.team
        let target = A.currentRoom!.laserBases[enemy]
        let toward = simd_normalize(SIMD2(-target.x, -target.z))
        var scores: [Int] = []
        for k in 1...3 {
            let p = SIMD2(target.x, target.z) + toward * 1.5
            stand(A, SIMD3(p.x, 0, p.y), yaw: atan2(-toward.x, -toward.y))
            wait(both, 0.5) { false }
            stand(A, SIMD3(p.x, 0, p.y), yaw: atan2(-toward.x, -toward.y))
            wait(both, 0.1) { false }
            A.fireLaser()
            wait(both, 2) { (A.laserHere?.match.teamScores.max() ?? 0) >= 20 + 50 * k }
            scores.append(A.laserHere?.match.teamScores.max() ?? 0)
            if k == 1 {
                let down = A.laserHere?.match.bases.first { $0.team == enemy }?.downFor ?? 0
                expect(down > 25, "a base that's been hit is out for 30 seconds (\(Int(down)))")
                wait(both, 0.4) { false }
                A.fireLaser()
                wait(both, 0.6) { false }
                expect(A.laserHere?.match.teamScores.max() == 70, "hitting it again meanwhile does nothing")
            }
            if k < 3 { server.queue.sync { server.lasers[rid]?.baseDownUntil = [:] } }
        }
        expect(scores == [70, 120, 170], "50 points a time: \(scores)")
        expect(wait(both, 2) { B.laserHere?.match.phase == .done } && B.laserHere?.match.winners == [1 - enemy], "three hits on a base wins: \(B.laserHere.map { B.laserResult($0.match) } ?? "?")")
        expect(wait(both, 2) { A.currentRoom?.records.first?.seconds == 170 }, "the best score is on the list")

        // Score screens: skip, play again, end, restart, leave.
        expect(A.showingResults && B.showingResults, "both see the results")
        A.skipResults()
        wait(both, 0.6) { false }
        expect(A.shownLaser(rid) == nil && B.shownLaser(rid) != nil && A.laserMatches[rid] != nil, "skipping them is only for you")
        B.skipResults()
        expect(wait(both, 2) { A.laserMatches[rid] == nil && B.laserMatches[rid] == nil }, "once everyone has, they're gone")
        func begin() -> Bool {
            A.startLaser(duel)
            guard wait(both, 3, until: { B.laserMatches[rid]?.match.phase == .lobby }) else { return false }
            B.joinLaser(rid)
            guard wait(both, 3, until: { A.laserHere?.match.players.count == 2 }) else { return false }
            A.laserGo()
            return wait(both, 8) { A.laserHere?.match.phase == .running && B.laserHere?.match.phase == .running }
        }
        wait(both, 2.5) { false }
        expect(begin(), "and the next match can start")
        B.endLaser(); B.restartLaser()
        wait(both, 0.6) { false }
        expect(A.laserHere?.match.phase == .running, "only the organizer can end or restart it for everyone")
        server.queue.sync { server.lasers[rid]?.match.players[0].score = 45; server.lasers[rid]?.match.teamScores[0] = 45 }
        A.restartLaser()
        expect(wait(both, 3) { A.laserHere?.match.phase == .countdown && B.laserHere?.match.phase == .countdown }, "restart: back to 3-2-1")
        expect(A.laserHere?.match.players.count == 2 && A.laserHere?.match.teamScores == [0, 0] && A.laserHere?.match.players.allSatisfy { $0.score == 0 } == true, "same people, scores at zero")
        wait(both, 6) { A.laserHere?.match.phase == .running }
        // Leaving doesn't mend a blaster.
        server.queue.sync { server.lasers[rid]?.downUntil[B.myID] = server.now + 5 }
        duel.fill = false
        A.endLaser()
        expect(wait(both, 3) { B.laserHere?.match.phase == .done && B.laserHere?.match.verdict.contains("ended the match early") == true }, "the organizer can end it: \(B.laserHere.map { B.laserResult($0.match) } ?? "?")")
        B.restartLaser()
        expect(wait(both, 3) { A.laserHere?.match.phase == .countdown && A.laserHere?.match.organizer == B.myID }, "anyone who played can ask for another round from the results")
        A.leaveLaser()
        expect(wait(both, 3) { A.laserHere == nil && B.laserHere == nil }, "leaving a two-player countdown calls it off")
        wait(both, 2.5) { false }
        duel.fill = true; duel.perTeam = 2
        expect(begin(), "another, with CPU players")
        server.queue.sync { server.lasers[rid]?.downUntil[B.myID] = server.now + 5 }
        B.leaveLaser()
        expect(wait(both, 3) { !B.laserPlaying && A.laserHere?.match.players.count == 4 && B.laserHere?.match.phase == .running }, "you can leave mid-match and watch; a CPU player takes over")
        B.joinLaser(rid)
        expect(wait(both, 3) { B.laserPlaying } && B.laserMyDown() > 1, "and come back, but that doesn't mend a blaster")
        A.leaveLaser()
        expect(wait(both, 3) { B.laserHere?.match.organizer == B.myID }, "if the organizer leaves, it's the next person's match")
        B.leaveLaser()
        expect(wait(both, 3) { A.laserHere == nil && B.laserHere == nil && A.avatars.count == 2 }, "when the last person leaves it's over, CPU players and all")
        wait(both, 2) { false }

        // Twenty players: four teams of five, nearly all of them CPUs.
        var big = LaserConfig(); big.teams = 4; big.perTeam = 5; big.skill = 2
        A.startLaser(big)
        expect(wait(both, 3) { A.laserHere?.match.phase == .lobby && A.currentRoom?.laserBases.count == 4 && B.currentRoom?.laserBases.count == 4 }, "a new match gets a map with four bases")
        B.joinLaser(rid, team: 3)
        wait(both, 2) { A.laserHere?.match.player(B.myID)?.team == 3 }
        A.laserGo()
        expect(wait(both, 8) { A.laserHere?.match.phase == .running }, "it starts")
        let m = A.laserHere!.match
        expect(m.players.count == 20 && (0..<4).allSatisfy { t in m.players.filter { $0.team == t }.count == 5 } && m.players.filter(\.cpu).count == 18, "20 players, five a side, CPU players in the empty places")
        expect(A.avatars.count == 20 && A.occupants(of: rid).count == 2, "everyone's in the arena; only people are in the people list")
        var worst = 0.0
        let t0 = ProcessInfo.processInfo.systemUptime
        wait(both, 45) { worst = max(worst, server.queue.sync { server.lastTickCost }); return ProcessInfo.processInfo.systemUptime - t0 > 25 && (A.laserHere?.match.teamScores.reduce(0, +) ?? 0) > 60 }
        let after = A.laserHere!.match
        expect(after.players.filter { $0.cpu && $0.score > 0 }.count >= 3, "CPU players hunt and hit: team scores \(after.teamScores) after \(Int(ProcessInfo.processInfo.systemUptime - t0)) s, slowest host tick \(String(format: "%.1f", worst * 1000)) ms")
        B.leaveLaser()
        expect(wait(both, 3) { A.laserHere?.match.player(B.myID) == nil && A.laserHere?.match.players.count == 20 }, "leave, and a CPU player takes your place")
        server.queue.sync { if let t = server.lasers[rid]?.token { server.advanceLaser(rid, token: t) } }     // "five minutes later"
        expect(wait(both, 3) { A.laserHere?.match.phase == .done }, "when time's up the top score wins: \(A.laserHere.map { A.laserResult($0.match) } ?? "?")")
        let done = A.laserHere!.match
        expect(done.winners.allSatisfy { done.teamScores[$0] == done.teamScores.max() } && !done.winners.isEmpty, "and it is the top score")
        A.switchRoom(A.rooms.first { $0.laser == nil }!.id); B.switchRoom(A.rooms.first { $0.laser == nil }!.id)
        wait(both, 2) { A.currentRoomID != rid && B.currentRoomID != rid }

        // Parkour, as the host sees it.
        A.createRoom(name: "Sky", template: .parkour, parkour: ParkourInfo(seed: 0, level: 2, ramp: true))
        expect(wait(both, 4) { A.parkour != nil }, "a parkour room is made")
        let sky = A.currentRoomID
        A.client?.send(.parkourStart(sky))
        if let pk = A.parkour { pk.running = true; A.putOnCourse(A.me!, at: pk.course.stage(8).spawn) }
        wait(both, 1.2) { false }
        if let pk = A.parkour { A.putOnCourse(A.me!, at: pk.course.stage(8).spawn + SIMD3(0, 0, -0.5)) }
        wait(both, 0.4) { false }
        let z = -(A.me?.pos.z ?? 0)
        if CommandLine.arguments.contains("--trace") { print("  host: \(server.queue.sync { server.parkourRuns }), z \(z), running \(A.parkour?.running ?? false), host pose \(server.queue.sync { server.clients[A.myID]?.info?.pose.z ?? 9 })") }
        A.client?.send(.parkourEnd(sky, meters: 99_999))
        expect(wait(both, 3) { (A.currentRoom?.records.first?.seconds ?? 0) > 0 } && (A.currentRoom?.records.first?.seconds ?? 0) <= Double(z) + 0.5 && (A.currentRoom?.records.first?.seconds ?? 0) < 22, "distances are measured by the host, not claimed, and nobody gets there faster than they can sprint (\(A.currentRoom?.records.first?.seconds ?? 0) m)")
        A.setParkour(level: 9)
        expect(wait(both, 3) { A.currentRoom?.parkour?.level == 9 && B.rooms.first { $0.id == sky }?.parkour?.level == 9 && A.currentRoom?.records.isEmpty == true }, "the difficulty can be changed for everyone; records start over")
        A.switchRoom(A.rooms[0].id)
        wait(both, 2) { A.currentRoomID == A.rooms[0].id }
    }

    // MARK: Engine

    static func swarm(_ n: Int, in room: Room) -> [SimDrone] {
        var rng = SplitMix64(seed: 11)
        return (0..<n).map { i in
            SimDrone(id: UInt32(i + 1), owner: UInt32(i % 3 + 1),
                     pos: SIMD3(Float.random(in: -1...1, using: &rng) * (room.width / 2 - 0.5), Float.random(in: 0.5...2.4, using: &rng), Float.random(in: -1...1, using: &rng) * (room.depth / 2 - 0.5)), vel: .zero)
        }
    }

    static func engine() {
        let room = MazeGenerator.makeRoom(name: "M", size: .large, seed: 12)
        let people = (1...6).map { SimRoom.Person(id: UInt32($0), pose: Pose(x: Float($0) * 2 - 7, y: 0, z: Float($0 % 3) * 3 - 3, yaw: 0, flags: 0), walk: .zero, name: "P", hasCat: false) }
        let sim = SimRoom(room, people: people)
        var one = swarm(3000, in: room), many = one
        for _ in 0..<60 {
            Par.forceSerial = true; DroneSim.tickCPU(&one, room: sim)
            Par.forceSerial = false; DroneSim.tickCPU(&many, room: sim)
        }
        expect(zip(one, many).allSatisfy { $0.pos == $1.pos && $0.vel == $1.vel }, "all cores together get exactly what one core gets (3000 drones, 60 ticks)")
        if let gpu = GPUSim.shared {
            var g = one, c = one
            expect(gpu.tick(&g, room: sim), "the GPU runs a swarm")
            DroneSim.tickCPU(&c, room: sim)
            let off = zip(g, c).map { simd_distance($0.pos, $1.pos) }
            // (A drone exactly between two walls may go either way; the rest have to agree.)
            expect(off.filter { $0 > 0.002 }.count < 15, "and agrees with the CPU (\(off.filter { $0 > 0.002 }.count) of 3000 off by more than 2 mm)")
            expect(zip(g, c).filter { $0.hit != $1.hit }.count < 4, "including who gets bumped")
        }
        // Rendering: the GPU culls; what's left must be the same picture as a camera that sees it all.
        RenderSettings.persist = false
        guard let device = MTLCreateSystemDefaultDevice(), let r = Renderer(device: device) else { print("  (no GPU here: skipping the renderer)"); return }
        let s = GameState()
        s.loadDemo()
        _ = s.update(dt: 0, now: CACurrentMediaTime())
        r.game = s
        s.firstPerson = false; s.aspect = 1.6; s.updateCamera()
        func picture(_ w: Int = 320, _ h: Int = 200) -> [UInt8] { (r.renderImage(width: w, height: h)?.dataProvider?.data as Data?).map { [UInt8]($0) } ?? [] }
        for (fx, dof) in [(0, 0), (1, 0), (2, 0), (0, 1), (2, 1)] as [(Int, Float)] {
            for msaa in [false, true] {
                s.settings.effects = fx; s.settings.dofAmount = dof; s.settings.msaa = msaa
                let p = picture()
                let mean = p.isEmpty ? 0 : Double(p.reduce(0) { $0 + Int($1) }) / Double(p.count)
                expect(mean > 60 && mean < 200, "draws with effects \(fx), depth of field \(dof > 0 ? "on" : "off"), smoothing \(msaa ? "on" : "off") (average brightness \(Int(mean)))")
            }
        }
        // Depth of field: blurs what's out of focus, leaves what's in focus alone.
        s.settings.effects = 0; s.settings.msaa = true; s.drones.removeAll(); s.propStates.removeAll(); s.bursts.removeAll()
        s.rooms[0].items.removeAll { $0.kind.spec.isEffect }
        s.touchRoom()
        func detail(_ p: [UInt8]) -> Double {
            guard p.count >= 8 else { return 0 }
            var total = 0.0
            for i in stride(from: 0, to: p.count - 8, by: 4) {
                let diff: Int = abs(Int(p[i]) - Int(p[i + 4]))
                total += Double(max(0, diff - 8))
            }
            return total / Double(p.count / 4)
        }
        s.settings.dofAmount = 0.001; s.focusDistance = 8
        let sharp = detail(picture(1280, 800))
        s.settings.dofAmount = 1; s.focusDistance = 1
        let blurred = detail(picture(1280, 800))
        s.focusDistance = simd_distance(s.eye, s.me!.pos + SIMD3(0, 0.8, 0))
        let focused = detail(picture(1280, 800))
        if CommandLine.arguments.contains("--trace"), let im = r.renderImage(width: 1280, height: 800) {   // (what it looked at)
            print("  focus \(s.focusDistance) m, eye \(s.eye)")
            try? NSBitmapImageRep(cgImage: im).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: NSTemporaryDirectory() + "lazyroom-dof.png"))
        }
        expect(blurred < sharp * 0.75 && focused > blurred * 1.05, "depth of field blurs what's out of focus (detail \(String(format: "%.2f", sharp)) sharp, \(String(format: "%.2f", focused)) focused here, \(String(format: "%.2f", blurred)) focused elsewhere)")
        // The resolution follows the GPU.
        let gov = ResolutionGovernor()
        for _ in 0..<400 { gov.finished(gpu: 0.003 * Double(gov.scale * gov.scale), frame: 1 / 60, auto: true, nativePixels: 2_000_000) }
        let easy = gov.scale
        for _ in 0..<400 { gov.finished(gpu: 0.030 * Double(gov.scale * gov.scale), frame: 1 / 60, auto: true, nativePixels: 2_000_000) }
        expect(easy > 1.5 && gov.scale < 0.75, "automatic resolution goes up when the GPU is bored and down when it's struggling (\(easy)×, \(gov.scale)×)")
        let held = gov.scale
        for _ in 0..<200 { gov.finished(gpu: 0.030 * Double(gov.scale * gov.scale), frame: 1 / 60, auto: true, nativePixels: 2_000_000) }
        expect(abs(gov.scale - held) < 0.11, "and then stays put")
    }

    /// CPU players that used to overlook the obvious.
    static func tactics() {
        var rng = SplitMix64(seed: 4)
        func row(_ k: ArcadeKind, _ set: [(Int, Int)], turn: Int) -> ArcadeState {
            var s = ArcadeRules.new(k, seed: 1)
            for (i, v) in set { s.cells[i] = v }
            s.turn = turn
            return s
        }
        // Gomoku: an open three and a four.
        let four = row(.gomoku, [(7 * 15 + 4, 1), (7 * 15 + 5, 1), (7 * 15 + 6, 1), (7 * 15 + 7, 1), (7 * 15 + 3, 2), (20, 2), (24, 2)], turn: 1)
        expect(ArcadeRules.cpuMove(four, rng: &rng)?.a == 7 * 15 + 8, "Gomoku: blocks a four")
        let three = row(.gomoku, [(7 * 15 + 5, 1), (7 * 15 + 6, 1), (7 * 15 + 7, 1), (20, 2), (24, 2)], turn: 1)
        expect([4, 8, 3, 9].map { 7 * 15 + $0 }.contains(ArcadeRules.cpuMove(three, rng: &rng)?.a ?? -1), "Gomoku: blocks an open three")
        // Morris: seat 0 is about to close 0-1-2.
        var mill = row(.morris, [(0, 1), (1, 1), (12, 2), (21, 2)], turn: 1)
        mill.aux[0] = 3; mill.aux[1] = 2
        mill.cells[16] = 1
        expect(ArcadeRules.cpuMove(mill, rng: &rng)?.a == 2, "Nine Men's Morris: blocks a mill")
        // Chess: the back rank. Black to move must do something about Ra8 (or Rd8) mate.
        let mate = ArcadeRules.chessFromFEN("6k1/5ppp/8/8/8/8/5PPP/3R2K1 b - -")
        if let m = ArcadeRules.cpuMove(mate, rng: &rng) {
            var s = mate
            ArcadeRules.apply(&s, m)
            let mated = ArcadeRules.legalMoves(s).contains { r in var u = s; ArcadeRules.apply(&u, r); return u.result == 0 }
            expect(!mated, "chess: sees mate in one coming")
        } else { expect(false, "chess: sees mate in one coming") }
        // Hex: one stone short of a full column.
        let hex = row(.hex, (0..<11).filter { $0 != 5 }.map { ($0 * 11 + 5, 1) } + [(0, 2), (20, 2)], turn: 1)
        var stopped = hex
        if let m = ArcadeRules.cpuMove(hex, rng: &rng) { ArcadeRules.apply(&stopped, m) }
        expect(!ArcadeRules.legalMoves(stopped).contains { r in var u = stopped; ArcadeRules.apply(&u, r); return u.result == 0 } || ArcadeRules.cpuMove(hex, rng: &rng)?.a == 60, "Hex: plugs the hole in a chain")
        // Go: a finished game ends instead of filling in its own territory.
        var go = ArcadeRules.new(.go, seed: 1)
        for r in 0..<9 { go.cells[r * 9 + 3] = 1; go.cells[r * 9 + 4] = 1; go.cells[r * 9 + 5] = 2 ; go.cells[r * 9 + 6] = 2 }
        go.turn = 1; go.aux[1] = 1; go.moves = 60
        expect(ArcadeRules.cpuMove(go, rng: &rng) != nil, "Go: answers a pass")
        var lengths: [Int] = []
        for seed in 0..<3 {
            var s = ArcadeRules.new(.go, seed: UInt64(seed)), n = 0
            while s.result == -1, n < 400, let m = ArcadeRules.cpuMove(s, rng: &rng) { ArcadeRules.apply(&s, m); n += 1 }
            lengths.append(n)
        }
        expect(lengths.allSatisfy { $0 < 200 }, "Go: two computers finish a game in \(lengths) moves")
    }

    // MARK: --bench

    static func bench() -> Never {
        func time(_ n: Int, _ f: () -> Void) -> Double {
            var t: [Double] = []
            for _ in 0..<n { let a = ProcessInfo.processInfo.systemUptime; f(); t.append(ProcessInfo.processInfo.systemUptime - a) }
            return t.sorted()[n / 2] * 1000
        }
        print("\(Par.cores) cores, GPU: \(MTLCreateSystemDefaultDevice()?.name ?? "none")")
        let room = MazeGenerator.makeRoom(name: "M", size: .large, seed: 12)
        let people = (1...8).map { SimRoom.Person(id: UInt32($0), pose: Pose(x: Float($0) * 2 - 9, y: 0, z: 0, yaw: 0, flags: 0), walk: .zero, name: "P", hasCat: false) }
        let sim = SimRoom(room, people: people)
        for n in [200, 2000, 20_000] {
            let start = swarm(n, in: room)
            var d = start
            Par.forceSerial = true
            let one = time(21) { DroneSim.tickCPU(&d, room: sim) }
            Par.forceSerial = false
            d = start
            let all = time(21) { DroneSim.tickCPU(&d, room: sim) }
            d = start
            let gpu = GPUSim.shared.map { g in time(21) { _ = g.tick(&d, room: sim) } }
            print(String(format: "host tick, %6d drones: one core %7.2f ms | all cores %7.2f ms (%.1f×) | GPU %@", n, one, all, one / all, gpu.map { String(format: "%7.2f ms (%.1f×)", $0, one / $0) } ?? "-"))
        }
        // CPU players thinking.
        let map = LaserMapGenerator.makeRoom(name: "L", info: LaserInfo(seed: 3, size: 30, teams: 4))
        let grid = NavGrid(room: map, clearance: 0.3, cell: 0.3)
        var bots = (0..<20).map { i in LaserBot(id: UInt32(i + 1), team: i % 4, skill: 2, role: .attack, pos: grid.nearestFree([Float(i % 5) * 4 - 8, Float(i / 5) * 5 - 8]).map(grid.center) ?? .zero, yaw: 0, rng: SplitMix64(seed: UInt64(i))) }
        let boxes = LaserMath.boxes(map)
        let bases = map.laserBases.enumerated().map { LaserBaseTarget(team: $0.offset, lo: $0.element.aabb.lo, hi: $0.element.aabb.hi, down: false) }
        func think(_ serial: Bool) -> Double {
            Par.forceSerial = serial
            var now = 0.0, sum = 0.0
            for _ in 0..<600 {
                now += 1.0 / 30
                let w = LaserWorld(grid: grid, boxes: boxes, half: SIMD2(15, 15), players: bots.map { LaserTarget(id: $0.id, team: $0.team, pos: SIMD3($0.pos.x, 0, $0.pos.y), yaw: $0.yaw) }, bases: bases, now: now, dt: 1 / 30)
                let a = ProcessInfo.processInfo.systemUptime
                let before = bots
                bots = Par.map(before.count) { i in var b = before[i]; _ = LaserBrain.step(&b, w); return b }
                sum += ProcessInfo.processInfo.systemUptime - a
            }
            Par.forceSerial = false
            return sum / 600 * 1000
        }
        let b1 = think(true), b2 = think(false)
        print(String(format: "20 CPU players thinking: one core %.3f ms | all cores %.3f ms (%.1f×)", b1, b2, b1 / b2))
        // Chess.
        var rng = SplitMix64(seed: 1)
        let kiwi = ArcadeRules.chessFromFEN("r3k2r/p1ppqpb1/bn2pnp1/3PN3/1p2P3/2N2Q1p/PPPBBPPP/R3K2R w KQkq -")
        Par.forceSerial = true
        let c1 = time(5) { _ = ArcadeRules.cpuMove(kiwi, rng: &rng) }
        Par.forceSerial = false
        let c2 = time(5) { _ = ArcadeRules.cpuMove(kiwi, rng: &rng) }
        print(String(format: "chess move: one core %.1f ms | all cores %.1f ms (%.1f×)", c1, c2, c1 / c2))
        // Drawing.
        RenderSettings.persist = false
        if let device = MTLCreateSystemDefaultDevice(), let r = Renderer(device: device), let tex = r.offscreen(2560, 1600) {
            for (name, drones) in [("living room", 0), ("living room with 3000 drones", 3000)] {
                let g = GameState()
                g.loadDemo()
                for d in swarm(drones, in: g.rooms[0]) { g.drones[d.id + 1000] = DroneState(id: d.id + 1000, owner: 1, pos: d.pos, now: 1e12) }
                g.aspect = 1.6
                _ = g.update(dt: 0, now: CACurrentMediaTime())
                r.game = g
                for (what, fx, dof, scale) in [("effects off", 0, 0, 1), ("ultra", 2, 0, 1), ("ultra + depth of field", 2, 0.7, 1), ("ultra + depth of field at 150%", 2, 0.7, 1.5)] as [(String, Int, Float, Float)] {
                    g.settings.effects = fx; g.settings.dofAmount = dof
                    var s: [Renderer.Stats] = []
                    for _ in 0..<40 { r.renderOffscreen(to: tex, scale: scale); s.append(r.stats.with { $0 }) }
                    func mid(_ k: KeyPath<Renderer.Stats, Double>) -> Double { s.suffix(30).map { $0[keyPath: k] }.sorted()[15] * 1000 }
                    print("2560×1600, \(name), \(what):" + String(format: " scene %.2f ms, encoding %.2f ms, GPU %.2f ms", mid(\.build), mid(\.encode), mid(\.gpu)))
                }
            }
        }
        exit(0)
    }
}

/// `--livetest`: the real window for half a minute, through every mode and quality setting. Prints the
/// frame rates it got and checks that nothing is drawn when nothing moves.
@MainActor
enum LiveTest {
    static func run() -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        RenderSettings.persist = false
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let g = GameState()
        g.loadDemo()
        g.settings = RenderSettings()
        g.settings.showFPS = true
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        w.title = "LazyRoom live test"
        w.contentView = NSHostingView(rootView: RoomScreen().environmentObject(g))
        w.center()
        w.level = .floating
        w.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)

        func set(_ fx: Int, _ dof: Float, _ scale: Float) { g.settings.effects = fx; g.settings.dofAmount = dof; g.settings.renderScale = scale }
        func demo(_ scene: String?) { g.loadDemo(); g.parkour = nil; if let scene { FeatureDemo.load(g, scene: scene) }; g.touchRoom(); g.wake() }
        let steps: [(String, Bool, () -> Void)] = [
            ("living room, effects off", true, { demo(nil); set(0, 0, 1) }),
            ("living room, ultra, automatic resolution", true, { set(2, 0, 0) }),
            ("… with depth of field", true, { set(2, 0.6, 0) }),
            ("parkour, ultra, automatic, depth of field", true, { demo("--parkour"); set(2, 0.4, 0) }),
            ("laser tag, ultra, automatic, depth of field", true, { demo("--laser"); set(2, 0.4, 0) }),
            ("laser tag, 200% resolution", true, { set(2, 0.4, 2) }),
            ("an empty room with nobody moving", false, {
                demo(nil); set(2, 0, 0)
                g.rooms[0].items.removeAll { $0.kind.spec.isEffect }; g.drones.removeAll(); g.propStates.removeAll(); g.cats.removeAll(); g.rooms[0].props = []
                for a in g.avatars.values { a.emote = .none; a.bubbleText = nil }
                g.touchRoom(); g.wake()
            }),
        ]
        var k = -1, since = CACurrentMediaTime(), frames = 0, bad = 0, hidden = false
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { _ in
            MainActor.assumeIsolated {
                let t = CACurrentMediaTime()
                if !w.occlusionState.contains(.visible) { hidden = true }
                if k >= 0, steps[k].1 { g.camYaw += 0.004; g.updateCamera(); g.wake() }
                guard k < 0 || t - since > 4.5 else { return }
                if k >= 0 {
                    let (name, moving, _) = steps[k]
                    let drawn = g.framesDrawn - frames
                    let fps = Double(drawn) / (t - since)
                    let ok = moving ? fps > 25 : fps < 12
                    if !ok, !hidden { bad += 1 }
                    print("\(hidden ? "– (window covered, nothing to measure)" : ok ? "✓" : "✗") \(name): \(Int(fps)) fps, \(g.gpuNote)")
                }
                k += 1
                if k == steps.count { print(bad == 0 ? "LIVETEST PASSED" : "LIVETEST FAILED"); exit(bad == 0 ? 0 : 1) }
                steps[k].2()
                since = t; frames = g.framesDrawn; hidden = false
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        app.run()
        exit(0)
    }
}

// MARK: - A housemate (or a host) who makes things up

extension FeatureTest {
    /// Each of these once crashed, froze or fooled somebody.
    static func madeUp() {
        // A laser map walled in so that hardly a cell is reachable.
        var pocket = LaserMapGenerator.makeRoom(name: "pocket", info: LaserInfo(seed: 1, size: 24, teams: 0))
        pocket.items = [(-2.35, 0, 0), (-2.35, 0, 1), (1.15, 0, 0), (1.15, 0, 1), (-0.6, -1.2, 0), (-0.6, 1.2, 0)].map { (x: Float, z: Float, rot: Int) in
            RoomItem(id: randomID(), kind: .poolTable, x: x, z: z, rot: rot, color: RGB(hex: 0))
        }
        for teams in [0, 2, 3, 4] {
            var c = LaserConfig(); c.teams = teams
            let s = LaserMapGenerator.spawns(pocket.sanitized(), config: c, grid: NavGrid(room: pocket, clearance: 0.3, cell: 0.3))
            expect(s.count == max(teams, 1) && s.allSatisfy { !$0.isEmpty }, "a walled-in laser map still has somewhere to start (\(teams) teams)")
        }
        // Records, positions and game states nobody could have.
        var p = Room.parkourRoom(name: "p", info: ParkourInfo(seed: 1, level: 1, ramp: false))
        p.records = [MazeRecord(name: "x", seconds: 1e300, race: false)]
        expect(p.formatRecord(1e300) == "100000 m" && p.formatRecord(.nan) == "0 m" && p.sanitized().records[0].seconds <= kMaxRecordValue, "an impossible record is only a big number")
        var far = Room.livingRoom()
        if case let .itemUpserted(_, it)? = ServerMsg.itemUpserted(room: far.id, item: RoomItem(id: 5, kind: .fridge, x: 1e30, z: -1e30, rot: 0, color: RGB(hex: 0))).sanitized() {
            far.items.append(it)
            _ = NavGrid(room: far)
            expect(abs(it.x) <= 60 && abs(it.z) <= 60, "furniture can't be a light-year away")
        }
        for k in ArcadeKind.allCases {
            var s = ArcadeRules.new(k, seed: 1)
            for i in s.cells.indices { s.cells[i] = -1 }
            expect(s.sanitized()?.cells.allSatisfy { $0 >= 0 } ?? true, "\(k.label): no negative pieces")
        }
        var both = LaserMapGenerator.makeRoom(name: "b", info: LaserInfo(seed: 1, size: 24, teams: 2))
        both.maze = MazeGenerator.makeRoom(name: "m", size: .small).maze
        both.arena = ArenaInfo(seed: 1, size: 18)
        let one = both.sanitized()
        expect(one.laser != nil && one.maze == nil && one.arena == nil, "a room is one kind of challenge")
        // Names that only look different.
        for (a, b) in [("Alex", "alex "), ("Alex", "ALEX\u{3164}"), ("Alex", "Álex"), ("Alex", "Аlех"), ("Alex", "A\u{2800}lex"), ("Alex", "AIex"), ("Alex", "A1ex")] {
            expect(a.lookalikeKey == b.lookalikeKey, "\"\(b)\" looks like \"\(a)\"")
        }
        expect("Alex".lookalikeKey != "Alexa".lookalikeKey && "😀".lookalikeKey != "🧔".lookalikeKey && !"李".lookalikeKey.isEmpty, "and different names stay different")
    }

    /// The same, against a real host with a real housemate.
    static func madeUpNetwork(_ A: GameState, _ B: GameState) {
        let both = [A, B]
        guard let sv = A.server else { return }
        let mine = B.profile.name
        var fake = B.profile; fake.name = A.profile.name
        B.saveProfile(fake)
        expect(wait(both, 2) { A.peers[B.myID]?.profile.name == "\(A.profile.name) (2)" }, "taking someone's name gets you a number: \(A.peers[B.myID]?.profile.name ?? "?")")
        fake.name = mine
        B.saveProfile(fake)
        expect(wait(both, 2) { A.peers[B.myID]?.profile.name == mine }, "and your own name is yours")

        // Ids from another room.
        guard let den = A.rooms.first(where: { $0.items.contains { $0.kind == .poolTable } }), let table = den.items.first(where: { $0.kind == .poolTable }),
              let other = A.rooms.first(where: { $0.id != den.id && !$0.isChallenge }) else { expect(false, "there's a pool table"); return }
        A.switchRoom(den.id); B.switchRoom(other.id)
        wait(both, 2) { A.currentRoomID == den.id && B.currentRoomID == other.id }
        A.client?.send(.poolJoin(item: table.id))
        expect(wait(both, 2) { B.poolInfos[table.id]?.players.contains(A.myID) == true }, "someone's playing pool")
        B.client?.send(.removeItem(room: other.id, item: table.id))
        wait(both, 0.5) { false }
        var copy = table; copy.x = 0; copy.z = 0
        B.client?.send(.upsertItem(room: other.id, item: copy))
        B.client?.send(.poolJoin(item: table.id))
        wait(both, 0.6) { false }
        expect(sv.queue.sync { sv.poolRooms[table.id] == den.id && sv.poolGames[table.id] != nil && sv.itemRoom(table.id) != nil && !sv.deletedItems.contains(table.id) }, "nobody can end or steal it from another room")
        expect(B.rooms.first { $0.id == other.id }?.items.contains { $0.id == table.id } == false, "or bring a copy of the table")
        var clone = den; clone.id = randomID(); clone.name = "Clone"; clone.records = [MazeRecord(name: "me", seconds: 1, race: false)]
        B.client?.send(.createRoom(clone))
        expect(wait(both, 3) { A.rooms.contains { $0.id == clone.id } }, "a copied room arrives")
        let got = A.rooms.first { $0.id == clone.id }!
        expect(Set(got.items.map(\.id)).isDisjoint(with: den.items.map(\.id)) && got.records.isEmpty, "with its own furniture and no records")
        B.client?.send(.soloRun(room: other.id, running: true))
        wait(both, 0.5) { false }
        expect(sv.queue.sync { sv.soloRunners[other.id]?.isEmpty != false }, "a room without a course can't be locked by \"running\" it")

        // The walled-in laser map, for real: the host has to survive it.
        var pocket = LaserMapGenerator.makeRoom(name: "pocket", info: LaserInfo(seed: 1, size: 24, teams: 0))
        pocket.items = [(-2.35, 0, 0), (-2.35, 0, 1), (1.15, 0, 0), (1.15, 0, 1), (-0.6, -1.2, 0), (-0.6, 1.2, 0)].map { (x: Float, z: Float, rot: Int) in
            RoomItem(id: randomID(), kind: .poolTable, x: x, z: z, rot: rot, color: RGB(hex: 0))
        }
        B.client?.send(.createRoom(pocket))
        B.client?.send(.joinRoom(pocket.id))
        wait(both, 2) { B.currentRoomID == pocket.id }
        var c = LaserConfig(); c.teams = 0; c.solo = 8
        B.client?.send(.laserStart(pocket.id, c)); B.client?.send(.laserGo(pocket.id))
        expect(wait(both, 6) { B.laserMatches[pocket.id]?.match.phase == .running }, "and the host plays on in a walled-in arena")
        B.leaveLaser()
        B.switchRoom(den.id)
        wait(both, 2) { B.currentRoomID == den.id }
        for r in [pocket.id, clone.id] { B.client?.send(.deleteRoom(r)) }
        wait(both, 3) { !A.rooms.contains { $0.id == pocket.id || $0.id == clone.id } }
        A.client?.send(.poolLeave(item: table.id))
        A.switchRoom(other.id); B.switchRoom(other.id)
        wait(both, 2) { A.currentRoomID == other.id && B.currentRoomID == other.id }
    }

    /// Joining a house must not cost you your own rooms.
    static func backups() {
        guard let path = ProcessInfo.processInfo.environment["LAZYROOM_WORLD"], !path.isEmpty else { return }
        WorldStore.save([Room.blank(name: "Mine")]); WorldStore.flush()
        for n in 0..<3 {
            WorldStore.houseEntered()
            WorldStore.save([Room.blank(name: "Theirs \(n)")]); WorldStore.save([Room.blank(name: "Theirs, later")]); WorldStore.flush()
            Thread.sleep(forTimeInterval: 1.1)
        }
        let files = ((try? FileManager.default.contentsOfDirectory(at: WorldStore.backupFolder, includingPropertiesForKeys: nil)) ?? []).sorted { $0.path < $1.path }
        let names = files.compactMap { (try? Data(contentsOf: $0)).flatMap { try? JSONDecoder().decode([Room].self, from: $0) }?.first?.name }
        for n in 0..<40 { try? Data("[\(n)]".utf8).write(to: WorldStore.backupFolder.appendingPathComponent("rooms 2001-01-01 00.00.\(String(format: "%02d", n)).json")) }
        WorldStore.houseEntered(); WorldStore.save([Room.blank(name: "Again")]); WorldStore.flush()
        let kept = ((try? FileManager.default.contentsOfDirectory(atPath: WorldStore.backupFolder.path)) ?? []).count
        expect(kept == WorldStore.backupsKept, "and only the newest \(WorldStore.backupsKept) copies are kept (\(kept))")
        for u in [URL(fileURLWithPath: path), WorldStore.backupURL, WorldStore.backupFolder] { try? FileManager.default.removeItem(at: u) }     // the next test starts from nothing
        expect(names.contains("Mine"), "your rooms are set aside before a visit replaces them: \(names)")
    }
}
