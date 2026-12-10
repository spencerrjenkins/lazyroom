import Foundation
import simd

/// Settings → Experimental. House-wide: the host keeps it, everyone follows.
struct HouseOptions: Codable, Equatable {
    /// Drone launcher: no maximum per room, and drones never power down on their own.
    var unlimitedDrones = false

    static let key = "lazyroom.houseOptions"
    static func load() -> HouseOptions {
        if let d = UserDefaults.standard.data(forKey: key), let o = try? JSONDecoder().decode(HouseOptions.self, from: d) { return o }
        return HouseOptions()
    }
    func save() { if let d = try? JSONEncoder().encode(self) { UserDefaults.standard.set(d, forKey: Self.key) } }
}

/// How much of a room may be changed right now.
enum EditLock {
    case none       // anything goes
    case layout     // a generated maze or arena: its layout is the game, colors and name only
    case running    // a race or timed run is on: nothing at all
}

final class ArcadeHostTable {
    var table: ArcadeTable
    var state: ArcadeState
    var watchers = Set<UInt32>()
    var cpuScheduled = false

    init(table: ArcadeTable, state: ArcadeState) { self.table = table; self.state = state }
}

struct StoveHostState {
    var room: UInt32
    var state = StoveState()
    var startedAt: Double = 0
    var token = 0

    func snapshot(_ now: Double) -> StoveState {
        var s = state
        s.elapsed = s.cooking == nil ? 0 : now - startedAt
        return s
    }
}

struct ChaseHostState {
    struct Lurker {
        var id: UInt32
        var face: Int
        var pos: SIMD2<Float>
        var path: [SIMD2<Float>] = []
        var repathAt: Double = 0
        var wander: SIMD2<Float>?
        var rng: SplitMix64          // its own dice, so they can all think at the same time
    }
    var grid: NavGrid
    var lurkers: [Lurker] = []
    var spawns: [SIMD2<Float>]
    var started: Double
    var lastExtra: Double
    var consumed: [UInt32: Double] = [:]     // drinks taken → when the stand refills
    var nextID: UInt32 = 1
    var lastSend: Double = 0
}

extension RoomServer {
    // MARK: Edit locks

    func editLock(_ ri: Int) -> EditLock {
        let room = rooms[ri]
        if let r = races[room.id], r.race.phase != .done { return .running }
        if let m = lasers[room.id]?.match, m.phase != .done { return .running }
        if soloRunners[room.id]?.isEmpty == false { return .running }
        return room.isChallenge ? .layout : .none
    }

    // MARK: Results

    /// Everyone puts the results away for themselves; once nobody in the room is still reading, they're gone.
    func skipResults(_ c: Client, _ rid: UInt32) {
        guard c.info?.roomID == rid else { return }
        if races[rid]?.race.phase == .done { races[rid]!.skipped.insert(c.id) }
        if lasers[rid]?.match.phase == .done { lasers[rid]!.skipped.insert(c.id) }
        clearReadResults(rid)
    }

    func clearReadResults(_ rid: UInt32) {
        let here = clients.values.filter { $0.info?.roomID == rid }.map(\.id)
        if let r = races[rid], r.race.phase == .done, !r.skipped.isEmpty, here.allSatisfy(r.skipped.contains) { cancelRace(rid) }
        if let l = lasers[rid], l.match.phase == .done, !l.skipped.isEmpty, here.allSatisfy(l.skipped.contains) { cancelLaser(rid) }
    }

    // MARK: Someone left

    func leftRoom(_ c: Client) {
        let id = c.id
        if let rid = c.info?.roomID, soloRunners[rid]?.remove(id) != nil {
            broadcast(.soloRunners(room: rid, ids: Array(soloRunners[rid] ?? [])))
        }
        for item in Array(poolGames.keys) where poolGames[item]?.info.players.contains(id) == true { poolLeave(id, item) }
        endParkour(id)
        leaveLasers(id)
    }

    func forgetPlayer(_ id: UInt32) {
        for (rid, set) in soloRunners where set.contains(id) {
            soloRunners[rid]?.remove(id)
            broadcast(.soloRunners(room: rid, ids: Array(soloRunners[rid] ?? [])))
        }
        for item in Array(poolGames.keys) where poolGames[item]?.info.players.contains(id) == true { poolLeave(id, item) }
        for tid in Array(arcadeTables.keys) { arcadeLeave(id, tid) }
        baskets[id] = nil
        endParkour(id)
        leaveLasers(id)
    }

    /// A piece of furniture is gone: so is whatever was going on at it.
    func forgetItem(_ id: UInt32) {
        if let g = poolGames.removeValue(forKey: id), let rid = poolRooms.removeValue(forKey: id) {
            _ = g
            broadcast(.poolGone(room: rid, item: id))
        }
        if let st = stoves.removeValue(forKey: id) { broadcast(.stove(room: st.room, item: id, state: nil)) }
    }

    func sendFeatureState(to c: Client) {
        for t in arcadeTables.values { send(.arcadeTable(t.table), to: c) }
        for (item, g) in poolGames { if let rid = poolRooms[item] { send(.poolState(room: rid, info: g.info), to: c) } }
        let t = now
        for (item, st) in stoves { send(.stove(room: st.room, item: item, state: st.snapshot(t)), to: c) }
        for (rid, set) in soloRunners where !set.isEmpty { send(.soloRunners(room: rid, ids: Array(set)), to: c) }
        for rid in lasers.keys { send(.laserMatch(room: rid, match: laserSnapshot(rid)), to: c) }
        for (rid, ch) in chases where !ch.consumed.isEmpty { send(.arenaPickups(room: rid, consumed: Array(ch.consumed.keys), by: 0), to: c) }
    }

    // MARK: Messages

    func handleFeature(_ c: Client, _ msg: ClientMsg) {
        guard let info = c.info else { return }
        switch msg {
        case .setHouseOptions(let o):
            guard o != options else { return }
            options = o
            o.save()
            broadcast(.houseOptions(o))
            broadcast(.notice(o.unlimitedDrones ? "🧪 \(info.profile.name) took the limits off the drone launcher. Good luck, everyone."
                                                : "🧪 \(info.profile.name) put the drone limits back."))
            if !o.unlimitedDrones { trimDrones() }
        case .recallAllDrones:
            removeDrones()
        case let .soloRun(rid, running):
            guard info.roomID == rid, !running || room(rid)?.hasCourse == true else { return }     // it locks the room
            let changed = running ? soloRunners[rid, default: []].insert(c.id).inserted : soloRunners[rid]?.remove(c.id) != nil
            if changed { broadcast(.soloRunners(room: rid, ids: Array(soloRunners[rid] ?? []))) }

        case let .arcadeCreate(kind, cpu, invite): arcadeCreate(c, kind, cpu: cpu, invite: invite)
        case .arcadeJoin(let t): arcadeJoin(c, t)
        case .arcadeWatch(let t):
            arcadeWatch(c, t)
        case .arcadeLeave(let t): arcadeLeave(c.id, t)
        case let .arcadeMove(t, m): arcadeMove(c, t, m)
        case .arcadeResign(let t):
            guard let h = arcadeTables[t], let seat = h.table.seats.firstIndex(of: c.id), h.state.result == -1 else { return }
            h.state.result = 1 - seat
            h.state.note = "\(info.profile.name) resigned."
            arcadePush(h)
        case .arcadeRematch(let t): arcadeRematch(c, t)

        case .poolJoin(let item): poolJoin(c, item)
        case .poolLeave(let item): poolLeave(c.id, item)
        case let .poolShoot(item, angle, power, elevation):
            guard let g = poolGames[item], let rid = poolRooms[item], info.roomID == rid else { return }
            _ = g.shoot(by: c.id, angle: angle, power: power, elevation: elevation)
            broadcast(.poolState(room: rid, info: g.info))
            schedulePhysics()
        case .poolRerack(let item):
            guard let g = poolGames[item], let rid = poolRooms[item], g.info.players.contains(c.id), !g.rolling else { return }
            g.rack()
            broadcast(.poolState(room: rid, info: g.info))

        case .cookTake(let ing):
            guard ing.inFridge, !ing.isChopped, near(c, .fridge) != nil, baskets[c.id, default: []].count < kBasketSize else { return }
            baskets[c.id, default: []].append(ing)
            send(.basket(baskets[c.id]!), to: c)
        case .cookDiscard(let ing):
            guard let i = baskets[c.id]?.firstIndex(of: ing) else { return }
            baskets[c.id]!.remove(at: i)
            send(.basket(baskets[c.id]!), to: c)
        case .cookChop(let ing):
            guard let to = ing.chopped, near(c, .kitchenCounter) != nil, let i = baskets[c.id]?.firstIndex(of: ing) else { return }
            baskets[c.id]![i] = to
            send(.basket(baskets[c.id]!), to: c)
        case let .cookAdd(stove, ing):
            guard let (ri, _) = stoveNear(c, stove), let i = baskets[c.id]?.firstIndex(of: ing) else { return }
            var st = stoves[stove] ?? StoveHostState(room: rooms[ri].id)
            guard st.state.cooking == nil, st.state.contents.count < kPotSize else { return }
            st.state.contents.append(ing)
            stoves[stove] = st
            baskets[c.id]!.remove(at: i)
            send(.basket(baskets[c.id]!), to: c)
            broadcast(.stove(room: st.room, item: stove, state: st.snapshot(now)))
        case .cookEmpty(let stove):
            guard stoveNear(c, stove) != nil, let st = stoves.removeValue(forKey: stove) else { return }
            broadcast(.stove(room: st.room, item: stove, state: nil))
        case .cookStart(let stove):
            guard stoveNear(c, stove) != nil, var st = stoves[stove], st.state.cooking == nil, !st.state.contents.isEmpty else { return }
            let dish = DishKind.match(st.state.contents)
            st.state.cooking = dish
            st.state.chef = info.profile.name
            st.startedAt = now
            cookToken += 1                // never reused: an old timer can't speak for the next meal
            st.token = cookToken
            stoves[stove] = st
            broadcast(.stove(room: st.room, item: stove, state: st.snapshot(now)))
            let token = st.token
            queue.asyncAfter(deadline: .now() + dish.cookSeconds) { [weak self] in
                guard let self, self.stoves[stove]?.token == token else { return }
                self.broadcast(.notice("🍳 \(dish.emoji) \(dish.label) is ready! Serve it before it burns."))
            }
            queue.asyncAfter(deadline: .now() + dish.cookSeconds * 2) { [weak self] in
                guard let self, self.stoves[stove]?.token == token else { return }
                self.broadcast(.notice("🔥 Something's burning in the kitchen…"))
            }
        case .cookServe(let stove):
            guard let (ri, _) = stoveNear(c, stove), let st = stoves[stove], let kind = st.state.cooking else { return }
            guard rooms[ri].props.count < kMaxPropsPerRoom else {
                send(.notice("No room for another plate: this room is full of toys and dishes. Eat or remove something first."), to: c)
                return
            }
            let t = now - st.startedAt
            stoves[stove] = nil
            broadcast(.stove(room: st.room, item: stove, state: nil))
            releaseHeld(by: c)
            let me = info.pose
            var p = Prop(id: randomID(), kind: .dish, color: kind.mainColor, pos: SIMD3(me.x, me.y + 1, me.z), holder: c.id)
            p.dish = Dish(kind: kind, quality: st.state.quality(at: t))
            rooms[ri].props.append(p)
            broadcast(.propUpserted(room: rooms[ri].id, prop: p))

        case let .catAction(owner, action):
            guard action == "pet" || action == "meow", let o = clients[owner], o.info?.roomID == info.roomID, o.info?.profile.cat != nil else { return }
            broadcast(.catEvent(room: info.roomID, owner: owner, by: c.id, action: action))

        case let .arenaPickup(rid, item):
            guard info.roomID == rid, var ch = chases[rid], let r = races[rid], r.race.phase == .running,
                  r.race.participants.contains(c.id), !r.race.finishers.contains(where: { $0.id == c.id }),
                  ch.consumed[item] == nil, let ri = rooms.firstIndex(where: { $0.id == rid }),
                  let it = rooms[ri].items.first(where: { $0.id == item }), it.kind == .energyDrink,
                  simd_distance(SIMD2(it.x, it.z), SIMD2(info.pose.x, info.pose.z)) < 2.0 else { return }
            ch.consumed[item] = now + kDrinkRespawnSeconds
            chases[rid] = ch
            broadcast(.arenaPickups(room: rid, consumed: Array(ch.consumed.keys), by: c.id))
        case let .laserStart(rid, config): laserStart(c, rid, config)
        case let .laserJoin(rid, team): laserJoin(c, rid, team)
        case .laserLeave(let rid): if lasers[rid] != nil { leaveLaser(c.id, rid) }
        case .laserGo(let rid):
            if let st = lasers[rid], st.match.phase == .lobby, st.match.player(c.id) != nil { advanceLaser(rid, token: st.token) }
        case let .laserFire(rid, origin, dir): laserFire(c, rid, origin, dir)
        case .laserNewMap(let rid): laserNewMap(c, rid)
        case .laserEnd(let rid): laserEnd(c, rid)
        case .laserRestart(let rid): laserRestart(c, rid)
        case .skipResults(let rid): skipResults(c, rid)

        case .parkourStart(let rid): startParkour(c, rid)
        case let .parkourEnd(rid, meters): if parkourRuns[c.id]?.room == rid { endParkour(c.id, meters: meters) }
        case let .regenParkour(rid, info): regenParkour(c, rid, info)
        default:
            break
        }
    }

    /// Back to the old limits: the newest drones stay, and timers apply again from now on.
    func trimDrones() {
        for (rid, swarm) in swarms where swarm.count > Self.maxDronesPerRoom {
            let keep = Set(swarm.suffix(Self.maxDronesPerRoom).map(\.id))
            dropDrones { r, d in r == rid && !keep.contains(d.id) }
        }
    }

    func near(_ c: Client, _ kind: FurnitureKind) -> Int? {
        guard let info = c.info, let ri = rooms.firstIndex(where: { $0.id == info.roomID }) else { return nil }
        return rooms[ri].items.contains { $0.kind == kind && edgeDistance($0, info.pose) < kKitchenReach } ? ri : nil
    }

    func stoveNear(_ c: Client, _ stove: UInt32) -> (Int, RoomItem)? {
        guard let info = c.info, let ri = rooms.firstIndex(where: { $0.id == info.roomID }),
              let it = rooms[ri].items.first(where: { $0.id == stove && $0.kind == .stove }),
              edgeDistance(it, info.pose) < kKitchenReach else { return nil }
        return (ri, it)
    }

    func edgeDistance(_ it: RoomItem, _ p: Pose) -> Float {
        let h = it.halfExtents
        return simd_length(SIMD2(max(abs(p.x - it.x) - h.x, 0), max(abs(p.z - it.z) - h.y, 0)))
    }

    func resolveSplats() {
        guard !splats.isEmpty else { return }
        for s in splats {
            guard let (ri, pi) = findProp(s.prop) else { continue }
            let dish = rooms[ri].props[pi].dish
            rooms[ri].props.remove(at: pi)
            moving[s.prop] = nil
            wokeAt[s.prop] = nil
            broadcast(.propSplat(room: s.room, target: s.target, dish: dish))
            broadcast(.propRemoved(room: s.room, prop: s.prop))
        }
        splats.removeAll()
    }

    // MARK: Computers

    func arcadeCreate(_ c: Client, _ kind: ArcadeKind, cpu: Bool, invite: UInt32?) {
        guard arcadeTables.count < kMaxArcadeTables else {
            send(.notice("Every computer in the house is busy. Finish a game first."), to: c)
            return
        }
        // One table of your own at a time (old finished ones go first).
        for tid in Array(arcadeTables.keys) where arcadeTables[tid]?.table.seats.contains(c.id) == true { arcadeLeave(c.id, tid) }
        let id = nextArcadeID
        nextArcadeID &+= 1
        if nextArcadeID == 0 { nextArcadeID = 1 }
        let table = ArcadeTable(id: id, kind: kind, seats: [c.id, cpu ? kArcadeCPU : 0],
                                names: [c.info!.profile.name, cpu ? "Computer" : ""])
        let h = ArcadeHostTable(table: table, state: ArcadeRules.new(kind, seed: hostRNG.next()))
        arcadeTables[id] = h
        arcadePush(h)
        if let invite, let o = clients[invite], o.info != nil, !cpu { send(.arcadeInvite(table: id, from: c.id), to: o) }
    }

    func arcadeWatch(_ c: Client, _ tid: UInt32) {
        guard let h = arcadeTables[tid], !h.table.seats.contains(c.id), h.watchers.count < 32 else { return }
        h.watchers.insert(c.id)
        h.table.watchers = h.watchers.count
        broadcast(.arcadeTable(h.table))
        send(.arcadeState(table: tid, state: ArcadeRules.view(h.state, seat: -1), seat: -1), to: c)
    }

    func arcadeJoin(_ c: Client, _ tid: UInt32) {
        guard let h = arcadeTables[tid], !h.table.seats.contains(c.id) else { return }
        guard let seat = h.table.seats.firstIndex(of: 0) else {
            // Someone was faster. Watching beats staring at a spinner.
            send(.notice("That seat was just taken. You're watching instead."), to: c)
            arcadeWatch(c, tid)
            return
        }
        for other in Array(arcadeTables.keys) where other != tid && arcadeTables[other]?.table.seats.contains(c.id) == true { arcadeLeave(c.id, other) }
        h.watchers.remove(c.id)
        h.table.watchers = h.watchers.count
        h.table.seats[seat] = c.id
        h.table.names[seat] = c.info!.profile.name
        if h.state.result != -1 {   // the last game here is over: sitting down starts the next one
            h.table.rematch.removeAll()
            h.state = ArcadeRules.new(h.table.kind, seed: hostRNG.next())
        }
        arcadePush(h)
    }

    func arcadeLeave(_ id: UInt32, _ tid: UInt32) {
        guard let h = arcadeTables[tid] else { return }
        if h.watchers.remove(id) != nil {
            h.table.watchers = h.watchers.count
            broadcast(.arcadeTable(h.table))
            return
        }
        guard let seat = h.table.seats.firstIndex(of: id) else { return }
        let bothJoined = !h.table.open
        if h.state.result == -1 && bothJoined {
            h.state.result = 1 - seat
            h.state.note = "\(h.table.names[seat]) left the game."
        }
        h.table.seats[seat] = 0
        h.table.names[seat] = ""
        h.table.rematch.removeAll()
        let humansLeft = h.table.seats.contains { $0 != 0 && $0 != kArcadeCPU }
        if !humansLeft {
            arcadeTables[tid] = nil
            broadcast(.arcadeTableGone(tid))
            return
        }
        arcadePush(h)
    }

    func arcadeMove(_ c: Client, _ tid: UInt32, _ m: ArcadeMove) {
        guard let h = arcadeTables[tid], !h.table.open, let seat = h.table.seats.firstIndex(of: c.id),
              h.state.result == -1, h.state.turn == seat, ArcadeRules.legalMoves(h.state).contains(m) else { return }
        ArcadeRules.apply(&h.state, m)
        arcadePush(h)
    }

    func arcadeRematch(_ c: Client, _ tid: UInt32) {
        guard let h = arcadeTables[tid], h.state.result != -1, h.table.seats.contains(c.id) else { return }
        if !h.table.rematch.contains(c.id) { h.table.rematch.append(c.id) }
        let humans = h.table.seats.filter { $0 != 0 && $0 != kArcadeCPU }
        if humans.allSatisfy({ h.table.rematch.contains($0) }), !h.table.open {
            // Swap sides for the new game.
            h.table.seats.swapAt(0, 1)
            h.table.names.swapAt(0, 1)
            h.table.rematch.removeAll()
            h.state = ArcadeRules.new(h.table.kind, seed: hostRNG.next())
        }
        arcadePush(h)
    }

    /// Everyone at the table gets the state their seat may see; everyone in the house gets the table.
    func arcadePush(_ h: ArcadeHostTable) {
        h.table.result = h.state.result
        h.table.turn = h.state.turn
        broadcast(.arcadeTable(h.table))
        for (seat, id) in h.table.seats.enumerated() where id != 0 && id != kArcadeCPU {
            if let c = clients[id] { send(.arcadeState(table: h.table.id, state: ArcadeRules.view(h.state, seat: seat), seat: seat), to: c) }
        }
        for id in h.watchers {
            if let c = clients[id] { send(.arcadeState(table: h.table.id, state: ArcadeRules.view(h.state, seat: -1), seat: -1), to: c) }
        }
        arcadeCPUIfNeeded(h)
    }

    func arcadeCPUIfNeeded(_ h: ArcadeHostTable) {
        guard h.state.result == -1, h.table.seats[h.state.turn] == kArcadeCPU, !h.table.open, !h.cpuScheduled else { return }
        h.cpuScheduled = true
        let tid = h.table.id
        queue.asyncAfter(deadline: .now() + 0.55) { [weak self, weak h] in
            guard let self, let h, self.arcadeTables[tid] === h else { return }
            guard h.state.result == -1, h.table.seats[h.state.turn] == kArcadeCPU else { h.cpuScheduled = false; return }
            // It thinks on other threads (several of them); the house doesn't wait for it.
            let asked = h.state
            let view = ArcadeRules.view(asked, seat: asked.turn)
            var dice = SplitMix64(seed: self.hostRNG.next())
            DispatchQueue.global(qos: .userInitiated).async {
                let m = ArcadeRules.cpuMove(view, rng: &dice)
                self.queue.async {
                    guard self.arcadeTables[tid] === h else { return }
                    h.cpuScheduled = false
                    guard h.state == asked, !h.table.open else { self.arcadeCPUIfNeeded(h); return }   // the game moved on meanwhile
                    let legal = ArcadeRules.legalMoves(asked)
                    if let m = m.flatMap({ legal.contains($0) ? $0 : nil }) ?? legal.first { ArcadeRules.apply(&h.state, m) }   // never leave a game stuck
                    self.arcadePush(h)
                }
            }
        }
    }

    // MARK: Pool

    var poolActive: Bool { poolGames.values.contains { $0.rolling } }

    func poolJoin(_ c: Client, _ item: UInt32) {
        guard let info = c.info, let ri = rooms.firstIndex(where: { $0.id == info.roomID }),
              rooms[ri].items.contains(where: { $0.id == item && $0.kind == .poolTable }) else { return }
        // One table each: a rolling table costs the host real work.
        for other in Array(poolGames.keys) where other != item && poolGames[other]?.info.players.contains(c.id) == true { poolLeave(c.id, other) }
        let g = poolGames[item] ?? PoolGame(item: item, seed: hostRNG.next())
        poolGames[item] = g
        poolRooms[item] = rooms[ri].id
        guard g.join(c.id, name: info.profile.name) else {
            send(.notice("That table's taken. Watch and heckle instead."), to: c)
            send(.poolState(room: rooms[ri].id, info: g.info), to: c)
            return
        }
        broadcast(.poolState(room: rooms[ri].id, info: g.info))
    }

    func poolLeave(_ id: UInt32, _ item: UInt32) {
        guard let g = poolGames[item], let rid = poolRooms[item] else { return }
        g.leave(id)
        if g.info.players.isEmpty {
            poolGames[item] = nil
            poolRooms[item] = nil
            broadcast(.poolGone(room: rid, item: item))
        } else {
            broadcast(.poolState(room: rid, info: g.info))
        }
    }

    func tickPool() {
        guard poolActive else { return }
        struct Job { var item: UInt32; var rid: UInt32; var game: PoolGame; var world: PoolWorld }
        var jobs: [Job] = []
        var solids: [UInt32: [(id: UInt32, lo: SIMD3<Float>, hi: SIMD3<Float>, label: String)]] = [:]     // per room, once
        for (item, g) in poolGames where g.rolling {
            guard let rid = poolRooms[item], let ri = rooms.firstIndex(where: { $0.id == rid }),
                  let table = rooms[ri].items.first(where: { $0.id == item }) else { continue }
            var boxes: [(lo: SIMD3<Float>, hi: SIMD3<Float>, label: String)] = []
            let here = solids[rid] ?? rooms[ri].items.filter { $0.kind.spec.solid }.map { ($0.id, $0.aabb.lo, $0.aabb.hi, $0.kind.spec.label.lowercased()) }
            solids[rid] = here
            for b in here { boxes.append(b.id == item ? (b.lo, SIMD3(b.hi.x, kPoolFeltY - 0.08, b.hi.z), "") : (b.lo, b.hi, b.label)) }
            let sim = simRoom(ri)
            jobs.append(Job(item: item, rid: rid, game: g, world: PoolWorld(
                item: table, roomHalf: sim.half, boxes: boxes,
                people: sim.people.map { ($0.id, SIMD3($0.pose.x, $0.pose.y, $0.pose.z), $0.name) },
                catOwners: sim.people.filter(\.hasCat).map(\.id))))
        }
        // Tables don't know about each other: each gets a core.
        let events = Par.map(jobs.count) { i -> [PoolEvent] in
            let g = jobs[i].game
            var ev: [PoolEvent] = []
            for _ in 0..<8 where g.rolling { ev += g.step(1.0 / 240, world: jobs[i].world) }   // 33 ms at 240 Hz
            return ev
        }
        for (j, ev) in zip(jobs, events) {
            sendRoom(j.rid, Wire.poolFrame(item: j.item, balls: j.game.positions))
            if !ev.isEmpty { broadcast(.poolEvents(room: j.rid, item: j.item, events: ev)) }
            if !j.game.rolling || ev.contains(where: { $0.kind == .catSwat }) { broadcast(.poolState(room: j.rid, info: j.game.info)) }
        }
    }

    // MARK: Chase arenas

    func beginChase(_ rid: UInt32) {
        guard let ri = rooms.firstIndex(where: { $0.id == rid }), let st = races[rid] else { return }
        let grid = NavGrid(room: rooms[ri], clearance: 0.32, cell: 0.3)
        let t = now
        var ch = ChaseHostState(grid: grid, spawns: ArenaGenerator.spawnPoints(rooms[ri], grid: grid), started: t, lastExtra: t)
        let n = min(kLurkerMax, 1 + st.race.participants.count / 2)
        for _ in 0..<n { spawnLurker(&ch, room: rooms[ri]) }
        chases[rid] = ch
        addConsumedBroadcast(rid, [])
        schedulePhysics()
    }

    private func addConsumedBroadcast(_ rid: UInt32, _ consumed: [UInt32]) {
        broadcast(.arenaPickups(room: rid, consumed: consumed, by: 0))
    }

    func spawnLurker(_ ch: inout ChaseHostState, room: Room) {
        // The spawn point farthest from everyone.
        let people = clients.values.compactMap { c -> SIMD2<Float>? in
            guard let i = c.info, i.roomID == room.id else { return nil }
            return SIMD2(i.pose.x, i.pose.z)
        }
        let spot = ch.spawns.max { a, b in
            (people.map { simd_distance($0, a) }.min() ?? 0) < (people.map { simd_distance($0, b) }.min() ?? 0)
        } ?? .zero
        let face = Int.random(in: 0..<kLurkerFaces, using: &hostRNG)
        ch.lurkers.append(.init(id: ch.nextID, face: face, pos: spot, rng: SplitMix64(seed: hostRNG.next())))
        ch.nextID &+= 1
    }

    func endChase(_ rid: UInt32) {
        guard chases.removeValue(forKey: rid) != nil else { return }
        addConsumedBroadcast(rid, [])
    }

    /// Time's up: whoever's still around survived the whole round.
    func survivorsFinish(_ rid: UInt32) {
        guard let ri = rooms.firstIndex(where: { $0.id == rid }), rooms[ri].arena != nil, var st = races[rid] else { return }
        let t = now - st.startTime
        for id in st.race.participants where !st.race.finishers.contains(where: { $0.id == id }) {
            guard let name = clients[id]?.info?.profile.name else { continue }
            st.race.finishers.append(MazeFinisher(id: id, name: name, seconds: t))
            addRecord(ri, MazeRecord(name: name, seconds: t, race: true))
        }
        races[rid] = st
    }

    func tickChases() {
        guard !chases.isEmpty else { return }
        let t = now
        for rid in Array(chases.keys) {
            guard var ch = chases[rid], let st = races[rid], st.race.phase == .running,
                  let ri = rooms.firstIndex(where: { $0.id == rid }) else { chases[rid] = nil; continue }
            let elapsed = t - ch.started
            // Empty stands get a new can after a while.
            let before = ch.consumed.count
            ch.consumed = ch.consumed.filter { $0.value > t }
            if ch.consumed.count != before { broadcast(.arenaPickups(room: rid, consumed: Array(ch.consumed.keys), by: 0)) }
            // More of them as the round goes on.
            if t - ch.lastExtra > kLurkerExtraEvery, ch.lurkers.count < kLurkerMax {
                ch.lastExtra = t
                spawnLurker(&ch, room: rooms[ri])
            }
            let hunted = st.race.participants.compactMap { id -> (UInt32, Pose)? in
                guard !st.race.finishers.contains(where: { $0.id == id }), let i = clients[id]?.info, i.roomID == rid else { return nil }
                return (id, i.pose)
            }
            var caught = Set<UInt32>()
            var catcher: [UInt32: Int] = [:]
            if elapsed >= kChaseGraceSeconds {
                let speed = kLurkerStartSpeed + (kLurkerTopSpeed - kLurkerStartSpeed) * min(Float(elapsed - kChaseGraceSeconds) / kLurkerRampSeconds, 1)
                // Finding a way through the arena is the slow part: one core per lurker.
                let pack = ch.lurkers, grid = ch.grid, half = SIMD2(rooms[ri].width / 2, rooms[ri].depth / 2)
                ch.lurkers = Par.map(pack.count) { i in
                    var l = pack[i]
                    Self.stepLurker(&l, grid: grid, half: half, hunted: hunted, speed: speed, now: t, dt: 1.0 / 30)
                    return l
                }
                for l in ch.lurkers {
                    for (id, pose) in hunted where simd_distance(l.pos, SIMD2(pose.x, pose.z)) < kLurkerCatchRadius && pose.y < 2.0 {
                        caught.insert(id)
                        catcher[id] = l.face
                    }
                }
            }
            chases[rid] = ch
            let pack = ch.lurkers
            sendRoom(rid, Packet(kind: .lurkers) { Wire.dronesPayload(pack.count) { (pack[$0].id, UInt32(pack[$0].face), SIMD3(pack[$0].pos.x, 0, pack[$0].pos.y)) } })
            for id in caught {
                guard let name = clients[id]?.info?.profile.name else { continue }
                let secs = t - st.startTime
                races[rid]!.race.finishers.append(MazeFinisher(id: id, name: name, seconds: secs))
                addRecord(ri, MazeRecord(name: name, seconds: secs, race: true))
                broadcast(.arenaCaught(room: rid, player: id, face: catcher[id] ?? 0))
            }
            if !caught.isEmpty {
                let r = races[rid]!.race
                if r.participants.allSatisfy({ p in r.finishers.contains { $0.id == p } }) { endRace(rid) } else { broadcastRace(rid) }
            }
        }
    }

    static func stepLurker(_ l: inout ChaseHostState.Lurker, grid: NavGrid, half: SIMD2<Float>, hunted: [(UInt32, Pose)], speed: Float, now t: Double, dt: Float) {
        // Crouching quiets you down; sprinting makes you easy to hear.
        var best: (pos: SIMD2<Float>, y: Float, felt: Float)?
        for (_, p) in hunted {
            let at = SIMD2(p.x, p.z)
            let d = simd_distance(at, l.pos) * (p.crouching ? 1.6 : p.sprinting ? 0.8 : 1)
            if best == nil || d < best!.felt { best = (at, p.y, d) }
        }
        let hearing: Float = 14
        var goal: SIMD2<Float>
        if let b = best, b.felt < hearing {
            goal = b.pos
            l.wander = nil
            // Standing on furniture won't save you: at arm's length it just comes up after you.
            if b.y > 0.2, simd_distance(b.pos, l.pos) < 2.0 {
                let d = b.pos - l.pos
                let len = simd_length(d)
                if len > 1e-3 { l.pos += d / len * speed * dt }
                l.path = []
                return
            }
        } else {
            if l.wander == nil || simd_distance(l.wander!, l.pos) < 1 {
                let hw = half.x - 1, hd = half.y - 1
                l.wander = SIMD2(Float.random(in: -hw...hw, using: &l.rng), Float.random(in: -hd...hd, using: &l.rng))
                l.repathAt = 0
            }
            goal = l.wander!
        }
        if t >= l.repathAt {
            l.repathAt = t + 0.45
            if let route = grid.findPath(from: l.pos, to: goal, maxExpansions: 5000) {
                l.path = route.points
            } else if l.wander != nil {
                l.wander = nil
            }
        }
        var left = speed * dt
        while left > 0, let w = l.path.first {
            let d = w - l.pos
            let len = simd_length(d)
            if len <= left {
                l.pos = w
                left -= len
                l.path.removeFirst()
            } else {
                l.pos += d / len * left
                left = 0
            }
        }
        if l.path.isEmpty, best != nil, l.wander == nil, grid.lineFree(l.pos, goal) {
            let d = goal - l.pos
            let len = simd_length(d)
            if len > 1e-3 { l.pos += d / max(len, 1) * min(left + speed * dt, len) }
        }
    }
}

extension SplitMix64 {
    /// Fresh seed material.
    mutating func nextSeed() -> UInt64 { next() }
}
