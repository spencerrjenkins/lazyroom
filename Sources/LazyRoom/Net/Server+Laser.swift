import Foundation
import simd

let kLaserCountdownSeconds: Double = 3.5

struct LaserHostState {
    var match: LaserMatch
    var phaseEnd: Double
    var token: Int
    var grid: NavGrid
    var boxes: [Box]
    var half: SIMD2<Float>
    var bots: [LaserBot] = []
    var botInfo: [UInt32: PeerInfo] = [:]
    var downUntil: [UInt32: Double] = [:]
    var baseDownUntil: [Int: Double] = [:]
    var lastShot: [UInt32: Double] = [:]
    /// Where people were over the last quarter second: you aim at what your screen shows, which is
    /// a moment behind what the host knows.
    var trail: [UInt32: [(t: Double, pose: Pose)]] = [:]
    var baseBoxes: [LaserBaseTarget] = []
    var dirty = false
    var lastSent: Double = 0
    var skipped = Set<UInt32>()     // who's done reading the results
}

/// Someone on a parkour run, as far as the host has seen.
struct ParkourRun {
    var room: UInt32
    var started: Double
    var best: Float = 0
}

extension RoomServer {
    // MARK: Laser tag: before the match

    var laserActive: Bool { lasers.values.contains { $0.match.phase == .running || $0.match.phase == .countdown } }

    func laserStart(_ c: Client, _ rid: UInt32, _ raw: LaserConfig) {
        guard c.info!.roomID == rid, let ri = rooms.firstIndex(where: { $0.id == rid }), rooms[ri].laser != nil else { return }
        if let st = lasers[rid] {
            guard st.match.phase == .done else { send(.notice("There's already a match in here. Join it!"), to: c); return }
            cancelLaser(rid)
        }
        let config = raw.sanitized()
        // The map has to have this many bases, and fit this many people.
        if rooms[ri].laser!.teams != config.teams || rooms[ri].laser!.size != LaserMapGenerator.size(for: config) { newLaserMap(ri, for: config) }
        lasers[rid] = freshLaser(rooms[ri], config, organizer: c, players: [LaserPlayer(id: c.id, name: c.info!.profile.name, team: config.teams == 0 ? -1 : 0)])
        broadcastLaser(rid)
        scheduleLaser(rid)
    }

    /// A match that hasn't begun, in a room whose map fits it.
    private func freshLaser(_ room: Room, _ config: LaserConfig, organizer: Client, players: [LaserPlayer]) -> LaserHostState {
        laserToken += 1
        var st = LaserHostState(
            match: LaserMatch(phase: .lobby, organizer: organizer.id, organizerName: organizer.info!.profile.name, config: config,
                              bases: [], teamScores: [Int](repeating: 0, count: config.teams), remaining: kLaserLobbySeconds),
            phaseEnd: now + kLaserLobbySeconds, token: laserToken,
            grid: NavGrid(room: room, clearance: 0.3, cell: 0.3), boxes: LaserMath.boxes(room), half: SIMD2(room.width / 2, room.depth / 2))
        for (t, b) in room.laserBases.enumerated() where t < config.teams {
            st.match.bases.append(LaserBaseState(team: t, item: b.id, hitsBy: [Int](repeating: 0, count: config.teams)))
            st.baseBoxes.append(LaserBaseTarget(team: t, lo: b.aabb.lo, hi: b.aabb.hi, down: false))
        }
        st.match.players = players
        return st
    }

    /// Over, for everyone. Only whoever organized it can do that to the others; if they leave, it's the next person's call.
    func laserEnd(_ c: Client, _ rid: UInt32) {
        guard c.info?.roomID == rid, let st = lasers[rid], st.match.organizer == c.id, st.match.player(c.id) != nil else { return }
        switch st.match.phase {
        case .running:
            finishLaser(rid, verdict: "\(c.info!.profile.name) ended the match early.")
        case .lobby, .countdown:
            sendRoomMessage(rid, .notice("🔫 \(c.info!.profile.name) called off the match."))
            cancelLaser(rid)
        case .done:
            break
        }
    }

    /// Straight back to 3-2-1 with the same people, teams and map. Mid-match that's up to the organizer;
    /// from the results, anyone who played can ask for another.
    func laserRestart(_ c: Client, _ rid: UInt32) {
        guard c.info?.roomID == rid, let st = lasers[rid], let room = room(rid), st.match.player(c.id) != nil,
              st.match.phase == .done || (st.match.organizer == c.id && st.match.phase != .lobby) else { return }
        let people = st.match.players.filter { !$0.cpu && clients[$0.id]?.info?.roomID == rid }
            .map { LaserPlayer(id: $0.id, name: $0.name, team: $0.team) }
        let again = st.match.phase == .done
        cancelLaser(rid)
        let fresh = freshLaser(room, st.match.config, organizer: c, players: people)
        lasers[rid] = fresh
        sendRoomMessage(rid, .notice(again ? "🔫 \(c.info!.profile.name) wants another round!" : "🔫 \(c.info!.profile.name) restarted the match."))
        advanceLaser(rid, token: fresh.token)
    }

    func newLaserMap(_ ri: Int, for config: LaserConfig) {
        let old = rooms[ri]
        var fresh = LaserMapGenerator.makeRoom(id: old.id, name: old.name, info: LaserInfo(
            seed: randomID(), size: LaserMapGenerator.size(for: config), teams: config.teams))
        fresh.wallColor = old.wallColor
        fresh.floorColor = old.floorColor
        fresh.records = old.records      // scores, unlike maze times, don't depend on the map
        replaceRoom(ri, with: fresh)
    }

    func laserNewMap(_ c: Client, _ rid: UInt32) {
        guard c.info!.roomID == rid, let ri = rooms.firstIndex(where: { $0.id == rid }), let l = rooms[ri].laser else { return }
        if let st = lasers[rid] {
            guard st.match.phase == .done else { return }
            cancelLaser(rid)
        }
        var config = LaserConfig(teams: l.teams)
        if l.size > 24 { config.perTeam = LaserConfig.maxPerTeam(l.teams); config.solo = kLaserMaxPlayers } else { config.perTeam = 1; config.solo = 2 }
        newLaserMap(ri, for: config)
    }

    /// The team a newcomer goes to: the one they asked for if it has room, else the smallest.
    /// `humans` only counts people (in the lobby, CPU players don't exist yet).
    private func openTeam(_ m: LaserMatch, wanted: Int?, excluding id: UInt32) -> Int? {
        let others = m.players.filter { $0.id != id && !$0.cpu }
        if m.config.teams == 0 { return others.count < m.config.solo ? -1 : nil }
        let size = (0..<m.config.teams).map { t in others.filter { $0.team == t }.count }
        if let w = wanted, size.indices.contains(w), size[w] < m.config.perTeam { return w }
        guard let t = size.indices.min(by: { size[$0] < size[$1] }), size[t] < m.config.perTeam else { return nil }
        return t
    }

    func laserJoin(_ c: Client, _ rid: UInt32, _ wanted: Int?) {
        guard let st = lasers[rid], let ri = rooms.firstIndex(where: { $0.id == rid }), st.match.phase != .done else { return }
        let already = st.match.player(c.id) != nil
        if already && st.match.phase != .lobby { return }        // no changing sides mid-match
        guard let team = openTeam(st.match, wanted: wanted, excluding: c.id) else {
            send(.notice("That match is full. Watch from the sidelines, or start the next one."), to: c)
            return
        }
        if c.info!.roomID != rid { move(c, to: ri) }             // invited from another room: come on over
        guard var s = lasers[rid] else { return }
        let me = LaserPlayer(id: c.id, name: c.info!.profile.name, team: team)
        if s.match.phase == .lobby {
            s.match.players.removeAll { $0.id == c.id }
            s.match.players.append(me)
            lasers[rid] = s
        } else {
            // Mid-match: a CPU player on that side makes way.
            if let k = s.match.players.firstIndex(where: { $0.cpu && $0.team == team }) {
                let bot = s.match.players[k].id
                s.match.players[k] = me
                lasers[rid] = s
                removeBot(bot, rid)
            } else {
                s.match.players.append(me)
                lasers[rid] = s
            }
            placeLaserPlayer(c, rid)
        }
        broadcastLaser(rid)
    }

    private func placeLaserPlayer(_ c: Client, _ rid: UInt32) {
        guard let st = lasers[rid], let room = room(rid), let p = st.match.player(c.id) else { return }
        let spots = LaserMapGenerator.spawns(room, config: st.match.config, grid: st.grid)
        let mine = spots[max(p.team, 0)]
        let taken = st.match.players.filter { $0.team == p.team }.firstIndex { $0.id == c.id } ?? 0
        let pose = mine[taken % mine.count]
        c.info!.pose = pose
        c.lastPoseTime = 0
        c.dirty = true
        scheduleFlush()
        send(.laserSpawn(room: rid, pose: pose), to: c)
    }

    // MARK: Phases: lobby → countdown → running → done → (gone)

    func scheduleLaser(_ rid: UInt32) {
        guard let st = lasers[rid] else { return }
        let token = st.token
        queue.asyncAfter(deadline: .now() + max(0, st.phaseEnd - now)) { [weak self] in self?.advanceLaser(rid, token: token) }
    }

    func advanceLaser(_ rid: UInt32, token: Int) {
        guard var st = lasers[rid], st.token == token, let room = room(rid) else { return }   // a stale timer
        laserToken += 1
        st.token = laserToken
        switch st.match.phase {
        case .lobby:
            balance(&st.match)
            lasers[rid] = st
            if st.match.config.fill { addBots(rid, room) }
            guard sides(lasers[rid]!.match) >= 2 else {
                sendRoomMessage(rid, .notice("Laser tag needs someone to shoot at: turn on CPU players, or get more people in."))
                cancelLaser(rid)
                return
            }
            st = lasers[rid]!
            st.match.phase = .countdown
            st.phaseEnd = now + kLaserCountdownSeconds
            lasers[rid] = st
            for p in st.match.players where !p.cpu { if let c = clients[p.id] { placeLaserPlayer(c, rid) } }
            broadcastLaser(rid)
            scheduleLaser(rid)
            schedulePhysics()
        case .countdown:
            st.match.phase = .running
            st.phaseEnd = now + kLaserMatchSeconds
            lasers[rid] = st
            broadcastLaser(rid)
            scheduleLaser(rid)
        case .running:
            lasers[rid] = st
            finishLaser(rid, verdict: "")
        case .done:
            cancelLaser(rid)
        }
    }

    /// How many sides there are that can still shoot at each other.
    private func sides(_ m: LaserMatch) -> Int {
        m.config.teams == 0 ? m.players.count : Set(m.players.map(\.team)).count
    }

    /// Without CPU players to even things out, people get moved so that no team is more than one ahead.
    private func balance(_ m: inout LaserMatch) {
        guard m.config.teams > 0, !m.config.fill else { return }
        while true {
            let size = (0..<m.config.teams).map { t in m.players.filter { $0.team == t }.count }
            let big = size.indices.max { size[$0] < size[$1] }!, small = size.indices.min { size[$0] < size[$1] }!
            guard size[big] - size[small] > 1, let k = m.players.lastIndex(where: { $0.team == big }) else { return }
            m.players[k].team = small
        }
    }

    private func addBots(_ rid: UInt32, _ room: Room) {
        guard let st = lasers[rid] else { return }
        let c = st.match.config
        let spots = LaserMapGenerator.spawns(room, config: c, grid: st.grid)
        for t in 0..<max(c.teams, 1) {
            let team = c.teams == 0 ? -1 : t
            let want = c.teams == 0 ? c.solo : c.perTeam
            var have = st.match.players.filter { $0.team == team }.count
            while have < want { addBot(rid, team: team, at: spots[t][have % spots[t].count]); have += 1 }
        }
    }

    private func addBot(_ rid: UInt32, team: Int, at pose: Pose) {
        guard var st = lasers[rid] else { return }
        let id = nextBotID
        nextBotID = nextBotID == .max ? kFirstBotID : nextBotID + 1
        let used = Set(st.match.players.map(\.name))
        var n = Int.random(in: 0..<LaserBrain.names.count, using: &hostRNG)
        for _ in LaserBrain.names where used.contains(LaserBrain.names[n % LaserBrain.names.count]) { n += 1 }
        let profile = LaserBrain.profile(n, team: team)
        let mates = st.bots.filter { $0.team == team }.count
        let role: LaserBot.Role = team < 0 ? .roam : mates % 4 == 3 ? .defend : mates % 2 == 0 ? .attack : .roam
        st.bots.append(LaserBot(id: id, team: team, skill: st.match.config.skill, role: role, pos: SIMD2(pose.x, pose.z), yaw: pose.yaw,
                                rng: SplitMix64(seed: hostRNG.next())))
        st.match.players.append(LaserPlayer(id: id, name: profile.name, team: team, cpu: true))
        let info = PeerInfo(id: id, profile: profile, roomID: rid, pose: pose, bot: true)
        st.botInfo[id] = info
        lasers[rid] = st
        broadcast(.peerUpserted(info))
    }

    private func removeBot(_ id: UInt32, _ rid: UInt32) {
        lasers[rid]?.bots.removeAll { $0.id == id }
        lasers[rid]?.downUntil[id] = nil
        if lasers[rid]?.botInfo.removeValue(forKey: id) != nil { broadcast(.peerLeft(id)) }
    }

    func finishLaser(_ rid: UInt32, verdict: String, winners: [Int]? = nil) {
        guard var st = lasers[rid], st.match.phase == .running else { return }
        laserToken += 1
        st.token = laserToken
        st.match.phase = .done
        st.phaseEnd = now + kLaserResultsSeconds
        if let w = winners {
            st.match.winners = w
        } else {
            let scores = st.match.config.teams == 0 ? st.match.players.map(\.score) : st.match.teamScores
            let top = scores.max() ?? 0
            st.match.winners = scores.indices.filter { scores[$0] == top }
        }
        st.match.verdict = verdict
        st.downUntil = [:]
        st.baseDownUntil = [:]
        for i in st.bots.indices { st.bots[i].walking = false; st.bots[i].sprinting = false }
        lasers[rid] = st
        if let ri = rooms.firstIndex(where: { $0.id == rid }) {
            let people = st.match.players.filter { !$0.cpu && $0.score > 0 }
            for p in people { rooms[ri].addRecord(MazeRecord(name: p.name, seconds: Double(p.score), race: true)) }
            if !people.isEmpty { broadcast(.mazeRecords(room: rid, records: rooms[ri].records)) }
        }
        sendRoom(rid, Wire.snapshotFrame(st.bots.map { ($0.id, $0.pose) }))
        broadcastLaser(rid)
        scheduleLaser(rid)
    }

    func cancelLaser(_ rid: UInt32) {
        guard let st = lasers.removeValue(forKey: rid) else { return }
        for id in st.botInfo.keys { broadcast(.peerLeft(id)) }
        broadcast(.laserMatch(room: rid, match: nil))
    }

    func leaveLasers(_ id: UInt32) {
        for rid in Array(lasers.keys) where lasers[rid]?.match.player(id) != nil { leaveLaser(id, rid) }
    }

    func leaveLaser(_ id: UInt32, _ rid: UInt32) {
        guard var st = lasers[rid], let gone = st.match.player(id) else { return }
        if st.match.phase == .done { return }                    // they keep their line in the results
        st.match.players.removeAll { $0.id == id }
        st.trail[id] = nil                                       // (not downUntil: leaving and rejoining doesn't fix a blaster)
        let people = st.match.players.filter { !$0.cpu }
        guard let first = people.first else { lasers[rid] = st; cancelLaser(rid); return }   // nobody's playing any more
        if st.match.organizer == id { st.match.organizer = first.id; st.match.organizerName = first.name }
        lasers[rid] = st
        if st.match.phase != .lobby {
            if st.match.config.fill, let room = room(rid) {
                let spots = LaserMapGenerator.spawns(room, config: st.match.config, grid: st.grid)[max(gone.team, 0)]
                addBot(rid, team: gone.team, at: spots.randomElement(using: &hostRNG) ?? Pose())
            } else if sides(st.match) < 2 {
                if st.match.phase == .running { finishLaser(rid, verdict: "Nobody left to play against.") } else { cancelLaser(rid) }
                return
            }
        }
        broadcastLaser(rid)
    }

    // MARK: State for the players

    func laserSnapshot(_ rid: UInt32) -> LaserMatch? {
        guard let st = lasers[rid] else { return nil }
        let t = now
        var m = st.match
        m.remaining = max(0, st.phaseEnd - t)
        for i in m.players.indices { m.players[i].downFor = max(0, (st.downUntil[m.players[i].id] ?? 0) - t) }
        for i in m.bases.indices { m.bases[i].downFor = max(0, (st.baseDownUntil[m.bases[i].team] ?? 0) - t) }
        return m
    }

    /// Who's playing and what phase it is: the whole house. Scores: only the room (see tickLasers).
    func broadcastLaser(_ rid: UInt32) {
        lasers[rid]?.dirty = false
        lasers[rid]?.lastSent = now
        broadcast(.laserMatch(room: rid, match: laserSnapshot(rid)))
    }

    func sendRoomMessage(_ rid: UInt32, _ m: ServerMsg) {
        if let f = Wire.json(m) { sendRoom(rid, f) }
    }

    // MARK: Shooting

    func laserMoved(_ c: Client, _ pose: Pose) {
        guard let rid = c.info?.roomID, lasers[rid]?.match.phase == .running, lasers[rid]?.match.player(c.id) != nil else { return }
        let t = now
        lasers[rid]!.trail[c.id, default: []].append((t, pose))
        if lasers[rid]!.trail[c.id]!.count > 24 { lasers[rid]!.trail[c.id]!.removeFirst(8) }
    }

    /// Everyone who can be hit, where they were `ago` seconds back.
    private func targets(_ st: LaserHostState, at t: Double, ago: Double) -> [LaserTarget] {
        st.match.players.compactMap { p in
            let pose: Pose
            if p.cpu {
                let trail = st.trail[p.id] ?? []
                guard let now = st.bots.first(where: { $0.id == p.id })?.pose else { return nil }
                pose = ago > 0 ? trail.last { $0.t <= t - ago }?.pose ?? now : now
            } else {
                guard let now = clients[p.id]?.info?.pose else { return nil }
                pose = ago > 0 ? (st.trail[p.id] ?? []).last { $0.t <= t - ago }?.pose ?? now : now
            }
            return LaserTarget(id: p.id, team: p.team, pos: SIMD3(pose.x, pose.y, pose.z), yaw: pose.yaw, crouching: pose.crouching,
                               down: (st.downUntil[p.id] ?? 0) > t)
        }
    }

    private func bases(_ st: LaserHostState, at t: Double) -> [LaserBaseTarget] {
        st.baseBoxes.map { var b = $0; b.down = (st.baseDownUntil[b.team] ?? 0) > t; return b }
    }

    func laserFire(_ c: Client, _ rid: UInt32, _ origin: SIMD3<Float>, _ dir: SIMD3<Float>) {
        guard let info = c.info, info.roomID == rid, let st = lasers[rid], st.match.phase == .running, let me = st.match.player(c.id) else { return }
        let t = now
        // (A little lenient on the rate: messages bunch up on Wi-Fi.)
        guard (st.downUntil[c.id] ?? 0) <= t, t - (st.lastShot[c.id] ?? 0) >= kLaserCooldown * 0.75 else { return }
        guard dir.x.isFinite, dir.y.isFinite, dir.z.isFinite, simd_length(dir) > 1e-3 else { return }
        let chest = SIMD3(info.pose.x, info.pose.y + (info.pose.crouching ? 0.7 : kLaserGunHeight), info.pose.z)
        var o = origin
        // It has to start at your own face, and not on the far side of a wall.
        if !(o.x.isFinite && o.y.isFinite && o.z.isFinite) || simd_distance(o, chest) > 1.3 || !LaserMath.clear(chest, o, st.boxes) { o = chest }
        lasers[rid]!.lastShot[c.id] = t
        let d = simd_normalize(dir)
        let hit = LaserMath.cast(o, d, shooter: c.id, team: me.team, half: st.half, boxes: st.boxes,
                                 players: targets(st, at: t, ago: 0.12), bases: bases(st, at: t))
        score(rid, shooter: c.id, from: o, dir: d, hit)
    }

    /// Applies what a beam hit. A player or base that's already down stops the beam, but is worth nothing.
    func score(_ rid: UInt32, shooter: UInt32, from o: SIMD3<Float>, dir d: SIMD3<Float>, _ hit: LaserMath.Result) {
        guard var st = lasers[rid], let s = st.match.players.firstIndex(where: { $0.id == shooter }) else { return }
        let t = now
        let team = st.match.players[s].team
        var shot = LaserShot(shooter: shooter, from: o, to: o + d * hit.t, player: hit.player, part: hit.part, base: hit.base)
        var won = false
        if hit.player != 0, let k = st.match.players.firstIndex(where: { $0.id == hit.player }), (st.downUntil[hit.player] ?? 0) <= t {
            shot.points = hit.part.points
            st.match.players[s].tags += 1
            st.match.players[k].tagged += 1
            st.downUntil[hit.player] = t + kLaserPlayerDown
        } else if hit.base >= 0, team >= 0, hit.base != team, (st.baseDownUntil[hit.base] ?? 0) <= t,
                  let b = st.match.bases.firstIndex(where: { $0.team == hit.base }) {
            shot.points = kLaserBasePoints
            st.match.bases[b].hitsBy[team] += 1
            st.baseDownUntil[hit.base] = t + kLaserBaseDown
            won = st.match.bases[b].hitsBy[team] >= kLaserBaseHitsToWin
        }
        if shot.points > 0 {
            st.match.players[s].score += shot.points
            if team >= 0 { st.match.teamScores[team] += shot.points }
            st.dirty = true
        }
        lasers[rid] = st
        sendRoomMessage(rid, .laserShot(room: rid, shot: shot))
        if won {
            finishLaser(rid, verdict: "\(LaserTeam.names[team]) hit \(LaserTeam.names[hit.base])'s base \(kLaserBaseHitsToWin) times!", winners: [team])
        }
    }

    func tickLasers() {
        for rid in Array(lasers.keys) {
            guard var st = lasers[rid], st.match.phase == .running else { continue }
            let t = now
            if !st.bots.isEmpty {
                // Freeze the world, let every CPU player think at once, then play their turns in order.
                let world = LaserWorld(grid: st.grid, boxes: st.boxes, half: st.half, players: targets(st, at: t, ago: 0),
                                       bases: bases(st, at: t), now: t, dt: Float(Self.tickSeconds))
                let before = st.bots
                let moves = Par.map(before.count) { i -> (LaserBot, (origin: SIMD3<Float>, dir: SIMD3<Float>)?) in
                    var b = before[i]
                    let shot = LaserBrain.step(&b, world)
                    return (b, shot)
                }
                var moved: [(UInt32, Pose)] = []
                for (i, m) in moves.enumerated() {
                    st.bots[i] = m.0
                    let pose = m.0.pose
                    st.botInfo[m.0.id]?.pose = pose
                    st.trail[m.0.id, default: []].append((t, pose))
                    if st.trail[m.0.id]!.count > 24 { st.trail[m.0.id]!.removeFirst(8) }
                    if pose != before[i].pose { moved.append((m.0.id, pose)) }
                }
                lasers[rid] = st
                if !moved.isEmpty { sendRoom(rid, Wire.snapshotFrame(moved)) }
                for (b, shot) in moves {
                    guard let s = shot, let now = lasers[rid], now.match.phase == .running, (now.downUntil[b.id] ?? 0) <= t else { continue }
                    let hit = LaserMath.cast(s.origin, s.dir, shooter: b.id, team: b.team, half: now.half, boxes: now.boxes,
                                             players: targets(now, at: t, ago: 0), bases: bases(now, at: t))
                    score(rid, shooter: b.id, from: s.origin, dir: s.dir, hit)
                }
            }
            // Scores go to the room at most five times a second, however much is being hit.
            if let now = lasers[rid], now.dirty, t - now.lastSent > 0.2 {
                lasers[rid]!.dirty = false
                lasers[rid]!.lastSent = t
                sendRoomMessage(rid, .laserMatch(room: rid, match: laserSnapshot(rid)))
            }
        }
    }

    // MARK: Parkour

    func startParkour(_ c: Client, _ rid: UInt32) {
        guard c.info!.roomID == rid, room(rid)?.parkour != nil else { return }
        endParkour(c.id)
        parkourRuns[c.id] = ParkourRun(room: rid, started: now)
    }

    /// The host sees everyone's position anyway, so it knows how far they can have got.
    func trackParkour(_ c: Client, _ p: Pose) {
        guard var run = parkourRuns[c.id], c.info?.roomID == run.room else { return }
        let possible = Float(now - run.started) * kSprintSpeed * 1.15 + 8
        run.best = max(run.best, min(-p.z, possible))
        parkourRuns[c.id] = run
    }

    /// - meters: where they last stood, which is less than how far they fell.
    func endParkour(_ id: UInt32, meters: Float? = nil) {
        guard let run = parkourRuns.removeValue(forKey: id), let c = clients[id], let name = c.info?.profile.name,
              let ri = rooms.firstIndex(where: { $0.id == run.room }) else { return }
        let m = min(run.best, meters.map { $0.isFinite ? $0 : 0 } ?? run.best)
        guard m >= 10 else { return }
        addRecord(ri, MazeRecord(name: name, seconds: Double(m.rounded(.down)), race: false))
    }

    func regenParkour(_ c: Client, _ rid: UInt32, _ info: ParkourInfo) {
        guard c.info!.roomID == rid, let ri = rooms.firstIndex(where: { $0.id == rid }), let old = rooms[ri].parkour else { return }
        if parkourRuns.contains(where: { $0.value.room == rid && $0.key != c.id && $0.value.best > 8 }) {
            send(.notice("Someone's in the middle of a run. Wait until they fall off (it won't be long)."), to: c)
            return
        }
        for (id, r) in parkourRuns where r.room == rid { endParkour(id) }
        let fresh = info.sanitized()
        guard fresh != old else { return }
        // Distances on an easier course don't compare: the list starts over with the difficulty.
        if fresh.level != old.level || fresh.ramp != old.ramp { rooms[ri].records = [] }
        rooms[ri].parkour = fresh
        replaceRoom(ri, with: rooms[ri])
    }
}
