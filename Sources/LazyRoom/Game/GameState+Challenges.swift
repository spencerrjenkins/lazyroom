import AppKit
import simd

// MARK: - Parkour

/// My own run on the endless course. Other people's runs are just their avatars.
final class ParkourPlay {
    let course: ParkourCourse
    var body: ParkourBody
    var running = false
    var lives = kParkourLives
    var checkpoint = 0               // stage index I come back to
    var best: Float = 0              // meters, this run
    var crumbled: [Int: Double] = [:]   // stage → when I stepped on it

    init(_ info: ParkourInfo, at p: SIMD3<Float>) {
        course = ParkourCourse(info)
        body = ParkourBody(pos: p)
    }

    static let crumbleAfter: Double = 0.75
    static let crumbleBack: Double = 4.5

    func gone(_ stage: Int, _ now: Double) -> Bool {
        guard let t = crumbled[stage] else { return false }
        return now - t > Self.crumbleAfter
    }
}

/// What the parkour HUD shows. Published only when a number on it changes.
struct ParkourHUDState: Equatable {
    var meters = 0
    var lives = kParkourLives
    var running = false
    var stage = 0
    var difficulty = 0               // percent of "unreasonable" right here
    var last: Int?                   // how the previous run ended
}

// MARK: - Laser tag

/// A match as last heard from the host, with the local time it arrived (on `raceClock()`).
struct LaserMatchInfo: Equatable {
    var match: LaserMatch
    var received: Double
    func remaining(_ now: Double) -> Double { max(0, match.remaining - (now - received)) }
    func down(_ p: LaserPlayer, _ now: Double) -> Double { max(0, p.downFor - (now - received)) }
    func down(_ b: LaserBaseState, _ now: Double) -> Double { max(0, b.downFor - (now - received)) }
}

struct LaserBeam {
    var from: SIMD3<Float>
    var to: SIMD3<Float>
    var color: RGB
    var start: Double
    static let life: Double = 0.16
}

struct LaserPopup: Equatable, Identifiable {
    let id = UUID()
    var text: String
    var points: Int
}

/// Short synthesized zaps. There are no sound files.
enum LaserSfx {
    private static func wav(_ seconds: Double, _ f: (Double) -> Double) -> Data {
        let rate = 22_050
        let n = Int(Double(rate) * seconds)
        var d = Data()
        func u32(_ v: Int) { withUnsafeBytes(of: UInt32(v).littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: Int) { withUnsafeBytes(of: UInt16(v).littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + n * 2); d.append(contentsOf: Array("WAVEfmt ".utf8))
        u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(n * 2)
        for i in 0..<n {
            let s = max(-1, min(1, f(Double(i) / Double(rate))))
            withUnsafeBytes(of: Int16(s * 30_000).littleEndian) { d.append(contentsOf: $0) }
        }
        return d
    }

    /// A tone gliding from one pitch to another while it fades.
    private static func sweep(_ a: Double, _ b: Double, _ seconds: Double, buzz: Double) -> Data {
        var phase = 0.0
        return wav(seconds) { t in
            let k = t / seconds
            phase += (a * pow(b / a, k)) / 22_050
            let s = sin(2 * .pi * phase), q = s > 0 ? 1.0 : -1.0
            return (s * (1 - buzz) + q * buzz) * pow(1 - k, 1.6) * 0.5
        }
    }

    private static let pew = sweep(1500, 260, 0.16, buzz: 0.3)
    private static let hit = sweep(700, 1500, 0.14, buzz: 0.1)
    private static let down = sweep(420, 70, 0.5, buzz: 0.5)
    private static let empty = sweep(160, 120, 0.06, buzz: 0.6)
    private static var lastPlayed: [Int: Double] = [:]

    enum Sound: Int { case pew, hit, down, empty }

    static func play(_ s: Sound, volume: Float = 1) {
        guard !Sfx.muted, volume > 0.03 else { return }
        let now = CACurrentMediaTime()
        guard now - (lastPlayed[s.rawValue] ?? 0) > 0.045 else { return }   // twenty blasters at once are just noise
        lastPlayed[s.rawValue] = now
        let data: Data
        switch s { case .pew: data = pew; case .hit: data = hit; case .down: data = down; case .empty: data = empty }
        guard let snd = NSSound(data: data) else { return }
        snd.volume = volume
        snd.play()
    }
}

extension GameState {
    // MARK: Results

    /// What the panels show: a finished game I've put away is as good as gone.
    func shownRace(_ rid: UInt32) -> RaceInfo? { races[rid].flatMap { $0.race.phase == .done && skippedResults.contains(rid) ? nil : $0 } }
    func shownLaser(_ rid: UInt32) -> LaserMatchInfo? { laserMatches[rid].flatMap { $0.match.phase == .done && skippedResults.contains(rid) ? nil : $0 } }

    var showingResults: Bool { shownRace(currentRoomID)?.race.phase == .done || shownLaser(currentRoomID)?.match.phase == .done }

    func skipResults() {
        guard showingResults else { return }
        skippedResults.insert(currentRoomID)
        client?.send(.skipResults(currentRoomID))
        wake()
    }

    // MARK: Shared

    func resetChallengeState() {
        parkour = nil
        parkourHUD = ParkourHUDState()
        laserMatches.removeAll()
        laserBeams.removeAll()
        laserPopup = nil
        laserTrigger = false
        dismissedLaser.removeAll()
        skippedResults.removeAll()
        clockOffset = 0
    }

    func roomEnteredChallenges() {
        laserBeams.removeAll()
        laserPopup = nil
        laserTrigger = false
        if let info = currentRoom?.parkour, let me {
            parkour = ParkourPlay(info, at: me.pos)
            me.emote = .none
            publishParkour(last: nil)
        } else {
            parkour = nil
        }
    }

    // MARK: Parkour

    /// The clock moving platforms run on: the host's, so they're in the same place on every Mac.
    func courseTime(_ now: Double) -> Double { now + clockOffset }

    func putOnCourse(_ me: AvatarState, at p: SIMD3<Float>) {
        guard let pk = parkour else { return }
        pk.body = ParkourBody(pos: p)
        pk.crumbled.removeAll()
        me.pos = p
        me.targetPos = p
        me.walking = false
        vertVel = 0
        sprintLatched = false
        me.yaw = .pi
        me.targetYaw = .pi
        camYaw = 0
        fpPitch = -0.12
        camTarget = p + SIMD3(0, 1.1, 0)
        updateCamera()
        wake()
    }

    /// Back to the beginning; a run in progress ends here and counts.
    func restartParkour() {
        guard let pk = parkour, let me else { return }
        finishParkourRun(pk, quiet: true)
        putOnCourse(me, at: [0, 0, 0.6])
    }

    private func finishParkourRun(_ pk: ParkourPlay, quiet: Bool) {
        guard pk.running else { return }
        pk.running = false
        let m = Int(pk.best)
        client?.send(.parkourEnd(currentRoomID, meters: pk.best))
        if !quiet {
            addSystem("🏃 You made it \(m) m. The start's right here; go again!")
            Sfx.play("Basso")
        }
        pk.lives = kParkourLives
        pk.checkpoint = 0
        publishParkour(last: m)
        pk.best = 0
    }

    func publishParkour(last: Int? = nil) {
        guard let pk = parkour else { return }
        let stage = pk.body.grounded?.stage ?? parkourHUD.stage
        let s = ParkourHUDState(meters: Int(pk.best), lives: pk.lives, running: pk.running, stage: pk.running ? stage : 0,
                                difficulty: Int(pk.course.difficulty(pk.running ? stage : 0) * 100), last: last ?? (pk.running ? nil : parkourHUD.last))
        if s != parkourHUD { parkourHUD = s }
    }

    func setParkour(level: Int? = nil, ramp: Bool? = nil, newCourse: Bool = false) {
        guard var info = currentRoom?.parkour else { return }
        if let level { info.level = level }
        if let ramp { info.ramp = ramp }
        if newCourse { info.seed = randomID() }
        client?.send(.regenParkour(currentRoomID, info.sanitized()))
    }

    /// Feet, gravity, platforms, checkpoints. Returns true while something moves.
    func updateParkour(_ pk: ParkourPlay, _ me: AvatarState, dir: SIMD2<Float>?, speed: Float, dt: Float, now: Double) -> Bool {
        let before = me.pos
        if dir != nil, me.emote != .none, me.emote != .jump { me.emote = .none }
        let z = pk.body.pos.z
        let blocks = pk.course.stages(from: z + 10, to: z - 10).flatMap(\.blocks)
        let height = me.crouching ? kParkourCrouchHeight : kParkourStandHeight
        // Short steps whatever the frame rate: the same jump works at 30 fps and at 120.
        let n = max(1, Int((dt * 120).rounded(.up)))
        let h = dt / Float(n)
        let t = courseTime(now)
        for k in 0..<n {
            let t1 = t - Double(h) * Double(n - 1 - k)
            pk.body.step((dir ?? .zero) * speed * h, dt: h, height: height, blocks: blocks, t0: t1 - Double(h), t1: t1) { pk.gone($0, now) }
            if pk.body.bounced {
                me.emote = .jump; me.emoteStart = now; me.emoteSeq.toggle()
                play("Bottle", at: me.pos)
            }
            if let g = pk.body.grounded {
                if g.kind == .crumble, pk.crumbled[g.stage] == nil { pk.crumbled[g.stage] = now }
                if now - jumpBufferedAt < kJumpBuffer, panel == nil { launchJump(me, now: now) }
            }
        }
        pk.crumbled = pk.crumbled.filter { now - $0.value < ParkourPlay.crumbleBack }
        me.pos = pk.body.pos
        vertVel = pk.body.vy
        if dir != nil {
            me.targetYaw = firstPerson ? camYaw + .pi : atan2(dir!.x, dir!.y)
            me.walking = true
            me.walkPhase = (me.walkPhase + dt * 11 * speed / kWalkSpeed).truncatingRemainder(dividingBy: 2 * .pi * 64)
        } else if me.walking { me.walking = false }

        // Off the start pad: the run is on.
        if !pk.running, me.pos.z < -2.25, me.pos.y > -1 {
            pk.running = true
            pk.lives = kParkourLives
            pk.best = 0
            client?.send(.parkourStart(currentRoomID))
        }
        if let g = pk.body.grounded, pk.running {
            pk.best = max(pk.best, -me.pos.z)
            if g.kind == .checkpoint, g.stage > pk.checkpoint {
                pk.checkpoint = g.stage
                bursts.append(Burst(pos: me.pos + SIMD3(0, 0.6, 0), color: RGB(hex: 0x52E07C), start: now))
                Sfx.play("Glass")
                let number = g.stage / kParkourCheckpointEvery
                if number % 5 == 0, pk.lives < kParkourLives {
                    pk.lives += 1
                    addSystem("💚 Checkpoint \(number). You get a life back.")
                }
            }
        }
        // Fell off.
        let low = pk.course.stages(from: me.pos.z + 3, to: me.pos.z - 3).map { min($0.entry.y, $0.exit.y) }.min() ?? 0
        if me.pos.y < low - kParkourFallDepth {
            Sfx.play("Funk")
            if pk.running { pk.lives -= 1 }
            if pk.running, pk.lives <= 0 {
                finishParkourRun(pk, quiet: false)
                putOnCourse(me, at: [0, 0, 0.6])
            } else {
                putOnCourse(me, at: pk.course.stage(pk.running ? pk.checkpoint : 0).spawn)
            }
        }
        publishParkour()
        return me.pos != before || pk.body.grounded == nil || !pk.crumbled.isEmpty
    }

    /// Moving platforms nearby never stop, so neither does drawing.
    var parkourAnimating: Bool {
        guard let pk = parkour else { return false }
        return pk.course.stages(from: pk.body.pos.z + 8, to: pk.body.pos.z - 60).contains { $0.blocks.contains { $0.kind == .mover } }
    }

    var parkourCramped: Bool {
        guard let pk = parkour else { return false }
        let z = pk.body.pos.z
        return ParkourBody.cramped(pk.body.pos, blocks: pk.course.stages(from: z + 4, to: z - 4).flatMap(\.blocks), t: courseTime(CACurrentMediaTime()))
    }

    // MARK: Laser tag

    var laserHere: LaserMatchInfo? { laserMatches[currentRoomID] }

    /// I'm in this room's match (counting down or running).
    var laserPlaying: Bool {
        guard let m = laserHere?.match, m.phase == .countdown || m.phase == .running else { return false }
        return m.player(myID) != nil
    }

    var laserFrozen: Bool { laserPlaying && laserHere?.match.phase == .countdown }

    /// Seconds until my blaster works again.
    func laserMyDown(_ now: Double = raceClock()) -> Double {
        guard let i = laserHere, let p = i.match.player(myID) else { return 0 }
        return i.down(p, now)
    }

    func laserColor(_ id: UInt32) -> RGB {
        guard let p = laserHere?.match.player(id) else { return peers[id]?.profile.bodyColor ?? RGB(hex: 0xFFFFFF) }
        return p.team >= 0 ? LaserTeam.colors[p.team] : (peers[id]?.profile.bodyColor ?? RGB(hex: 0xFF4B4B))
    }

    func startLaser(_ c: LaserConfig) {
        if let d = try? JSONEncoder().encode(c) { UserDefaults.standard.set(d, forKey: "lazyroom.laserConfig") }
        client?.send(.laserStart(currentRoomID, c.sanitized()))
    }

    static func savedLaserConfig() -> LaserConfig {
        UserDefaults.standard.data(forKey: "lazyroom.laserConfig").flatMap { try? JSONDecoder().decode(LaserConfig.self, from: $0) }?.sanitized() ?? LaserConfig()
    }

    func joinLaser(_ rid: UInt32, team: Int? = nil) {
        client?.send(.laserJoin(rid, team: team))
        dismissedLaser.insert(rid)
    }

    func leaveLaser() {
        let playing = laserPlaying
        client?.send(.laserLeave(currentRoomID))
        laserTrigger = false
        if playing { note("You left the match. Watch, join in again, or pick another room.") }
    }
    func endLaser() { client?.send(.laserEnd(currentRoomID)) }
    func restartLaser() { client?.send(.laserRestart(currentRoomID)) }
    func laserGo() { client?.send(.laserGo(currentRoomID)) }
    func newLaserMap() { client?.send(.laserNewMap(currentRoomID)) }

    /// Where my blaster's beam leaves it, as seen on screen.
    private var myMuzzle: SIMD3<Float> { eye + camForward * 0.55 + camRight * 0.16 - camUp * 0.15 }

    /// Pulls the trigger. Held down, it fires as fast as the blaster allows.
    func fireLaser() {
        guard laserPlaying, !laserFrozen, let info = laserHere, let mine = info.match.player(myID), let room = currentRoom, let me, panel == nil else { return }
        let now = CACurrentMediaTime()
        guard now - laserLastShot >= kLaserCooldown else { return }
        laserLastShot = now
        guard laserMyDown() <= 0 else { LaserSfx.play(.empty, volume: 0.6); return }
        client?.send(.laserFire(currentRoomID, origin: eye, dir: camForward))
        // Draw my own beam right away, where it will hit as far as I can see. The host decides what counts.
        let targets = info.match.players.compactMap { p -> LaserTarget? in
            guard p.id != myID, let a = avatars[p.id] else { return nil }
            return LaserTarget(id: p.id, team: p.team, pos: a.pos, yaw: a.yaw, crouching: a.crouching)
        }
        let bases = room.laserBases.enumerated().map { LaserBaseTarget(team: $0.offset, lo: $0.element.aabb.lo, hi: $0.element.aabb.hi, down: false) }
        let hit = LaserMath.cast(eye, camForward, shooter: myID, team: mine.team, half: SIMD2(room.width, room.depth) / 2,
                                 boxes: laserBoxes(room), players: targets, bases: bases)
        laserBeams.append(LaserBeam(from: myMuzzle, to: eye + camForward * hit.t, color: laserColor(myID), start: now))
        laserKick = 1
        LaserSfx.play(.pew, volume: 0.5)
        _ = me
        wake()
    }

    private func laserBoxes(_ room: Room) -> [Box] {
        if let c = laserBoxCache, c.key == roomRevision { return c.boxes }
        let b = LaserMath.boxes(room)
        laserBoxCache = (roomRevision, b)
        return b
    }

    func applyLaserShot(_ s: LaserShot) {
        let now = CACurrentMediaTime()
        let shooter = avatars[s.shooter]
        if s.shooter != myID {
            // From the blaster in their hand, not from their face.
            var from = s.from
            if let a = shooter { from = a.pos + SIMD3(0, a.crouching ? 0.66 : 1.08, 0) + SIMD3(sin(a.yaw), 0, cos(a.yaw)) * 0.5 - SIMD3(cos(a.yaw), 0, -sin(a.yaw)) * 0.2 }
            laserBeams.append(LaserBeam(from: from, to: s.to, color: laserColor(s.shooter), start: now))
            let d = me.map { simd_distance($0.pos, from) } ?? 0
            LaserSfx.play(.pew, volume: 0.45 * max(0, 1 - d / 22))
        }
        if laserBeams.count > 80 { laserBeams.removeFirst(laserBeams.count - 80) }
        if s.points > 0 {
            if bursts.count < 50 { bursts.append(Burst(pos: s.to, color: laserColor(s.shooter), start: now)) }
            // Show it now; the official scores follow within a moment.
            if var i = laserHere {
                let passed = raceClock() - i.received
                if let k = i.match.players.firstIndex(where: { $0.id == s.shooter }) {
                    i.match.players[k].score += s.points
                    let t = i.match.players[k].team
                    if i.match.teamScores.indices.contains(t) { i.match.teamScores[t] += s.points }
                }
                if let k = i.match.players.firstIndex(where: { $0.id == s.player }) { i.match.players[k].downFor = kLaserPlayerDown + passed }
                if let k = i.match.bases.firstIndex(where: { $0.team == s.base }) { i.match.bases[k].downFor = kLaserBaseDown + passed }
                laserMatches[currentRoomID] = i
            }
            let who = laserHere?.match.player(s.player)?.name ?? "Someone"
            if s.shooter == myID {
                LaserSfx.play(.hit, volume: 0.8)
                showLaserPopup(s.base >= 0 ? "\(LaserTeam.names[min(s.base, 3)]) base hit!" : "\(s.part.label): \(who)", s.points)
            } else if s.player == myID {
                LaserSfx.play(.down, volume: 0.9)
                showLaserPopup("\(laserHere?.match.player(s.shooter)?.name ?? "Someone") got you (\(s.part.label.lowercased()))", 0)
            }
            if s.base >= 0, let m = laserHere?.match, let k = m.player(s.shooter), (0..<4).contains(s.base) {
                addSystem("🎯 \(k.name) hit \(LaserTeam.names[s.base])'s home base! +\(s.points)")
                if k.team != s.base, m.player(myID)?.team == s.base { Sfx.play("Sosumi") }
            }
        }
        wake()
    }

    private func showLaserPopup(_ text: String, _ points: Int) {
        let p = LaserPopup(text: text, points: points)
        laserPopup = p
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in if self?.laserPopup?.id == p.id { self?.laserPopup = nil } }
    }

    func laserChanged(_ rid: UInt32, _ new: LaserMatch?) {
        guard rooms.contains(where: { $0.id == rid }) || new == nil else { return }
        let old = laserMatches[rid]?.match
        laserMatches[rid] = new.map { LaserMatchInfo(match: $0, received: raceClock()) }
        if new?.phase != .done { skippedResults.remove(rid) }
        enforceEditLock()
        defer { wake() }
        guard let new else { if rid == currentRoomID { laserTrigger = false }; return }
        let place = rooms.first { $0.id == rid }?.name ?? "the arena"
        let mine = new.player(myID) != nil
        if old == nil || old?.phase == .done, new.phase == .lobby {
            dismissedLaser.remove(rid)
            if new.organizer == myID {
                addSystem("🔫 You started laser tag! Everyone's been invited; it begins in \(Int(kLaserLobbySeconds)) seconds.")
            } else {
                alert("🔫 \(new.organizerName) is starting laser tag in \(place)! Hit Join to play.")
            }
        }
        guard rid == currentRoomID, mine else { return }
        if new.phase == .countdown, old?.phase != .countdown { Sfx.play("Tink") }
        if new.phase == .running, old?.phase == .countdown { Sfx.play("Hero"); addSystem("🔫 GO! Click to fire.") }
        if new.phase == .done, old?.phase == .running {
            laserTrigger = false
            let won = new.winners.contains { new.config.teams == 0 ? new.players.indices.contains($0) && new.players[$0].id == myID : $0 == new.player(myID)?.team }
            Sfx.play(won ? "Hero" : "Submarine")
            addSystem("🔫 \(laserResult(new))")
        }
    }

    func laserResult(_ m: LaserMatch) -> String {
        let names = m.winners.map { m.config.teams == 0 ? (m.players.indices.contains($0) ? m.players[$0].name : "?") : LaserTeam.names[min($0, 3)] }
        let who = names.isEmpty ? "Nobody wins." : names.count == 1 ? "\(names[0]) wins!" : "It's a tie: \(names.joined(separator: " and "))."
        return m.verdict.isEmpty ? who : "\(m.verdict) \(who)"
    }

    func placeForLaser(_ pose: Pose) {
        guard let me else { return }
        cancelWalk()
        knock = .zero
        if panel != nil { panel = nil }
        if editMode { editMode = false }
        me.emote = .none
        place(me, pose)
        vertVel = 0
        camYaw = wrapAngle(pose.yaw + .pi)
        fpPitch = 0
        camTarget = me.pos + SIMD3(0, 1.1, 0)
        updateCamera()
        if firstPerson { view?.updateMouseCapture() }
        wake()
    }

    func updateLaser(dt: Float, now: Double) -> Bool {
        var active = false
        if laserTrigger {
            if laserPlaying { fireLaser(); active = true } else { laserTrigger = false }
        }
        laserBeams.removeAll { now - $0.start > LaserBeam.life }
        if !laserBeams.isEmpty { active = true }
        if laserKick > 0.01 { laserKick *= exp(-dt * 14); active = true } else { laserKick = 0 }
        // Blasters and bases light up again by themselves.
        if laserPlaying { active = true }
        return active
    }

    // MARK: Messages

    func handleChallenge(_ msg: ServerMsg) {
        switch msg {
        case let .laserMatch(rid, match): laserChanged(rid, match)
        case let .laserShot(rid, shot): if rid == currentRoomID { applyLaserShot(shot) }
        case let .laserSpawn(rid, pose): if rid == currentRoomID { placeForLaser(pose) }
        case .houseClock(let t): clockOffset = t - CACurrentMediaTime()
        default: break
        }
    }

    // MARK: What the camera focuses on

    /// How far away the thing in the middle of the picture is: whatever the crosshair is on in first
    /// person, your own avatar in third.
    func autoFocusDistance() -> Float {
        guard let room = currentRoom, let me else { return 4 }
        if let cam = poolCam { return simd_distance(cam.eye, cam.look) }
        if !firstPerson { return max(0.5, simd_dot(me.pos + SIMD3(0, 1, 0) - eye, camForward)) }
        let o = eye, d = camForward
        var best: Float = 60
        if d.y < -1e-4, parkour == nil { best = min(best, -o.y / d.y) }
        if parkour == nil {
            if abs(d.x) > 1e-5 { let t = ((d.x > 0 ? room.width : -room.width) / 2 - o.x) / d.x; if t > 0 { best = min(best, t) } }
            if abs(d.z) > 1e-5 { let t = ((d.z > 0 ? room.depth : -room.depth) / 2 - o.z) / d.z; if t > 0 { best = min(best, t) } }
        }
        for it in room.items {
            let bb = it.aabb
            if let t = rayAABB(origin: o, dir: d, lo: bb.lo, hi: bb.hi), t > 0.05, t < best { best = t }
        }
        if let pk = parkour {
            let t0 = courseTime(CACurrentMediaTime())
            for s in pk.course.stages(from: o.z + 2, to: o.z - 50) {
                for raw in s.blocks { let b = raw.at(t0); if let t = rayAABB(origin: o, dir: d, lo: b.center - b.half, hi: b.center + b.half), t > 0.05, t < best { best = t } }
            }
        }
        for a in avatars.values where a.id != myID {
            let c = a.pos + SIMD3(0, 0.9, 0)
            if let t = rayAABB(origin: o, dir: d, lo: c - SIMD3(0.35, 0.9, 0.35), hi: c + SIMD3(0.35, 0.8, 0.35)), t > 0.05, t < best { best = t }
        }
        for p in propStates.values where p.holder != myID {
            let r = SIMD3<Float>(repeating: p.kind.phys.radius + 0.03)
            if let t = rayAABB(origin: o, dir: d, lo: p.pos - r, hi: p.pos + r), t > 0.05, t < best { best = t }
        }
        return max(0.5, best)
    }

    /// Focus pulls smoothly from one thing to the next, like a camera's. Returns true while it's moving.
    func updateFocus(dt: Float) -> Bool {
        guard settings.dofAmount > 0.001 else { return false }
        let want = settings.dofAuto ? autoFocusDistance() : settings.dofDistance
        // In diopters: a lens covers "near" to "a bit nearer" as slowly as "far" to "near".
        let a = 1 / focusDistance, b = 1 / max(want, 0.3)
        if abs(a - b) < 0.002 { focusDistance = max(want, 0.3); return false }
        focusDistance = 1 / (a + (b - a) * (1 - exp(-dt * 9)))
        return true
    }

    // MARK: Checks

    func challengeViolations(room: Room, me: AvatarState) -> [String] {
        var v: [String] = []
        if (room.parkour != nil) != (parkour != nil) { v.append("parkour state doesn't match the room") }
        if let pk = parkour {
            if pk.lives < 0 || pk.lives > kParkourLives { v.append("parkour lives out of range: \(pk.lives)") }
            if pk.best < 0 || !pk.best.isFinite { v.append("parkour distance is nonsense: \(pk.best)") }
            if simd_distance(pk.body.pos, me.pos) > 0.01 { v.append("parkour body and avatar disagree") }
            if !room.items.isEmpty || !propStates.isEmpty { v.append("furniture or toys on a parkour course") }
        }
        if laserBeams.count > 80 { v.append("\(laserBeams.count) laser beams") }
        if let m = laserHere?.match {
            if m.players.count > kLaserMaxPlayers { v.append("\(m.players.count) laser tag players") }
            for p in m.players where p.cpu && peers[p.id] == nil { v.append("CPU player \(p.name) isn't in the house"); break }
            if m.config.teams > 0, m.phase == .running, m.teamScores.reduce(0, +) < m.players.map(\.score).reduce(0, +) { v.append("team scores below the sum of their players") }
        }
        if room.laser != nil && room.arena != nil { v.append("a room can't be both laser tag and a chase arena") }
        return v
    }
}
