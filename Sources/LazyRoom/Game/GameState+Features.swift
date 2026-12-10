import AppKit
import AVFoundation
import simd

// Feet.
let kWalkSpeed: Float = 3.2
let kSprintSpeed: Float = 5.5
let kSlowSpeed: Float = 1.5
let kCrouchSpeed: Float = 1.35
let kGravity: Float = 14
let kJumpVelocity: Float = 5.4       // apex ≈ 1.04 m
let kMaxFeetHeight: Float = 1.2      // nothing taller than this minus a step can be cleared; maze walls never can
let kStepUp: Float = 0.08
let kEyeStanding: Float = 1.42
let kEyeCrouching: Float = 0.85
let kDoubleTapWindow: Double = 0.3
let kJumpBuffer: Double = 0.12
let kKeyReleaseGrace: Double = 0.05

enum GamePanel: Equatable {
    case computer
    case kitchen
}

struct ArcadeSeatView: Equatable {
    var state: ArcadeState
    var seat: Int
}

struct ArcadeInvite: Equatable, Identifiable {
    var table: UInt32
    var from: UInt32
    var fromName: String
    var kind: ArcadeKind
    var id: UInt32 { table }
}

struct PoolAim {
    var item: UInt32 = 0
    var angle: Float = 0
    var elevation: Float = 0
    var charging = false
    var chargeStart: Double = 0
    var viaMouse = false

    /// Bounces 0→1→0 while the button is held: letting go at the right moment is the skill.
    func power(_ now: Double) -> Float {
        guard charging else { return 0 }
        let t = Float((now - chargeStart).truncatingRemainder(dividingBy: 1.6)) / 0.8
        return t < 1 ? t : 2 - t
    }
}

final class PoolBallState {
    let id: Int
    var pos: SIMD3<Float>
    var target: SIMD3<Float>
    var on: Bool
    var escaped: Bool
    init(_ b: PoolBall) { id = b.id; pos = b.pos; target = b.pos; on = b.onTable; escaped = b.escaped }
}

struct PoolBanner: Equatable, Identifiable {
    let id = UUID()
    var text: String
    var big: Bool
}

struct StoveClientState: Equatable {
    var state: StoveState
    var received: Double
    func elapsed(_ now: Double) -> Double { state.cooking == nil ? 0 : state.elapsed + now - received }
}

final class LurkerState {
    let id: UInt32
    let face: Int
    var pos: SIMD3<Float>
    var target: SIMD3<Float>
    var lastSeen: Double
    init(id: UInt32, face: Int, pos: SIMD3<Float>, now: Double) { self.id = id; self.face = face; self.pos = pos; target = pos; lastSeen = now }
}

struct JumpScare: Equatable, Identifiable {
    let id = UUID()
    var face: Int
}

/// A low growl that gets louder the closer a lurker is. Made on the spot; there are no sound files.
final class GrowlSynth {
    private var engine: AVAudioEngine?
    private let lock = NSLock()
    private var level: Float = 0
    private var phase: Double = 0

    func set(level l: Float) {
        guard !Sfx.muted else { return }
        lock.lock(); level = l; lock.unlock()
        if l > 0.01, engine == nil { start() }
        if l <= 0.01, engine != nil { stop() }
    }

    private func start() {
        let e = AVAudioEngine()
        let fmt = e.outputNode.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0 else { return }
        let sr = fmt.sampleRate
        let node = AVAudioSourceNode { [weak self] _, _, frames, abl -> OSStatus in
            guard let self else { return noErr }
            self.lock.lock(); let vol = self.level; self.lock.unlock()
            let buffers = UnsafeMutableAudioBufferListPointer(abl)
            for f in 0..<Int(frames) {
                self.phase += 1 / sr
                let t = self.phase
                let wobble = 1 + 0.25 * sin(2 * .pi * 3.1 * t)
                let s = sin(2 * .pi * 52 * wobble * t) + 0.45 * sin(2 * .pi * 79 * t) + 0.2 * Double.random(in: -1...1)
                let sample = Float(s) * vol * 0.22
                for b in buffers { b.mData?.assumingMemoryBound(to: Float.self)[f] = sample }
            }
            return noErr
        }
        e.attach(node)
        e.connect(node, to: e.mainMixerNode, format: AVAudioFormat(standardFormatWithSampleRate: sr, channels: fmt.channelCount))
        do { try e.start(); engine = e } catch { engine = nil }
    }

    private func stop() {
        engine?.stop()
        engine = nil
    }
}

extension GameState {
    // MARK: Reset

    func resetFeatureState() {
        vertVel = 0
        sprintLatched = false
        keyTrust.removeAll()
        panel = nil
        nearbyHint = nil
        soloRunners.removeAll()
        arcadeTables.removeAll()
        arcadeViews.removeAll()
        openTable = nil
        pendingInvite = nil
        poolInfos.removeAll()
        poolBalls.removeAll()
        poolAiming = nil
        poolCam = nil
        crackStart = nil
        poolBanner = nil
        basket.removeAll()
        stoveStates.removeAll()
        cats.removeAll()
        lurkers.removeAll()
        consumedPickups.removeAll()
        jumpScare = nil
        dangerLevel = 0
        growl.set(level: 0)
    }

    func roomEnteredFeatures() {
        vertVel = 0
        panel = nil
        interactTarget = nil
        if poolAiming != nil { poolAiming = nil; poolCam = nil; view?.updateMouseCapture() }
        cats.removeAll()
        lurkers.removeAll()
        pickupSentAt.removeAll()
        stamina = 1
        // A game may have been going on in here while we were elsewhere: take its balls as they are now.
        for t in currentRoom?.items ?? [] where t.kind == .poolTable {
            poolBalls[t.id] = nil
            if let info = poolInfos[t.id] { syncPoolBalls(info) }
        }
        enforceEditLock()
    }

    // MARK: Locks

    /// What the host will let anyone change in this room right now.
    var roomLock: EditLock {
        guard let room = currentRoom else { return .none }
        if let r = races[room.id], r.race.phase != .done { return .running }
        if let m = laserMatches[room.id]?.match, m.phase != .done { return .running }
        if soloRunners[room.id]?.isEmpty == false { return .running }
        return room.isChallenge ? .layout : .none
    }

    func lockedNote() {
        note(roomLock == .running ? "No editing while a run is on. It wouldn't be fair!" : "This layout is part of the challenge, so it can't be edited. Generate a new one instead.")
    }

    func enforceEditLock() {
        if roomLock != .none {
            selectedItemID = nil
            selectedPropID = nil
        }
        if editMode && roomLock == .running {
            editMode = false
            note("A run started here, so editing is paused until it's over.")
        }
    }

    // MARK: Input: is that key really still down?

    /// macOS only delivers a key-up to whoever has the key focus at that moment. A menu or title-bar
    /// drag, Spotlight, sleep and friends swallow it, and the avatar would walk on forever. So
    /// every tick asks the system what's really down. A key is only ever released this way after
    /// the system has confirmed it down at least once, so input it doesn't know about (remote
    /// desktop, synthesized events) still works, relying on key-ups as before.
    func pollHeldKeys(now: Double) {
        view?.pollInput()
        guard let isDown = keyIsDown, !keys.isEmpty else { return }
        for k in keys {
            if isDown(k) {
                keyTrust.insert(k)
            } else if keyTrust.contains(k), now - (keyPressedAt[k] ?? 0) > kKeyReleaseGrace {
                keyReleased(k)
            }
        }
    }

    /// A fresh press (never a key repeat). Double-tapping forward arms the sprint.
    func keyPressed(_ code: UInt16, now: Double = CACurrentMediaTime()) {
        keys.insert(code)
        keyPressedAt[code] = now
        keyTrust.remove(code)     // earn it again on this press
        if code == Key.w || code == Key.up {
            if now - lastForwardTap < kDoubleTapWindow, !shiftHeld, !ctrlHeld { sprintLatched = true }
            lastForwardTap = now
        }
        wake()
    }

    func forgetHeldKeys() {
        keys.removeAll()
        keyTrust.removeAll()
        sprintLatched = false
        cancelThrowCharge()
        poolChargeCancel()
    }

    // MARK: Jumping

    /// Items you could stand on from this height. The tops of things lower than your feet.
    func passable(_ item: RoomItem, feet: Float, crouching: Bool) -> Bool {
        if item.kind == .crawlWall && crouching { return true }
        return feet + kStepUp >= item.kind.walkTop
    }

    func groundHeight(at p: SIMD2<Float>, feet: Float, room: Room) -> Float {
        var top: Float = 0
        for item in room.items where item.kind.spec.solid && item.kind != .crawlWall {
            let w = item.kind.walkTop
            if w > top, feet + kStepUp >= w, item.contains(p, margin: 0.1) { top = w }
        }
        return top
    }

    var isAirborne: Bool {
        guard let me, let room = currentRoom, me.emote != .sit else { return false }
        if let pk = parkour { return pk.body.grounded == nil }
        return vertVel != 0 || me.pos.y > groundHeight(at: SIMD2(me.pos.x, me.pos.z), feet: me.pos.y, room: room) + 0.01
    }

    func jump() {
        guard let me, !raceFrozen, poolAiming == nil, panel == nil else { return }
        if me.emote == .sit { standUp(me) }
        if isAirborne {
            jumpBufferedAt = CACurrentMediaTime()   // pressed just before landing: it still counts
            wake()
            return
        }
        launchJump(me, now: CACurrentMediaTime())
    }

    func launchJump(_ me: AvatarState, now: Double) {
        vertVel = kJumpVelocity
        parkour?.body.jump()
        jumpBufferedAt = -10
        me.emote = .jump
        me.emoteStart = now
        me.emoteSeq.toggle()
        wake()
    }

    /// Gravity. Returns true while it's moving me.
    func updateVertical(_ me: AvatarState, room: Room, dt: Float, now: Double) -> Bool {
        if me.emote == .sit { vertVel = 0; return false }
        let at = SIMD2(me.pos.x, me.pos.z)
        let ground = groundHeight(at: at, feet: me.pos.y, room: room)
        if vertVel == 0 && me.pos.y <= ground + 0.001 {
            if me.pos.y != ground { me.pos.y = ground }
            if now - jumpBufferedAt < kJumpBuffer, !raceFrozen, poolAiming == nil, panel == nil { launchJump(me, now: now); return true }
            return false
        }
        let before = me.pos.y
        vertVel -= kGravity * dt
        me.pos.y += vertVel * dt
        if me.pos.y > kMaxFeetHeight { me.pos.y = kMaxFeetHeight; vertVel = min(vertVel, 0) }
        // Measured from where the feet were: at 30 fps a fall goes 15 cm per frame, right past the
        // top of a couch, and would end up inside it.
        let below = groundHeight(at: at, feet: max(before, me.pos.y), room: room)
        if me.pos.y <= below && vertVel <= 0 {
            me.pos.y = below
            vertVel = 0
        }
        return true
    }

    // MARK: Stances

    func insideCrawlWall(_ at: SIMD2<Float>, room: Room) -> Bool {
        room.items.contains { $0.kind == .crawlWall && $0.contains(at, margin: 0.28) }
    }

    /// Crouch beats slow walk beats sprint. Crawling stays crouched until there's headroom.
    func currentStance(input: SIMD2<Float>, room: Room, now: Double, dt: Float) -> (speed: Float, crouching: Bool, sprinting: Bool) {
        guard let me else { return (kWalkSpeed, false, false) }
        let at = SIMD2(me.pos.x, me.pos.z)
        let crouch = me.emote != .sit && (ctrlHeld || insideCrawlWall(at, room: room) || (me.crouching && parkourCramped))
        let moving = simd_length_squared(input) > 0
        if !keys.contains(Key.w) && !keys.contains(Key.up) { sprintLatched = false }
        var sprint = sprintLatched && moving && !crouch && !shiftHeld

        // In a chase, sprinting is on a budget.
        if chasing {
            let bonus = now < sprintBonusUntil
            if sprint && !bonus && (stamina <= 0 || now - staminaEmptyAt < 1) { sprint = false }
            if sprint && !bonus {
                stamina = max(0, stamina - dt / kSprintStaminaSeconds)
                if stamina <= 0 { staminaEmptyAt = now }
            } else if !sprint {
                stamina = min(1, stamina + dt / (kSprintStaminaSeconds * 2.2))
            }
        } else {
            stamina = 1
        }
        if abs(staminaShown - stamina) > 0.02 || (stamina == 1 && staminaShown != 1) { staminaShown = stamina }

        if crouch { return (kCrouchSpeed, true, false) }
        if shiftHeld { return (kSlowSpeed, false, false) }
        return (sprint ? kSprintSpeed : kWalkSpeed, false, sprint)
    }

    func updateStanceVisuals(dt: Float) -> Bool {
        guard let me else { return false }
        var moving = false
        let targetEye = me.crouching ? kEyeCrouching : kEyeStanding
        if abs(eyeHeight - targetEye) > 0.002 {
            eyeHeight += (targetEye - eyeHeight) * (1 - exp(-dt * 14))
            moving = true
        } else { eyeHeight = targetEye }
        let c = (me.crouching ? Float(1) : 0) - me.crouchAmount
        if abs(c) > 0.003 { me.crouchAmount += c * (1 - exp(-dt * 14)); moving = true } else { me.crouchAmount = me.crouching ? 1 : 0 }
        let targetFov: Float = me.sprinting && me.walking ? 7 : 0
        if abs(fovKick - targetFov) > 0.02 {
            fovKick += (targetFov - fovKick) * (1 - exp(-dt * 8))
            moving = true
        } else { fovKick = targetFov }
        return moving
    }

    // MARK: Walking up to things

    var wantsMouseCapture: Bool { (firstPerson || poolAiming != nil) && !editMode && panel == nil }

    func panelChanged() {
        if panel != nil {
            forgetHeldKeys()
            cancelWalk()
            view?.releaseMouse()
        } else {
            view?.focus(capture: true)
        }
        wake()
    }

    func interactables(_ room: Room) -> [RoomItem] {
        if let c = interactCache, c.key == roomRevision { return c.items }
        let list = room.items.filter { $0.kind.interaction != nil }
        interactCache = (roomRevision, list)
        return list
    }

    func use(_ item: RoomItem) {
        guard let i = item.kind.interaction, !racing, !laserPlaying else { return }   // no cooking while being chased
        if me?.emote == .sit, i != .computer, let me { standUp(me) }
        switch i {
        case .computer: panel = .computer
        case .fridge, .counter, .stove: panel = .kitchen
        case .pool: openPool(item.id)
        }
    }

    func edgeDistance(_ item: RoomItem, _ p: SIMD2<Float>) -> Float {
        let h = item.halfExtents
        return simd_length(SIMD2(max(abs(p.x - item.x) - h.x, 0), max(abs(p.y - item.z) - h.y, 0)))
    }

    func walkAndUse(_ item: RoomItem) {
        guard let me else { return }
        let here = SIMD2(me.pos.x, me.pos.z)
        if edgeDistance(item, here) < 1.5 { use(item); return }
        let h = item.halfExtents + 0.5
        let spots: [SIMD2<Float>] = [[0, h.y], [0, -h.y], [h.x, 0], [-h.x, 0]].map { SIMD2(item.x, item.z) + $0 }
        let spot = spots.min { simd_distance($0, here) < simd_distance($1, here) } ?? here
        if startWalk(to: spot) { interactTarget = item.id }
    }

    enum UseAction: Equatable { case use(RoomItem), sit, stand }

    /// What E does right now. The hint on screen and the key itself both ask this, so they agree.
    func useAction() -> UseAction? {
        guard let me, let room = currentRoom, room.parkour == nil else { return nil }
        let here = SIMD2(me.pos.x, me.pos.z)
        let near = racing || laserPlaying ? nil
            : interactables(room).map { ($0, edgeDistance($0, here)) }.filter { $0.1 < 1.0 }.min { $0.1 < $1.1 }?.0
        if me.emote == .sit {
            // In a desk chair, the computer is right there (walking or jumping gets you up).
            if let d = interactables(room).filter({ $0.kind.interaction == .computer && edgeDistance($0, here) < 1.0 })
                .min(by: { edgeDistance($0, here) < edgeDistance($1, here) }) { return .use(d) }
            return .stand
        }
        if room.items.contains(where: { $0.seats.contains { simd_distance($0.pos, here) < 0.75 } }) { return .sit }
        return near.map { .use($0) }
    }

    func useKey() {
        switch useAction() {
        case .use(let item): use(item)
        case .sit, .stand: toggleSit()
        case nil: if parkour == nil { toggleSit() }       // a seat a little farther away, or a hint
        }
    }

    func hintText(for item: RoomItem) -> String {
        switch item.kind.interaction {
        case .computer: return "E: use the computer"
        case .fridge: return "E: open the fridge"
        case .counter: return "E: chop at the counter"
        case .stove: return "E: use the stove"
        case .pool: return "E: play pool"
        case .none: return ""
        }
    }

    // MARK: Per-frame features

    /// Returns true if something on screen moved.
    func updateFeatures(room: Room, me: AvatarState, at: SIMD2<Float>, dt: Float, now: Double) -> Bool {
        var active = false

        // Arrived at the thing we clicked.
        if let id = interactTarget, path.isEmpty {
            interactTarget = nil
            if let it = room.items.first(where: { $0.id == id }), edgeDistance(it, at) < 1.5 { use(it) }
        }

        // What can E use here?
        var hint: String?
        if panel == nil, poolAiming == nil, !editMode {
            switch useAction() {
            case .use(let it): hint = hintText(for: it)
            case .sit where interactables(room).contains(where: { edgeDistance($0, at) < 1.0 }): hint = "E: sit down"
            default: break
            }
        }
        if hint != nearbyHint { nearbyHint = hint }

        if updatePool(room: room, me: me, dt: dt, now: now) { active = true }
        if updateCats(room: room, dt: dt, now: now) { active = true }
        if updateChase(room: room, me: me, at: at, dt: dt, now: now) { active = true }
        if crackStart != nil, let s = crackStart, CACurrentMediaTime() - s > 6.5 { crackStart = nil }
        return active
    }

    var featuresAnimating: Bool {
        if !lurkers.isEmpty { return true }
        if poolBalls.values.contains(where: { $0.contains { $0.on && simd_distance($0.pos, $0.target) > 0.001 } }) { return true }
        if let room = currentRoom {
            if room.items.contains(where: { $0.kind == .stove && stoveStates[$0.id]?.state.cooking != nil }) { return true }
        }
        return cats.values.contains { $0.mode != .nap }
    }

    // MARK: Server messages

    func handleFeature(_ msg: ServerMsg) {
        switch msg {
        case .notice(let text):
            addSystem(text)
        case .houseOptions(let o):
            houseOptions = o
        // (Nothing is kept about rooms that don't exist, nor more of anything than a house can hold:
        // a host that makes things up shouldn't be able to fill this Mac's memory.)
        case let .soloRunners(rid, ids):
            guard rooms.contains(where: { $0.id == rid }) else { return }
            soloRunners[rid] = ids.isEmpty ? nil : Set(ids)
            enforceEditLock()

        case .arcadeTable(let t):
            guard arcadeTables[t.id] != nil || arcadeTables.count < kMaxArcadeTables * 2 else { return }
            arcadeTables[t.id] = t
            if !t.open, pendingInvite?.table == t.id { pendingInvite = nil }   // someone else took the seat
            if t.seats.contains(myID), panel == .computer, openTable == nil { openTable = t.id }
        case .arcadeTableGone(let id):
            arcadeTables[id] = nil
            arcadeViews[id] = nil
            if openTable == id { openTable = nil }
            if pendingInvite?.table == id { pendingInvite = nil }
        case let .arcadeState(table, state, seat):
            guard arcadeViews[table] != nil || arcadeViews.count < kMaxArcadeTables * 2 else { return }
            arcadeViews[table] = ArcadeSeatView(state: state, seat: seat)
        case let .arcadeInvite(table, from):
            guard let t = arcadeTables[table] else { return }
            let name = peers[from]?.profile.name ?? "Someone"
            pendingInvite = ArcadeInvite(table: table, from: from, fromName: name, kind: t.kind)
            alert("🖥 \(name) wants to play \(t.kind.label)!")

        case let .poolState(rid, info):
            guard poolInfos[info.item] != nil || poolInfos.count < 256 else { return }
            poolInfos[info.item] = info
            if rid == currentRoomID {
                syncPoolBalls(info)
                wake()
            }
        case let .poolGone(rid, item):
            poolInfos[item] = nil
            poolBalls[item] = nil
            if poolAiming == item { closePool() }
            if rid == currentRoomID { wake() }
        case let .poolEvents(rid, item, events):
            guard rid == currentRoomID else { return }
            for e in events { handlePoolEvent(e, item: item) }

        case .basket(let b):
            basket = b
        case let .stove(rid, item, state):
            if let state {
                guard stoveStates[item] != nil || stoveStates.count < 1000 else { return }
                stoveStates[item] = StoveClientState(state: state, received: CACurrentMediaTime())
            } else {
                stoveStates[item] = nil
            }
            if rid == currentRoomID { wake() }
        case let .propSplat(rid, target, dish):
            guard rid == currentRoomID else { return }
            let name = dish?.label ?? "Dinner"
            if let a = avatars[target] {
                showBubble(a, "Splat! \(dish?.kind.emoji ?? "🍽️")", seconds: 2.5)
                bursts.append(Burst(pos: a.pos + SIMD3(0, 1.2, 0), color: dish?.kind.mainColor ?? RGB(hex: 0xD6452B), start: CACurrentMediaTime()))
                play("Blow", at: a.pos)
            }
            if target == myID { addSystem("🍝 \(name) to the face. Delicious, probably.") }

        case let .catEvent(rid, owner, by, action):
            guard rid == currentRoomID, let cat = cats[owner] else { return }
            let now = CACurrentMediaTime()
            if action == "pet" {
                cat.hearts = now
                catSay(cat, ["Prrrr ♥", "Mrrp ♥", "*headbutt* ♥"].randomElement(using: &cat.rng)!, now)
                if cat.mode == .nap { cat.mode = .idle; cat.modeUntil = now + 3 }
                bursts.append(Burst(pos: cat.pos + SIMD3(0, 0.45, 0), color: RGB(hex: 0xFF6FA8), start: now))
                play("Purr", at: cat.pos)
                _ = by
            } else {
                catSay(cat, ["Meow!", "Mew?", "MRAOW."].randomElement(using: &cat.rng)!, now)
                play("Purr", at: cat.pos)
            }
            wake()

        case let .arenaCaught(rid, player, face):
            guard rid == currentRoomID else { return }
            if player == myID {
                jumpScare = JumpScare(face: face)
                Sfx.play("Sosumi")
                Sfx.play("Basso")
                addSystem("👹 Got you. You're a ghost now: stick around and watch the others run.")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) { [weak self] in self?.jumpScare = nil }
            } else if let a = avatars[player] {
                showBubble(a, "AAAAH!", seconds: 2)
                play("Basso", at: a.pos)
                bursts.append(Burst(pos: a.pos + SIMD3(0, 1, 0), color: RGB(hex: 0xE01B24), start: CACurrentMediaTime()))
            }
            wake()
        case let .arenaPickups(rid, consumed, by):
            guard rooms.contains(where: { $0.id == rid }) else { return }
            let set = Set(consumed)
            let before = consumedPickups[rid] ?? []
            consumedPickups[rid] = set.isEmpty ? nil : set
            if by == myID, set.count > before.count {
                stamina = 1
                sprintBonusUntil = CACurrentMediaTime() + kDrinkBonusSeconds
                sprintLatched = keys.contains(Key.w) || keys.contains(Key.up)
                Sfx.play("Ping")
                addSystem("⚡️ Energy drink! Five seconds of free sprinting.")
            }
            if rid == currentRoomID && before != set { touchRoom() }
        default:
            handleChallenge(msg)
        }
    }

    // MARK: Options

    func setHouseOptions(_ o: HouseOptions) { client?.send(.setHouseOptions(o)) }
    func recallAllDrones() { client?.send(.recallAllDrones) }

    // MARK: Computers

    var myTable: ArcadeTable? { arcadeTables.values.first { $0.seats.contains(myID) } }

    func arcadeStart(_ kind: ArcadeKind, cpu: Bool, invite: UInt32? = nil) {
        openTable = nil
        client?.send(.arcadeCreate(kind: kind, cpu: cpu, invite: invite))
    }

    func arcadeJoin(_ id: UInt32) {
        client?.send(.arcadeJoin(id))
        openTable = id
        if pendingInvite?.table == id { pendingInvite = nil }
    }

    func arcadeWatch(_ id: UInt32) {
        client?.send(.arcadeWatch(id))
        openTable = id
    }

    func arcadeLeaveOpen() {
        guard let id = openTable else { return }
        client?.send(.arcadeLeave(id))
        openTable = nil
    }

    func acceptInvite() {
        guard let i = pendingInvite else { return }
        pendingInvite = nil
        arcadeJoin(i.table)
        panel = .computer
    }

    // MARK: Pool

    func poolTables(_ room: Room) -> [RoomItem] {
        if let c = poolCache, c.key == roomRevision { return c.tables }
        let list = room.items.filter { $0.kind == .poolTable }
        poolCache = (roomRevision, list)
        return list
    }

    func poolWorld(_ item: RoomItem) -> PoolWorld {
        let r = currentRoom
        return PoolWorld(item: item, roomHalf: SIMD2((r?.width ?? 8) / 2, (r?.depth ?? 8) / 2), boxes: [], people: [], catOwners: [])
    }

    func openPool(_ item: UInt32) {
        guard poolAiming == nil else { return }
        if let me, me.emote == .sit { standUp(me) }
        cancelWalk()
        forgetHeldKeys()
        client?.send(.poolJoin(item: item))
        poolAim = PoolAim(item: item)
        poolAiming = item
        view?.updateMouseCapture()
        wake()
    }

    func closePool() {
        guard let item = poolAiming else { return }
        client?.send(.poolLeave(item: item))
        poolAiming = nil
        poolAim = PoolAim()
        poolCam = nil
        if let me {
            vertVel = 0
            camYaw = wrapAngle(me.yaw + .pi)
            if let room = currentRoom {
                let p = resolveCollisions(SIMD2(me.pos.x, me.pos.z), room, feet: 0)
                me.pos = SIMD3(p.x, 0, p.y)
            }
        }
        view?.updateMouseCapture()
        updateCamera()
        wake()
    }

    var poolMyTurn: Bool {
        guard let id = poolAiming, let info = poolInfos[id] else { return false }
        return info.current == myID && info.phase == .aiming
    }

    func poolLook(dx: Float, dy: Float) {
        lastCameraInput = CACurrentMediaTime()
        poolAim.angle = wrapAngle(poolAim.angle + dx * 0.0016 * settings.mouseSensitivity)
        wake()
    }

    func poolChargeBegin(viaMouse: Bool) {
        guard poolMyTurn, !poolAim.charging else { return }
        poolAim.charging = true
        poolAim.chargeStart = CACurrentMediaTime()
        poolAim.viaMouse = viaMouse
        wake()
    }

    func poolChargeEnd() {
        guard poolAim.charging, let item = poolAiming else { return }
        let power = poolAim.power(CACurrentMediaTime())
        poolAim.charging = false
        client?.send(.poolShoot(item: item, angle: poolAim.angle, power: power, elevation: poolAim.elevation))
        wake()
    }

    func poolChargeCancel() { poolAim.charging = false }

    func poolRerack() { if let item = poolAiming { client?.send(.poolRerack(item: item)) } }

    func syncPoolBalls(_ info: PoolInfo) {
        var list = poolBalls[info.item] ?? []
        for b in info.balls {
            if let s = list.first(where: { $0.id == b.id }) {
                s.target = b.pos
                if !s.on && b.onTable { s.pos = b.pos }
                s.on = b.onTable
                s.escaped = b.escaped
            } else {
                list.append(PoolBallState(b))
            }
        }
        poolBalls[info.item] = list
    }

    func applyPoolFrame(_ f: (item: UInt32, balls: [(id: Int, pos: SIMD3<Float>, on: Bool, escaped: Bool)])) {
        guard let list = poolBalls[f.item] else { return }
        for b in f.balls {
            guard let s = list.first(where: { $0.id == b.id }) else { continue }
            s.target = b.pos
            if !s.on && b.on { s.pos = b.pos }
            s.on = b.on
            s.escaped = b.escaped
        }
        wake()
    }

    func handlePoolEvent(_ e: PoolEvent, item: UInt32) {
        let now = CACurrentMediaTime()
        let tablePos = currentRoom?.items.first { $0.id == item }.map { SIMD3($0.x, kPoolFeltY + 0.2, $0.z) } ?? .zero
        switch e.kind {
        case .say:
            addSystem("🎱 " + e.text)
            poolBanner = PoolBanner(text: e.text, big: false)
        case .launch:
            addSystem("🎱 " + e.text)
            poolBanner = PoolBanner(text: e.text, big: false)
            play("Bottle", at: tablePos)
        case .foul:
            addSystem("🎱 " + e.text)
            poolBanner = PoolBanner(text: e.text, big: true)
            Sfx.play("Funk")
        case .crack:
            addSystem("💥 " + e.text)
            poolBanner = PoolBanner(text: e.text, big: true)
            if e.target == myID {
                crackStart = now
                Sfx.play("Glass")
                Sfx.play("Basso")
            } else if let a = avatars[e.target] {
                showBubble(a, "MY FACE", seconds: 2.5)
                play("Basso", at: a.pos)
            }
        case .bonk:
            addSystem("🎱 " + e.text)
            if let a = avatars[e.target] {
                showBubble(a, "Ow!", seconds: 1.5)
                play("Funk", at: a.pos)
            }
        case .pocket:
            play("Pop", at: tablePos)
        case .confetti:
            addSystem("🎉 " + e.text)
            poolBanner = PoolBanner(text: e.text, big: true)
            Sfx.play("Hero")
            for k in 0..<4 {
                bursts.append(Burst(pos: tablePos + SIMD3(Float(k) * 0.3 - 0.45, 0.4, 0), color: PoolTable.color(k * 3 + 1), start: now + Double(k) * 0.15))
            }
        case .catSwat:
            addSystem("🐈 " + e.text)
            poolBanner = PoolBanner(text: e.text, big: false)
            if let cat = cats[e.target], let table = currentRoom?.items.first(where: { $0.id == item }) {
                cat.pos = SIMD3(table.x, kPoolFeltY, table.z)
                cat.mode = .onTable
                cat.modeUntil = now + 4
                catSay(cat, "Mine.", now)
            }
        }
        if let b = poolBanner, e.kind != .pocket {
            DispatchQueue.main.asyncAfter(deadline: .now() + (b.big ? 4 : 3)) { [weak self] in
                if self?.poolBanner?.id == b.id { self?.poolBanner = nil }
            }
        }
        wake()
    }

    func updatePool(room: Room, me: AvatarState, dt: Float, now: Double) -> Bool {
        var active = false
        let k = 1 - exp(-dt * 24)
        for table in poolTables(room) {
            guard let list = poolBalls[table.id] else { continue }
            for b in list where b.on {
                let d = b.target - b.pos
                let dist = simd_length(d)
                if dist > 2 { b.pos = b.target } else if dist > 0.0005 { b.pos += d * k; active = true } else { b.pos = b.target }
            }
        }
        guard let item = poolAiming, let table = room.items.first(where: { $0.id == item }) else {
            if poolAiming != nil { closePool() }
            return active
        }
        let w = poolWorld(table)
        let myTurn = poolMyTurn
        if myTurn {
            // Fine aim and cue height from the keyboard, for trackpads.
            var turn: Float = 0, up: Float = 0
            if keys.contains(Key.a) || keys.contains(Key.left) { turn -= 1 }
            if keys.contains(Key.d) || keys.contains(Key.right) { turn += 1 }
            if keys.contains(Key.w) || keys.contains(Key.up) { up += 1 }
            if keys.contains(Key.s) || keys.contains(Key.down) { up -= 1 }
            if turn != 0 { poolAim.angle = wrapAngle(poolAim.angle + turn * 0.5 * dt); active = true }
            if up != 0 {
                poolAim.elevation = min(max(poolAim.elevation + up * 0.8 * dt, 0), PoolTable.maxElevation)
                active = true
            }
            if poolAim.charging { active = true }
        }
        // The camera: down the cue on your turn, above the table otherwise.
        let cue = poolBalls[item]?.first { $0.id == 0 && $0.on }
        var eyeWant = w.world(SIMD3(0, 0, 0)) + SIMD3(0, 1.9, 0) + w.worldDir(SIMD3(0, 0, 1.6))
        var lookWant = w.world(SIMD3(0, 0, 0))
        if myTurn, let cue {
            let d = w.worldDir(SIMD3(cos(poolAim.angle), 0, sin(poolAim.angle)))
            let ball = w.world(cue.pos)
            eyeWant = ball - d * 0.95 + SIMD3(0, 0.38 + poolAim.elevation * 0.5, 0)
            lookWant = ball + d * 0.5
            // Stand where a player would stand.
            let spot = resolveCollisions(SIMD2(ball.x, ball.z) - SIMD2(d.x, d.z) * 0.7, room, feet: 0)
            me.pos = SIMD3(spot.x, 0, spot.y)
            me.targetYaw = atan2(d.x, d.z)
            me.yaw = me.targetYaw
        }
        // Don't poke the camera through a wall.
        eyeWant.x = min(max(eyeWant.x, -room.width / 2 + 0.1), room.width / 2 - 0.1)
        eyeWant.z = min(max(eyeWant.z, -room.depth / 2 + 0.1), room.depth / 2 - 0.1)
        eyeWant.y = min(eyeWant.y, kWallHeight - 0.1)
        if let cam = poolCam {
            let kc = 1 - exp(-dt * 7)
            let e = cam.eye + (eyeWant - cam.eye) * kc, l = cam.look + (lookWant - cam.look) * kc
            if simd_distance(e, cam.eye) > 0.0005 || simd_distance(l, cam.look) > 0.0005 { active = true }
            poolCam = (e, l)
        } else {
            poolCam = (eyeWant, lookWant)
            active = true
        }
        return active
    }

    // MARK: Cats

    func catSay(_ cat: CatState, _ text: String, _ now: Double) {
        cat.bubbleText = text
        cat.bubbleUntil = now + 2.5
    }

    func petCat(_ o: SIMD3<Float>, _ d: SIMD3<Float>) -> Bool {
        guard let me else { return false }
        var best: (CatState, Float)?
        for cat in cats.values {
            let c = cat.pos + SIMD3(0, 0.22, 0)
            let oc = o - c
            let b = simd_dot(oc, d)
            let dd = simd_dot(oc, oc) - 0.36 * 0.36
            let disc = b * b - dd
            guard disc >= 0 else { continue }
            let t = -b - disc.squareRoot()
            if t > 0, best == nil || t < best!.1 { best = (cat, t) }
        }
        guard let cat = best?.0 else { return false }
        if simd_distance(SIMD2(cat.pos.x, cat.pos.z), SIMD2(me.pos.x, me.pos.z)) > 2.6 {
            startWalk(to: SIMD2(cat.pos.x, cat.pos.z))
        } else {
            client?.send(.catAction(owner: cat.owner, action: "pet"))
        }
        return true
    }

    func meow() {
        guard profile.cat != nil else { return }
        client?.send(.catAction(owner: myID, action: "meow"))
    }

    func updateCats(room: Room, dt: Float, now: Double) -> Bool {
        var active = false
        if room.parkour != nil { cats.removeAll(); return false }   // cats have more sense than that
        for id in Array(cats.keys) where avatars[id]?.profile.cat == nil { cats[id] = nil }
        for a in avatars.values {
            guard let profile = a.profile.cat else { continue }
            let cat: CatState
            if let c = cats[a.id] { cat = c } else {
                cat = CatState(owner: a.id, pos: a.pos - SIMD3(sin(a.yaw), 0, cos(a.yaw)) * 0.9)
                cat.pos.y = 0
                cats[a.id] = cat
            }
            if stepCat(cat, profile: profile, owner: a, room: room, dt: dt, now: now) { active = true }
            if cat.bubbleText != nil {
                active = true       // keep going until it's gone, even if the cat's asleep
                if now > cat.bubbleUntil { cat.bubbleText = nil }
            }
        }
        return active
    }

    func stepCat(_ cat: CatState, profile: CatProfile, owner a: AvatarState, room: Room, dt: Float, now: Double) -> Bool {
        let flatOwner = SIMD2(a.pos.x, a.pos.z)
        var flat = SIMD2(cat.pos.x, cat.pos.z)
        let dist = simd_distance(flat, flatOwner)
        let wasMoving = cat.moving
        cat.moving = false
        cat.phase += dt * 3   // tail keeps swishing

        // Too far away (a teleport, a new room): it's just there, the way cats are.
        if dist > 7 {
            let back = flatOwner - SIMD2(sin(a.yaw), cos(a.yaw)) * 1.0
            let p = resolveCollisions(back, room)
            cat.pos = SIMD3(p.x, 0, p.y)
            cat.mode = .idle
            return true
        }

        // A lap is a lap.
        if a.emote == .sit && cat.mode != .onTable {
            cat.mode = .lap
            let lap = flatOwner + SIMD2(sin(a.yaw), cos(a.yaw)) * 0.3
            cat.pos = SIMD3(lap.x, a.pos.y + 0.55, lap.y)
            cat.yaw = a.yaw + 1.2
            return false
        }
        if cat.mode == .lap {
            cat.mode = .idle
            cat.pos.y = 0
            cat.modeUntil = now + 1
        }
        if cat.mode == .onTable {
            if now > cat.modeUntil {
                cat.mode = .idle
                cat.pos.y = 0
                let p = resolveCollisions(SIMD2(cat.pos.x, cat.pos.z), room)
                cat.pos = SIMD3(p.x, 0, p.y)
            }
            return true
        }

        let speed = profile.personality.speed
        let moveTo: (SIMD2<Float>, Float) -> Void = { goal, s in
            var d = goal - flat
            let len = simd_length(d)
            guard len > 0.05 else { return }
            d /= len
            let p = self.resolveCollisions(flat + d * min(s * dt, len), room)
            flat = p
            cat.pos.x = p.x
            cat.pos.z = p.y
            cat.yaw = lerpAngle(cat.yaw, atan2(d.x, d.y), 1 - exp(-dt * 10))
            cat.moving = true
            cat.phase += dt * s * 3
        }

        // Keeps up with its person, whatever else it was doing.
        if dist > profile.personality.followDistance + 1.6 && cat.mode != .zoom {
            cat.mode = .follow
        }
        switch cat.mode {
        case .follow:
            let side = SIMD2(cos(a.yaw), -sin(a.yaw)) * 0.45
            let goal = flatOwner - SIMD2(sin(a.yaw), cos(a.yaw)) * profile.personality.followDistance * 0.7 + side
            let before = flat
            let pace = speed * (dist > 3 ? 1.6 : 1)
            moveTo(goal, pace)
            // Cats walk in straight lines, and furniture exists. Pressed against it for a moment
            // with its person on the other side, it simply stops being there and starts being here.
            let got = simd_distance(before, flat), wanted = pace * dt
            cat.stuckTime = wanted > 0 && got < wanted * 0.5 ? cat.stuckTime + dt : max(0, cat.stuckTime - dt)
            if cat.stuckTime > 0.8 {
                cat.stuckTime = 0
                let p = resolveCollisions(flatOwner - SIMD2(sin(a.yaw), cos(a.yaw)) * 0.9, room)
                cat.pos = SIMD3(p.x, 0, p.y)
                flat = p
                cat.mode = .idle
                cat.modeUntil = now + 2
                cat.idleTime = 0
                return true
            }
            if simd_distance(flat, goal) < 0.25 || dist < profile.personality.followDistance {
                cat.mode = .idle
                cat.idleTime = 0
                cat.modeUntil = now + Double.random(in: 1...4, using: &cat.rng)
            }
        case .idle:
            cat.idleTime += dt
            if cat.idleTime > profile.personality.napAfter {
                cat.mode = .nap
            } else if now > cat.modeUntil {
                cat.modeUntil = now + Double.random(in: 2...6, using: &cat.rng)
                switch profile.personality {
                case .zoomies:
                    cat.mode = .zoom
                    cat.target = wanderSpot(cat, around: flatOwner, radius: 3.6, room: room)
                case .curious:
                    cat.mode = .wander
                    cat.target = wanderSpot(cat, around: flatOwner, radius: 2.6, room: room)
                case .clingy, .lazy:
                    if Int.random(in: 0..<3, using: &cat.rng) == 0 {
                        cat.mode = .wander
                        cat.target = wanderSpot(cat, around: flatOwner, radius: 1.3, room: room)
                    }
                }
            }
        case .wander, .zoom:
            cat.idleTime = 0
            moveTo(cat.target, cat.mode == .zoom ? speed * 1.3 : speed * 0.45)
            if simd_distance(flat, cat.target) < 0.2 || now > cat.modeUntil {
                cat.mode = .idle
                cat.modeUntil = now + Double.random(in: 1...3, using: &cat.rng)
            }
        case .nap:
            if dist > profile.personality.followDistance + 1.6 { cat.mode = .follow }
        case .lap, .onTable:
            break
        }
        return cat.moving || wasMoving
    }

    func wanderSpot(_ cat: CatState, around c: SIMD2<Float>, radius: Float, room: Room) -> SIMD2<Float> {
        let a = Float.random(in: 0..<(2 * .pi), using: &cat.rng), r = Float.random(in: 0.5...radius, using: &cat.rng)
        return resolveCollisions(c + SIMD2(cos(a), sin(a)) * r, room)
    }

    // MARK: Chase arenas

    /// I'm running for my life right now.
    var chasing: Bool {
        guard currentRoom?.arena != nil, let r = races[currentRoomID], r.race.phase == .running else { return false }
        return r.race.participants.contains(myID) && !r.race.finishers.contains { $0.id == myID }
    }

    func isGhost(_ id: UInt32) -> Bool {
        guard currentRoom?.arena != nil, let r = races[currentRoomID], r.race.phase == .running else { return false }
        return r.race.finishers.contains { $0.id == id }
    }

    func applyLurkers(_ entries: [(id: UInt32, owner: UInt32, pos: SIMD3<Float>)]) {
        let now = CACurrentMediaTime()
        for e in entries {
            if let l = lurkers[e.id] {
                l.target = e.pos
                l.lastSeen = now
            } else if lurkers.count < kLurkerMax * 2 {
                lurkers[e.id] = LurkerState(id: e.id, face: Int(e.owner) % kLurkerFaces, pos: e.pos, now: now)
            }
        }
        wake()
    }

    func updateChase(room: Room, me: AvatarState, at: SIMD2<Float>, dt: Float, now: Double) -> Bool {
        var active = false
        let k = 1 - exp(-dt * 16)
        var nearest: Float = .infinity
        for l in Array(lurkers.values) {
            if now - l.lastSeen > 0.8 { lurkers[l.id] = nil; continue }
            l.pos += (l.target - l.pos) * k
            nearest = min(nearest, simd_distance(SIMD2(l.pos.x, l.pos.z), at))
            active = true
        }
        let hunted = chasing
        let level: Float = hunted && nearest < 12 ? (1 - nearest / 12) : 0
        if abs(level - dangerLevel) > 0.04 || (level == 0 && dangerLevel != 0) { dangerLevel = level }
        growl.set(level: level * level)

        if hunted {
            let taken = consumedPickups[room.id] ?? []
            for it in room.items where it.kind == .energyDrink && !taken.contains(it.id) {
                if simd_distance(SIMD2(it.x, it.z), at) < 0.85, now - (pickupSentAt[it.id] ?? -10) > 0.5 {
                    pickupSentAt[it.id] = now
                    client?.send(.arenaPickup(room: room.id, item: it.id))
                }
            }
        }
        return active
    }

    func startChase() { startRace() }

    func newArena(_ size: ArenaSize) { client?.send(.regenMaze(room: currentRoomID, size: size.rawValue)) }

    // MARK: Consistency checks

    func featureViolations(room: Room, me: AvatarState) -> [String] {
        var v: [String] = []
        if room.parkour == nil, me.pos.y > kMaxFeetHeight + 0.01, me.emote != .sit { v.append("feet above the jump ceiling: \(me.pos.y)") }
        if !vertVel.isFinite { v.append("vertical velocity not finite") }
        if me.emote == .sit && vertVel != 0 { v.append("falling while seated") }
        if let id = poolAiming, !room.items.contains(where: { $0.id == id }) { v.append("aiming at a pool table that isn't in this room") }
        if panel != nil && mouseCaptured { v.append("a panel is open but the mouse is still captured") }
        if panel != nil && (!keys.isEmpty && keys.contains(where: { [Key.w, Key.a, Key.s, Key.d].contains($0) })) && me.walking { v.append("walking behind a panel") }
        if room.arena != nil && room.maze != nil { v.append("a room can't be both a maze and an arena") }
        if editMode && roomLock == .running { v.append("edit mode open during a run") }
        if !(0...1).contains(stamina) { v.append("stamina out of range: \(stamina)") }
        return v
    }
}
