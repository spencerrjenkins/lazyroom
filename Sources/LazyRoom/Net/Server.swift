import CryptoKit
import Foundation
import Network
import simd

/// The host. Runs inside whichever Mac pressed "Host", on its own serial queue.
/// It owns the authoritative copy of the rooms and relays movement.
final class RoomServer {
    let houseName: String
    let queue = DispatchQueue(label: "lazyroom.server", qos: .userInteractive)

    var onReady: ((UInt16) -> Void)?       // main thread
    var onFailure: ((String) -> Void)?     // main thread

    var listener: NWListener?
    var rooms: [Room]
    var clients: [UInt32: Client] = [:]
    var nextID: UInt32 = 1
    var flushScheduled = false
    let decoder = JSONDecoder()
    var moving: [UInt32: SIMD3<Float>] = [:]   // toys in flight / rolling → velocity
    /// Where a toy was when it was nudged awake (not thrown). If it settles where it was,
    /// there's nothing to tell anyone.
    var wokeAt: [UInt32: SIMD3<Float>] = [:]
    /// Furniture ids deleted this session. Someone still dragging a piece when another person
    /// deletes it sends one more update; that must not bring it back (ids are random, never reused).
    var deletedItems = Set<UInt32>()
    var deletedOrder: [UInt32] = []

    func rememberDeleted(_ id: UInt32) {
        guard deletedItems.insert(id).inserted else { return }
        deletedOrder.append(id)
        if deletedOrder.count > 5000 { deletedItems.remove(deletedOrder.removeFirst()) }
    }
    var physicsScheduled = false

    // Maze races, one per room at most.
    struct RaceState {
        var race: MazeRace
        var phaseEnd: Double
        var startTime: Double = 0
        var endTime: Double = 0
        var token: Int
    }
    var races: [UInt32: RaceState] = [:]
    var raceToken = 0

    // Drones (from the drone launcher). Simulated here, like toys.
    struct Drone {
        let id: UInt32
        let room: UInt32
        let owner: UInt32
        var pos: SIMD3<Float>
        var vel: SIMD3<Float>
        let born: Double
        var cooldown: Float      // seconds until it can bump someone again
        var stuck: Float = 0     // time spent pushing against a wall
    }
    var drones: [UInt32: Drone] = [:]
    var nextDroneID: UInt32 = 1
    var lastFire: [UInt32: Double] = [:]
    static let droneLife: Double = 25
    static let maxDronesPerRoom = 10
    /// Settings → Experimental. The wire format still tops out at 65 535 drones per room.
    var options = HouseOptions.load()

    // Feature state (the code lives in Server+*.swift).
    var soloRunners: [UInt32: Set<UInt32>] = [:]    // room → players on a timed solo run
    var arcadeTables: [UInt32: ArcadeHostTable] = [:]
    var nextArcadeID: UInt32 = 1
    var poolGames: [UInt32: PoolGame] = [:]         // by table (furniture id)
    var poolRooms: [UInt32: UInt32] = [:]           // table → room
    var poolFrameSkip = false
    var stoves: [UInt32: StoveHostState] = [:]
    var baskets: [UInt32: [Ingredient]] = [:]
    var splats: [(room: UInt32, prop: UInt32, target: UInt32)] = []
    var chases: [UInt32: ChaseHostState] = [:]      // room → the round being played
    var hostRNG = SplitMix64(seed: UInt64.random(in: 1...UInt64.max))

    var now: Double { ProcessInfo.processInfo.systemUptime }

    final class Client {
        let id: UInt32
        let conn: FramedConnection
        var info: PeerInfo?
        var dirty = false
        var vel = SIMD2<Float>(0, 0)        // walking velocity, for kicking balls
        var lastPoseTime: Double = 0
        let address: String
        // Rate limits. Generous for real use, tight enough that a flood can't hurt anyone.
        var poses = TokenBucket(rate: 90, burst: 180)
        var messages = TokenBucket(rate: 40, burst: 120)
        var chats = TokenBucket(rate: 1.5, burst: 6)
        var pokes = TokenBucket(rate: 0.25, burst: 2)
        var heavy = TokenBucket(rate: 0.5, burst: 4)        // new maze, start race
        var roomOps = TokenBucket(rate: 0.5, burst: 6)      // create/delete room
        var records = TokenBucket(rate: 0.5, burst: 3)      // solo maze times (sent automatically)
        var settings = TokenBucket(rate: 10, burst: 30)     // room name/size/color (sliders, color pickers)
        var profiles = TokenBucket(rate: 1, burst: 5)       // each change is broadcast to everyone
        var violations: Double = 0                          // dropped messages (decaying); too many and they're out
        var lastViolation: Double = 0
        init(id: UInt32, conn: FramedConnection, address: String) { self.id = id; self.conn = conn; self.address = address }

        /// Velocity estimate; zero once the avatar stops sending updates (stopped walking).
        var walkVelocity: SIMD2<Float> {
            ProcessInfo.processInfo.systemUptime - lastPoseTime < 0.15 ? vel : .zero
        }
    }

    // Security
    let code: String
    var pw: SymmetricKey?
    let salt = randomBytes(16)
    var perAddress: [String: Int] = [:]          // open connections per remote address
    var failures: [String: [Double]] = [:]       // recent failed handshakes per address
    var lockedUntil: [String: Double] = [:]
    static let maxConnections = 24
    static let maxPerAddress = 4
    static let maxFailures = 5                   // within failureWindow → locked out
    static let failureWindow: Double = 600
    static let lockout: Double = 600

    /// - code: the house code (normalized); joiners must know it.
    init(houseName: String, rooms: [Room], code: String) {
        // Bonjour names are limited to 63 bytes of UTF-8.
        var name = houseName.limited(40)
        while name.utf8.count > 63 { name.removeLast() }
        self.houseName = name.isEmpty ? "LazyRoom" : name
        self.code = code
        let clean = rooms.prefix(kMaxRooms).map { $0.sanitized().addingMissingStove() }
        self.rooms = clean.isEmpty ? Room.defaultHouse() : Array(clean)
    }

    func start(port: UInt16 = kDefaultPort) {
        queue.async {
            // Stretch the code once (slow on purpose), then open the door.
            guard let pw = HouseCode.stretch(self.code, salt: self.salt) else { self.fail("Couldn't set up encryption."); return }
            self.pw = pw
            self.listen(on: port, fallback: true)
        }
    }

    func stop() {
        queue.async {
            self.listener?.cancel()
            self.listener = nil
            for c in self.clients.values { c.conn.close(nil) }
            self.clients.removeAll()
        }
    }

    func listen(on port: UInt16, fallback: Bool) {
        let l: NWListener
        do {
            let params = Wire.parameters()
            params.prohibitedInterfaceTypes = [.cellular]
            params.allowLocalEndpointReuse = false   // a second LazyRoom on this Mac must not share our port   // never serve over a phone hotspot uplink
            l = try NWListener(using: params, on: port == 0 ? .any : NWEndpoint.Port(rawValue: port)!)
        } catch {
            if fallback { listen(on: 0, fallback: false) } else { fail("Couldn't start hosting: \(error.localizedDescription)") }
            return
        }
        l.service = NWListener.Service(name: houseName, type: kServiceType)
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard let self, let l else { return }
            switch state {
            case .ready:
                let p = l.port?.rawValue ?? port
                DispatchQueue.main.async { self.onReady?(p) }
            case .failed(let err):
                l.cancel()
                if fallback { self.listen(on: 0, fallback: false) } else { self.fail("Hosting stopped: \(err.localizedDescription)") }
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] nw in self?.accept(nw) }
        listener = l
        l.start(queue: queue)
    }

    func fail(_ msg: String) {
        DispatchQueue.main.async { self.onFailure?(msg) }
    }

    // MARK: Connections

    func accept(_ nw: NWConnection) {
        guard let pw else { nw.cancel(); return }
        // Only this Mac and machines on our own Wi-Fi/Ethernet subnets. Anything routed in
        // from elsewhere (VPN, the internet via port forwarding, other subnets) is cut off
        // before a single byte is read.
        let (local, address) = NetUtil.classify(nw.endpoint)
        guard local else { nw.cancel(); return }
        let now = self.now
        failures[address] = failures[address]?.filter { now - $0 < Self.failureWindow }
        let fc = FramedConnection(nw, queue: queue, role: .host(pw: pw, salt: salt),
                                  maxInbound: kMaxClientMessage, maxQueued: 8 << 20)
        if let until = lockedUntil[address], until > now {
            fc.refuse(.busy); return
        }
        if clients.count >= Self.maxConnections || perAddress[address, default: 0] >= Self.maxPerAddress {
            fc.refuse(.busy); return
        }
        let id = nextID
        nextID &+= 1
        if nextID == 0 { nextID = 1 }
        let c = Client(id: id, conn: fc, address: address)
        clients[id] = c
        perAddress[address, default: 0] += 1
        fc.onFrame = { [weak self, weak c] kind, data in
            guard let self, let c else { return }
            self.handle(c, kind, data)
        }
        fc.onClose = { [weak self] _ in self?.drop(id) }
        fc.start()
    }

    func drop(_ id: UInt32) {
        guard let c = clients.removeValue(forKey: id) else { return }
        perAddress[c.address, default: 1] -= 1
        if perAddress[c.address] == 0 { perAddress[c.address] = nil }
        if c.conn.failedAuth {
            // Wrong code (or someone collecting proofs to guess codes offline): count it.
            let now = self.now
            var f = failures[c.address, default: []].filter { now - $0 < Self.failureWindow }
            f.append(now)
            failures[c.address] = f
            if f.count >= Self.maxFailures {
                lockedUntil[c.address] = now + Self.lockout
                failures[c.address] = nil
            }
        }
        releaseHeld(by: c)
        leaveRaces(id)
        removeDrones { $0.owner == id }
        lastFire[id] = nil
        forgetPlayer(id)
        if c.info != nil { broadcast(.peerLeft(id)) }
    }

    // MARK: Messages

    func handle(_ c: Client, _ kind: FrameKind, _ data: Data) {
        switch kind {
        case .pose:
            guard c.info != nil else { return }
            guard c.poses.take() else { violation(c); return }
            var o = data.startIndex
            guard let p = Wire.readPose(data, at: &o) else { return }
            let old = c.info!.pose
            let new = p.sanitized()
            let now = ProcessInfo.processInfo.systemUptime
            let dt = Float(now - c.lastPoseTime)
            var v = dt > 0.01 && dt < 0.5 ? SIMD2(new.x - old.x, new.z - old.z) / dt : .zero
            // Teleports, sitting down, being moved by the host and network jitter all look like
            // impossible speeds; nobody walks faster than ~3.5 m/s.
            if simd_length(v) > 6 { v = .zero }
            c.vel = v
            c.lastPoseTime = now
            c.info!.pose = new
            c.dirty = true
            scheduleFlush()
            wakeTouchedProps(by: c)
        case .json:
            guard c.messages.take() else { violation(c); return }
            guard let msg = try? decoder.decode(ClientMsg.self, from: data) else { violation(c, weight: 10); return }
            // Extra limits for messages that notify people or cost real work.
            switch msg {
            case .chat: guard c.chats.take() else { violation(c); return }
            case .poke: guard c.pokes.take() else { violation(c); return }
            case .setProfile: guard c.profiles.take() else { violation(c); return }
            case .createRoom, .deleteRoom: guard c.roomOps.take() else { violation(c); return }
            case .mazeSoloTime: guard c.records.take() else { violation(c); return }
            case .updateRoom, .setHouseOptions, .recallAllDrones, .soloRun, .catAction, .poolShoot, .poolRerack, .poolJoin, .poolLeave:
                guard c.settings.take() else { violation(c); return }
            case .arcadeCreate, .arcadeRematch: guard c.heavy.take() else { violation(c); return }
            case .regenMaze, .raceStart:
                guard c.heavy.take() else { violation(c); return }
            default: break
            }
            handle(c, msg)
        case .snapshot, .props, .drones, .pool, .lurkers:
            break
        }
    }

    /// Counts a dropped message. Someone who keeps flooding gets disconnected.
    /// Counts a dropped message; the count drains at 2 per second, so only a sustained
    /// flood disconnects (an excited honest player never accumulates 300 over a long evening).
    func violation(_ c: Client, weight: Int = 1) {
        let t = now
        c.violations = max(0, c.violations - (t - c.lastViolation) * 2) + Double(weight)
        c.lastViolation = t
        if c.violations > 300 { c.conn.close("flooding") }
    }

    func handle(_ c: Client, _ msg: ClientMsg) {
        if c.info == nil {
            guard case let .hello(version, profile) = msg else { return }
            guard version == kProtocolVersion else {
                send(.error("Version mismatch: the host runs a different LazyRoom build. Update both copies."), to: c)
                queue.asyncAfter(deadline: .now() + 0.5) { c.conn.close(nil) }
                return
            }
            let room = rooms[0]
            let info = PeerInfo(id: c.id, profile: profile.sanitized(), roomID: room.id, pose: spawnPose(in: room))
            c.info = info
            let peers = clients.values.compactMap { $0.info }
            send(.welcome(yourID: c.id, house: houseName, rooms: rooms, peers: peers), to: c)
            send(.houseOptions(options), to: c)
            sendFeatureState(to: c)
            broadcast(.peerUpserted(info), except: c.id)
            for rid in races.keys { send(.mazeRace(room: rid, race: raceSnapshot(rid)), to: c) }
            return
        }

        switch msg {
        case .hello:
            break
        case .setProfile(let p):
            c.info!.profile = p.sanitized()
            broadcast(.peerUpserted(c.info!))
        case .joinRoom(let rid):
            guard let ri = rooms.firstIndex(where: { $0.id == rid }) else { return }
            move(c, to: ri)
        case .chat(let text):
            let t = text.limited(280)
            guard !t.isEmpty else { return }
            broadcast(.chat(from: c.id, room: c.info!.roomID, text: t))
        case .poke(let target):
            if let t = clients[target], t.info != nil { send(.poked(from: c.id), to: t) }
        case .createRoom(let room):
            guard rooms.count < kMaxRooms, !rooms.contains(where: { $0.id == room.id }) else {
                // The creator already added it locally: take it back, or they'd keep a room nobody else has.
                if !rooms.contains(where: { $0.id == room.id }) { send(.roomRemoved(room.id), to: c) }
                return
            }
            let r = room.sanitized()
            rooms.append(r)
            broadcast(.roomUpserted(r))   // the creator too: the host's cleaned-up copy is the real one
        case .updateRoom(let s):
            guard let i = rooms.firstIndex(where: { $0.id == s.id }) else { return }
            guard editLock(i) != .running else {
                // They already changed it on their side: put it back.
                send(.roomSettings(rooms[i].settings), to: c)
                return
            }
            let before = rooms[i]
            rooms[i].apply(s)
            // Everyone, the sender too: when two people change a room at once, the host's order
            // decides, and the sender must end up with that result rather than its own last value.
            broadcast(.roomSettings(rooms[i].settings))
            // Shrinking pulls furniture and toys inward; only the host does that, and everyone
            // (the sender too) gets the moved pieces.
            for it in rooms[i].items where before.items.first(where: { $0.id == it.id }) != it {
                broadcast(.itemUpserted(room: s.id, item: it))
            }
            for p in rooms[i].props where before.props.first(where: { $0.id == p.id })?.pos != p.pos {
                broadcast(.propUpserted(room: s.id, prop: p))
            }
            // Resizing moves furniture and toys inward: wake toys that may now float or overlap.
            wakeResting(inRoom: i)
        case .deleteRoom(let rid):
            guard rooms.count > 1, let i = rooms.firstIndex(where: { $0.id == rid }) else { return }
            guard editLock(i) != .running else {
                send(.notice("Not while someone's running this course."), to: c)
                return
            }
            for it in rooms[i].items { forgetItem(it.id) }
            rooms.remove(at: i)
            if races.removeValue(forKey: rid) != nil { broadcast(.mazeRace(room: rid, race: nil)) }
            removeDrones { $0.room == rid }
            endChase(rid)
            soloRunners[rid] = nil
            broadcast(.roomRemoved(rid))   // the deleter too: their copy goes only when the host agrees
            // Anyone inside goes to the first room.
            // (move() also drops whatever they held and takes them out of races.)
            for other in clients.values where other.info?.roomID == rid { move(other, to: 0) }
        case .upsertItem(let rid, let item):
            guard let i = rooms.firstIndex(where: { $0.id == rid }) else { return }
            guard !deletedItems.contains(item.id) else {
                send(.itemRemoved(room: rid, item: item.id), to: c)   // too late: it's gone
                return
            }
            let it = rooms[i].clampedIntoRoom(item)
            let existing = rooms[i].items.first { $0.id == it.id }
            if editLock(i) != .none {
                // Mazes and arenas, or a course being run: the only change allowed is flipping an
                // effect on or off. Everything else is put back the way it was on the sender's Mac.
                var same = existing
                same?.on = it.on
                guard let existing, existing.kind.clickToggles, same == it else {
                    if let existing { send(.itemUpserted(room: rid, item: existing), to: c) } else { send(.itemRemoved(room: rid, item: it.id), to: c) }
                    return
                }
            }
            if let j = rooms[i].items.firstIndex(where: { $0.id == it.id }) {
                rooms[i].items[j] = it
            } else {
                guard rooms[i].items.count < kMaxItemsPerRoom else {
                    send(.itemRemoved(room: rid, item: it.id), to: c)   // they added it locally; take it back
                    return
                }
                rooms[i].items.append(it)
            }
            // If the host had to adjust it, the sender needs the adjusted version too.
            broadcast(.itemUpserted(room: rid, item: it), except: it == item ? c.id : nil)
            wakeResting(inRoom: i)
        case .removeItem(let rid, let itemID):
            guard let i = rooms.firstIndex(where: { $0.id == rid }) else { return }
            if editLock(i) != .none {
                if let existing = rooms[i].items.first(where: { $0.id == itemID }) { send(.itemUpserted(room: rid, item: existing), to: c) }
                return
            }
            if rooms[i].items.contains(where: { $0.id == itemID }) { rememberDeleted(itemID) }
            forgetItem(itemID)
            rooms[i].items.removeAll { $0.id == itemID }
            broadcast(.itemRemoved(room: rid, item: itemID), except: c.id)
            wakeResting(inRoom: i)   // anything that was on it falls

        // ---- Toys
        case let .spawnProp(rid, prop):
            guard let ri = rooms.firstIndex(where: { $0.id == rid }), rooms[ri].props.count < kMaxPropsPerRoom,
                  findProp(prop.id) == nil, editLock(ri) == .none, prop.kind != .dish else { return }
            var p = prop
            p.holder = 0
            p = p.sanitized(in: rooms[ri])
            rooms[ri].props.append(p)
            moving[p.id] = .zero               // let it drop / float into place
            broadcast(.propUpserted(room: rid, prop: p))
            schedulePhysics()
        case let .removeProp(rid, pid):
            guard let ri = rooms.firstIndex(where: { $0.id == rid }), rooms[ri].props.contains(where: { $0.id == pid }), editLock(ri) == .none else { return }
            rooms[ri].props.removeAll { $0.id == pid }
            moving[pid] = nil
            broadcast(.propRemoved(room: rid, prop: pid))
        case .grabProp(let pid):
            guard let (ri, pi) = findProp(pid), rooms[ri].id == c.info!.roomID, rooms[ri].props[pi].holder == 0 else { return }
            let me = c.info!.pose
            let p = rooms[ri].props[pi]
            guard simd_distance(SIMD2(p.pos.x, p.pos.z), SIMD2(me.x, me.z)) < 2.6 else { return }
            releaseHeld(by: c)                 // one thing at a time
            rooms[ri].props[pi].holder = c.id
            moving[pid] = nil
            broadcast(.propUpserted(room: rooms[ri].id, prop: rooms[ri].props[pi]))
        case let .throwProp(pid, origin, velocity):
            guard let (ri, pi) = findProp(pid), rooms[ri].props[pi].holder == c.id else { return }
            let me = c.info!.pose
            var o = origin
            if !(o.x.isFinite && o.y.isFinite && o.z.isFinite) || simd_distance(SIMD2(o.x, o.z), SIMD2(me.x, me.z)) > 1.5 {
                o = SIMD3(me.x, 1.2, me.z)
            }
            var v = velocity
            if !(v.x.isFinite && v.y.isFinite && v.z.isFinite) { v = .zero }
            if simd_length(v) > 16 { v = simd_normalize(v) * 16 }
            launch(ri, pi, from: o, velocity: v)
        case .useProp(let pid):
            guard let (ri, pi) = findProp(pid), rooms[ri].props[pi].holder == c.id else { return }
            let me = c.info!.pose
            let fwd = SIMD3<Float>(sin(me.yaw), 0, cos(me.yaw))
            let head = SIMD3<Float>(me.x, me.y + 1.9, me.z)
            switch rooms[ri].props[pi].kind {
            case .umbrella, .sparkler:
                rooms[ri].props[pi].on.toggle()
                broadcast(.propUpserted(room: rooms[ri].id, prop: rooms[ri].props[pi]))
            case .rubberDuck:
                broadcast(.propEvent(room: rooms[ri].id, prop: pid, event: "squeak"))
            case .balloon:
                launch(ri, pi, from: head + fwd * 0.2, velocity: [0, 0.3, 0])
            case .beachBall:
                launch(ri, pi, from: head + fwd * 0.25, velocity: SIMD3(0, 4.5, 0) + fwd * 0.25)
            case .frisbee:
                launch(ri, pi, from: head - [0, 0.7, 0] + fwd * 0.4, velocity: fwd * 4 + SIMD3(0, 1.5, 0))
            case .droneLauncher:
                removeDrones { $0.owner == c.id }   // recall: all your drones power down
            case .dish:
                // Eaten: everyone sees who enjoyed (or regretted) it, then the plate's gone.
                let rid = rooms[ri].id
                broadcast(.propEvent(room: rid, prop: pid, event: "eat"))
                rooms[ri].props.remove(at: pi)
                moving[pid] = nil
                broadcast(.propRemoved(room: rid, prop: pid))
            }

        // ---- Mazes
        case .raceStart(let rid):
            // A finished race (results on screen) doesn't block a new one.
            if races[rid]?.race.phase == .done { cancelRace(rid) }
            guard c.info!.roomID == rid, races[rid] == nil,
                  let ri = rooms.firstIndex(where: { $0.id == rid }), rooms[ri].hasCourse || rooms[ri].arena != nil else { return }
            raceToken += 1
            let race = MazeRace(phase: .lobby, organizer: c.id, organizerName: c.info!.profile.name, participants: [c.id],
                                finishers: [], remaining: kRaceLobbySeconds, elapsed: 0)
            races[rid] = RaceState(race: race, phaseEnd: now + kRaceLobbySeconds, token: raceToken)
            broadcastRace(rid)
            scheduleRacePhase(rid)
        case .raceJoin(let rid):
            guard let st = races[rid], st.race.phase == .lobby, !st.race.participants.contains(c.id),
                  let ri = rooms.firstIndex(where: { $0.id == rid }) else { return }
            if c.info!.roomID != rid { move(c, to: ri) }   // invited from another room: come on over
            guard races[rid] != nil else { return }
            races[rid]!.race.participants.append(c.id)
            broadcastRace(rid)
        case .raceFinish(let rid):
            guard let st = races[rid], st.race.phase == .running, st.race.participants.contains(c.id),
                  !st.race.finishers.contains(where: { $0.id == c.id }), c.info!.roomID == rid,
                  let ri = rooms.firstIndex(where: { $0.id == rid }), nearGoal(c, rooms[ri]) else { return }
            let t = now - st.startTime
            races[rid]!.race.finishers.append(MazeFinisher(id: c.id, name: c.info!.profile.name, seconds: t))
            addRecord(ri, MazeRecord(name: c.info!.profile.name, seconds: t, race: true))
            let r = races[rid]!.race
            if r.participants.allSatisfy({ p in r.finishers.contains { $0.id == p } }) { endRace(rid) } else { broadcastRace(rid) }
        case let .mazeSoloTime(rid, seconds):
            guard c.info!.roomID == rid, seconds.isFinite, seconds >= 2, seconds < 7200,
                  let ri = rooms.firstIndex(where: { $0.id == rid }), nearGoal(c, rooms[ri]) else { return }
            addRecord(ri, MazeRecord(name: c.info!.profile.name, seconds: seconds, race: false))
        case let .regenMaze(rid, size):
            if races[rid]?.race.phase == .done { cancelRace(rid) }
            guard races[rid] == nil, let ri = rooms.firstIndex(where: { $0.id == rid }), rooms[ri].isChallenge else { return }
            if soloRunners[rid]?.contains(where: { $0 != c.id }) == true {
                send(.notice("Someone is on a timed run in here. Wait for them to finish."), to: c)
                return
            }
            let old = rooms[ri]
            var fresh: Room
            if old.arena != nil {
                guard let az = ArenaSize(rawValue: size) else { return }
                fresh = ArenaGenerator.makeRoom(id: rid, name: old.name, size: az)
            } else {
                guard let ms = MazeSize(rawValue: size) else { return }
                fresh = MazeGenerator.makeRoom(id: rid, name: old.name, size: ms)
            }
            fresh.wallColor = old.wallColor
            fresh.floorColor = old.floorColor
            for p in old.props { moving[p.id] = nil }
            for it in old.items { rememberDeleted(it.id); forgetItem(it.id) }   // a late drag of an old wall can't come back
            rooms[ri] = fresh.sanitized()
            removeDrones { $0.room == rid }
            for other in clients.values where other.info?.roomID == rid { other.info!.pose = spawnPose(in: rooms[ri]) }
            broadcast(.roomUpserted(rooms[ri]))   // everyone inside walks back to the new start pad

        // ---- Drones
        case let .fireDrone(pid, origin, dir):
            guard let (ri, pi) = findProp(pid), rooms[ri].props[pi].holder == c.id, rooms[ri].props[pi].kind == .droneLauncher else { return }
            let t = now
            guard t - (lastFire[c.id] ?? 0) >= 0.35 else { return }
            lastFire[c.id] = t
            let me = c.info!.pose
            let fwd = SIMD3<Float>(sin(me.yaw), 0, cos(me.yaw))
            var o = origin
            if !(o.x.isFinite && o.y.isFinite && o.z.isFinite) || simd_distance(o, SIMD3(me.x, me.y + 1.2, me.z)) > 1.6 {
                o = SIMD3(me.x, me.y + 1.3, me.z) + fwd * 0.5
            }
            var d = dir
            d = d.x.isFinite && d.y.isFinite && d.z.isFinite && simd_length(d) > 1e-3 ? simd_normalize(d) : fwd
            let rid = rooms[ri].id
            let inRoom = drones.values.filter { $0.room == rid }.sorted { $0.born < $1.born }
            // Without the limit, the only ceiling left is what a drone frame can carry.
            if inRoom.count >= (options.unlimitedDrones ? 65_535 : Self.maxDronesPerRoom) { removeDrone(inRoom[0].id, popped: true) }
            let drone = Drone(id: nextDroneID, room: rid, owner: c.id, pos: o, vel: d * 7, born: t, cooldown: 0.5)
            nextDroneID &+= 1
            drones[drone.id] = drone
            broadcast(.propEvent(room: rid, prop: pid, event: "fire"))
            schedulePhysics()
        case .swatDrone(let id):
            guard let d = drones[id], d.room == c.info!.roomID else { return }
            let p = c.info!.pose
            guard simd_distance(d.pos, SIMD3(p.x, p.y + 1.2, p.z)) < 4.5 else { return }
            removeDrone(id, popped: true)

        default:
            handleFeature(c, msg)
        }
    }

    // MARK: Rooms

    /// Moves a client into another room, at its spawn point (the start pad in mazes).
    func move(_ c: Client, to ri: Int) {
        releaseHeld(by: c)
        leftRoom(c)
        leaveRaces(c.id)
        c.info!.roomID = rooms[ri].id
        c.info!.pose = spawnPose(in: rooms[ri])
        c.vel = .zero
        c.lastPoseTime = 0   // the next pose must not count as a jump from here
        broadcast(.peerUpserted(c.info!))
        // Where everyone in there stands right now: poses only go to people in the same room,
        // so what the newcomer knows of someone standing still can be long out of date.
        let here = clients.values.compactMap { o -> (UInt32, Pose)? in
            guard o !== c, let i = o.info, i.roomID == rooms[ri].id else { return nil }
            return (o.id, i.pose)
        }
        if !here.isEmpty { c.conn.send(Wire.snapshotFrame(here)) }
    }

    // MARK: Races

    func nearGoal(_ c: Client, _ room: Room) -> Bool {
        guard let g = room.mazeGoal, let p = c.info?.pose else { return false }
        // Generous: the pose we have can be up to ~80 ms old.
        return simd_distance(SIMD2(p.x, p.z), SIMD2(g.x, g.z)) < 2.0
    }

    func addRecord(_ ri: Int, _ r: MazeRecord) {
        rooms[ri].addRecord(r)
        broadcast(.mazeRecords(room: rooms[ri].id, records: rooms[ri].records))
    }

    func raceSnapshot(_ rid: UInt32) -> MazeRace? {
        guard let st = races[rid] else { return nil }
        var r = st.race
        let t = now
        r.remaining = max(0, st.phaseEnd - t)
        switch r.phase {
        case .running: r.elapsed = t - st.startTime
        case .done: r.elapsed = st.endTime - st.startTime
        default: r.elapsed = 0
        }
        return r
    }

    func broadcastRace(_ rid: UInt32) {
        broadcast(.mazeRace(room: rid, race: raceSnapshot(rid)))
    }

    func scheduleRacePhase(_ rid: UInt32) {
        guard let st = races[rid] else { return }
        let token = st.token
        queue.asyncAfter(deadline: .now() + max(0, st.phaseEnd - now)) { [weak self] in self?.advanceRace(rid, token: token) }
    }

    /// lobby → countdown → running → done → (gone)
    func advanceRace(_ rid: UInt32, token: Int) {
        guard var st = races[rid], st.token == token else { return }   // a stale timer
        let t = now
        raceToken += 1
        st.token = raceToken
        switch st.race.phase {
        case .lobby:
            guard !st.race.participants.isEmpty, let ri = rooms.firstIndex(where: { $0.id == rid }) else { cancelRace(rid); return }
            st.race.phase = .countdown
            st.phaseEnd = t + kRaceCountdownSeconds
            // Racers line up on the start pad (each client also puts itself there).
            for id in st.race.participants { if let c = clients[id], c.info?.roomID == rid { c.info!.pose = spawnPose(in: rooms[ri]) } }
        case .countdown:
            st.race.phase = .running
            st.startTime = t
            st.phaseEnd = t + kRaceMaxSeconds
            if rooms.first(where: { $0.id == rid })?.arena != nil { races[rid] = st; beginChase(rid) }
        case .running:
            races[rid] = st
            survivorsFinish(rid)     // arena: whoever's left when the clock runs out made it
            st = races[rid] ?? st
            st.race.phase = .done
            st.endTime = t
            st.phaseEnd = t + kRaceResultsSeconds
            endChase(rid)
        case .done:
            cancelRace(rid)
            return
        }
        races[rid] = st
        broadcastRace(rid)
        scheduleRacePhase(rid)
    }

    func endRace(_ rid: UInt32) {
        guard var st = races[rid], st.race.phase == .running else { return }
        raceToken += 1
        st.token = raceToken
        st.race.phase = .done
        st.endTime = now
        st.phaseEnd = st.endTime + kRaceResultsSeconds
        races[rid] = st
        endChase(rid)
        broadcastRace(rid)
        scheduleRacePhase(rid)
    }

    func cancelRace(_ rid: UInt32) {
        guard races.removeValue(forKey: rid) != nil else { return }
        endChase(rid)
        broadcast(.mazeRace(room: rid, race: nil))
    }

    /// Someone left (the room or the house): take them out of any race.
    func leaveRaces(_ id: UInt32) {
        for (rid, st) in races where st.race.participants.contains(id) {
            races[rid]!.race.participants.removeAll { $0 == id }
            let r = races[rid]!.race
            let allDone = r.participants.allSatisfy { p in r.finishers.contains { $0.id == p } }
            switch r.phase {
            case .lobby, .countdown:
                if r.participants.isEmpty { cancelRace(rid) } else { broadcastRace(rid) }
            case .running:
                if allDone { endRace(rid) } else { broadcastRace(rid) }
            case .done:
                broadcastRace(rid)
            }
        }
    }

    // MARK: Drones

    func removeDrone(_ id: UInt32, popped: Bool) {
        guard let d = drones.removeValue(forKey: id) else { return }
        broadcast(.droneRemoved(room: d.room, drone: id, popped: popped))
    }

    func removeDrones(where pred: (Drone) -> Bool) {
        for d in drones.values where pred(d) { removeDrone(d.id, popped: true) }
    }

    /// Drones chase the nearest person who isn't their owner (or the owner, once
    /// they've been flying a while with nobody else around), buzz around obstacles,
    /// climb over walls they get stuck on, and bounce off whoever they bump.
    func stepDrone(_ d: inout Drone, _ dt: Float, room: Room, time t: Double) -> (target: UInt32, dir: SIMD3<Float>)? {
        let age = Float(t - d.born)
        d.cooldown -= dt
        var best: (id: UInt32, point: SIMD3<Float>, dist: Float)?
        for pass in 0..<2 {
            for c in clients.values {
                guard let info = c.info, info.roomID == room.id else { continue }
                if pass == 0 && c.id == d.owner { continue }
                if pass == 1 && c.id != d.owner { continue }
                let head = SIMD3(info.pose.x, info.pose.y + 1.15, info.pose.z)
                let dist = simd_distance(head, d.pos)
                if best == nil || dist < best!.dist { best = (c.id, head, dist) }
            }
            if best != nil || age < 2.5 { break }   // only come back for the owner after a while
        }
        let seed = Float(d.id % 1000)
        var desired = SIMD3<Float>(0, 0.3 * sin(age * 2 + seed), 0)
        if let b = best { desired = (b.point - d.pos) / max(b.dist, 1e-3) * 4.2 }
        // Wobble, so they buzz around instead of gliding.
        desired += SIMD3(sin(age * 7.3 + seed), 0.6 * sin(age * 5.1 + seed * 1.7), cos(age * 6.7 + seed * 0.9)) * 0.9
        if d.stuck > 0.25 { desired.y = 3 }   // stuck behind a wall: go over it (maze walls stop short of the ceiling)
        d.vel += (desired - d.vel) * min(1, 2.8 * dt)
        let before = d.pos
        d.pos += d.vel * dt

        let r: Float = 0.22
        let hx = room.width / 2 - r, hz = room.depth / 2 - r
        if d.pos.x < -hx { d.pos.x = -hx; d.vel.x = abs(d.vel.x) * 0.6 } else if d.pos.x > hx { d.pos.x = hx; d.vel.x = -abs(d.vel.x) * 0.6 }
        if d.pos.z < -hz { d.pos.z = -hz; d.vel.z = abs(d.vel.z) * 0.6 } else if d.pos.z > hz { d.pos.z = hz; d.vel.z = -abs(d.vel.z) * 0.6 }
        if d.pos.y < 0.35 { d.pos.y = 0.35; d.vel.y = abs(d.vel.y) * 0.6 } else if d.pos.y > kWallHeight - r { d.pos.y = kWallHeight - r; d.vel.y = -abs(d.vel.y) * 0.4 }
        for bb in solidBoxes(room) {
            let c = simd_clamp(d.pos, bb.lo, bb.hi)
            let off = d.pos - c
            let dist = simd_length(off)
            guard dist < r else { continue }
            let nrm: SIMD3<Float> = dist > 1e-5 ? off / dist : SIMD3(0, 1, 0)
            d.pos = (dist > 1e-5 ? c : SIMD3(d.pos.x, bb.hi.y, d.pos.z)) + nrm * r
            let vn = simd_dot(d.vel, nrm)
            if vn < 0 { d.vel -= 1.5 * vn * nrm }
        }
        let wanted = simd_length(SIMD2(desired.x, desired.z))
        let moved = simd_length(SIMD2(d.pos.x - before.x, d.pos.z - before.z)) / max(dt, 1e-4)
        if wanted > 2 && moved < 1.0 { d.stuck += dt } else { d.stuck = max(0, d.stuck - dt * 0.5) }

        if let b = best, d.cooldown <= 0, simd_distance(d.pos, b.point) < 0.5 {
            var dir = b.point - d.pos
            dir.y = 0
            dir = simd_length(dir) > 1e-3 ? simd_normalize(dir) : SIMD3(1, 0, 0)
            d.vel = -dir * 3.5 + SIMD3(0, 2, 0)
            d.cooldown = 1.0
            return (b.id, dir)
        }
        return nil
    }

    // MARK: Toys

    func findProp(_ id: UInt32) -> (Int, Int)? {
        for (ri, r) in rooms.enumerated() {
            if let pi = r.props.firstIndex(where: { $0.id == id }) { return (ri, pi) }
        }
        return nil
    }

    func launch(_ ri: Int, _ pi: Int, from o: SIMD3<Float>, velocity v: SIMD3<Float>) {
        rooms[ri].props[pi].holder = 0
        rooms[ri].props[pi].pos = o
        rooms[ri].props[pi] = rooms[ri].props[pi].sanitized(in: rooms[ri])
        moving[rooms[ri].props[pi].id] = v
        wokeAt[rooms[ri].props[pi].id] = nil
        broadcast(.propUpserted(room: rooms[ri].id, prop: rooms[ri].props[pi]))
        schedulePhysics()
    }

    /// Drops whatever a client is holding in front of them (they left, changed rooms, grabbed something else).
    func releaseHeld(by c: Client) {
        guard let info = c.info else { return }
        let fwd = SIMD3<Float>(sin(info.pose.yaw), 0, cos(info.pose.yaw))
        for ri in rooms.indices {
            for pi in rooms[ri].props.indices where rooms[ri].props[pi].holder == c.id {
                launch(ri, pi, from: SIMD3(info.pose.x, 1.0, info.pose.z) + fwd * 0.45, velocity: fwd * 0.5)
            }
        }
    }

    /// Walking into a resting toy starts simulating it, so the physics step can kick it.
    func wakeTouchedProps(by c: Client) {
        guard let info = c.info, let ri = rooms.firstIndex(where: { $0.id == info.roomID }) else { return }
        var woke = false
        let walking = simd_length(c.walkVelocity) > 0.05
        for p in rooms[ri].props where p.holder == 0 && moving[p.id] == nil {
            let d = simd_distance(SIMD2(p.pos.x, p.pos.z), SIMD2(info.pose.x, info.pose.z))
            // Physics leaves a toy exactly at reach (r + 0.3) from whoever pushed it; only wake it
            // when someone actually walks into it (or lands right on top of it), or every pose
            // from a person standing next to it would wake it again.
            let reach = p.kind.phys.radius + 0.3
            if p.pos.y < info.pose.y + 1.8 && p.pos.y > info.pose.y - p.kind.phys.radius && (d < reach - 0.15 || (walking && d < reach - 0.005)) {
                moving[p.id] = .zero
                wokeAt[p.id] = p.pos
                woke = true
            }
        }
        if woke { schedulePhysics() }
    }

    /// After furniture changes: resting toys that may have lost their support (or now overlap
    /// something) get simulated again. Quietly: if they don't move, nothing is sent.
    func wakeResting(inRoom ri: Int) {
        var woke = false
        for p in rooms[ri].props where p.holder == 0 && moving[p.id] == nil {
            moving[p.id] = .zero
            wokeAt[p.id] = p.pos
            woke = true
        }
        if woke { schedulePhysics() }
    }

    /// Runs only while something is moving: 60 Hz physics, 30 Hz position broadcasts.
    func schedulePhysics() {
        guard !physicsScheduled, !moving.isEmpty || !drones.isEmpty || poolActive || !chases.isEmpty else { return }
        physicsScheduled = true
        queue.asyncAfter(deadline: .now() + .milliseconds(33)) { [weak self] in self?.physicsTick() }
    }

    /// Solid furniture boxes per room, built once per physics tick (a large maze has ~480 pieces,
    /// and looking each one up in the catalog on every toy substep added up to millions a second).
    var tickBoxes: [UInt32: [(lo: SIMD3<Float>, hi: SIMD3<Float>)]] = [:]

    func solidBoxes(_ room: Room) -> [(lo: SIMD3<Float>, hi: SIMD3<Float>)] {
        if let b = tickBoxes[room.id] { return b }
        let b = room.items.filter { $0.kind.spec.solid }.map(\.aabb)
        tickBoxes[room.id] = b
        return b
    }

    /// Test support (--uxtest): what the host itself believes about a toy and a piece of furniture.
    func debugPose(of id: UInt32) -> String {
        queue.sync {
            guard let c = clients[id], let i = c.info else { return "no such client" }
            return String(format: "server has (%.2f, %.2f) room %u", i.pose.x, i.pose.z, i.roomID)
        }
    }

    func debugDescribe(prop pid: UInt32, item iid: UInt32, reply: @escaping (String) -> Void) {
        queue.async {
            var out = "host: "
            if let (ri, pi) = self.findProp(pid) {
                let p = self.rooms[ri].props[pi]
                out += String(format: "toy at (%.2f, %.2f, %.2f) holder %u moving=%@ wokeAt=%@ room %u",
                              p.pos.x, p.pos.y, p.pos.z, p.holder, self.moving[pid].map { "\($0)" } ?? "no",
                              self.wokeAt[pid].map { "\($0)" } ?? "no", self.rooms[ri].id)
                if let it = self.rooms[ri].items.first(where: { $0.id == iid }) {
                    let bb = it.aabb
                    out += String(format: "; item box (%.2f…%.2f, %.2f…%.2f, %.2f…%.2f)", bb.lo.x, bb.hi.x, bb.lo.y, bb.hi.y, bb.lo.z, bb.hi.z)
                    let inside = p.pos.x > bb.lo.x + 0.02 && p.pos.x < bb.hi.x - 0.02 && p.pos.y > bb.lo.y + 0.02 && p.pos.y < bb.hi.y - 0.02
                        && p.pos.z > bb.lo.z + 0.02 && p.pos.z < bb.hi.z - 0.02
                    out += inside ? " inside=yes" : " inside=no"
                } else { out += "; item not in that room on the host" }
            } else { out += "toy unknown to host" }
            DispatchQueue.main.async { reply(out) }
        }
    }

    func physicsTick() {
        physicsScheduled = false
        tickBoxes.removeAll(keepingCapacity: true)   // furniture may have changed since last tick
        var updates: [UInt32: [(UInt32, SIMD3<Float>)]] = [:]
        var settled: [(UInt32, Prop)] = []
        for (id, v0) in moving {
            guard let (ri, pi) = findProp(id), rooms[ri].props[pi].holder == 0 else { moving[id] = nil; continue }
            var p = rooms[ri].props[pi]
            var v = v0
            var resting = false
            for _ in 0..<2 { resting = step(&p, &v, 1.0 / 60, room: rooms[ri]) }
            let moved = simd_distance(rooms[ri].props[pi].pos, p.pos) > 1e-4
            rooms[ri].props[pi].pos = p.pos
            if moved { updates[rooms[ri].id, default: []].append((id, p.pos)) }
            if resting {
                moving[id] = nil
                let start = wokeAt.removeValue(forKey: id)
                if start == nil || simd_distance(start!, p.pos) > 0.003 {
                    settled.append((rooms[ri].id, rooms[ri].props[pi]))
                }
            } else {
                moving[id] = v
            }
        }
        for (rid, entries) in updates {
            let f = Wire.propsFrame(entries)
            for c in clients.values where c.info?.roomID == rid { c.conn.send(f) }
        }
        // Final resting spot goes out reliably (and gets saved by everyone).
        for (rid, p) in settled { broadcast(.propUpserted(room: rid, prop: p)) }

        if !drones.isEmpty {
            let t = now
            var byRoom: [UInt32: [(id: UInt32, owner: UInt32, pos: SIMD3<Float>)]] = [:]
            for id in Array(drones.keys) {
                guard var d = drones[id] else { continue }
                guard options.unlimitedDrones || t - d.born < Self.droneLife, let room = rooms.first(where: { $0.id == d.room }) else { removeDrone(id, popped: true); continue }
                for _ in 0..<2 {
                    if let hit = stepDrone(&d, 1.0 / 60, room: room, time: t) {
                        broadcast(.droneBump(room: d.room, target: hit.target, from: d.owner, dir: hit.dir))
                    }
                }
                drones[id] = d
                byRoom[d.room, default: []].append((d.id, d.owner, d.pos))
            }
            for (rid, entries) in byRoom {
                let f = Wire.dronesFrame(entries)
                for c in clients.values where c.info?.roomID == rid { c.conn.send(f) }
            }
        }
        tickPool()
        tickChases()
        resolveSplats()
        schedulePhysics()
    }

    /// One physics step for a free toy. Returns true once it has come to rest.
    /// Fast toys are moved in several smaller steps, so they can't pass through thin maze
    /// walls or end up inside furniture.
    func step(_ p: inout Prop, _ v: inout SIMD3<Float>, _ dt: Float, room: Room) -> Bool {
        let r = p.kind.phys.radius
        let n = max(1, min(10, Int((simd_length(v) * dt / (r * 0.8)).rounded(.up))))
        var resting = false
        for _ in 0..<n { resting = substep(&p, &v, dt / Float(n), room: room) }
        return resting
    }

    static let maxToySpeed: Float = 20

    func substep(_ p: inout Prop, _ v: inout SIMD3<Float>, _ dt: Float, room: Room) -> Bool {
        let ph = p.kind.phys
        let r = ph.radius
        if ph.buoyancy > 0 { v.y += ph.buoyancy * dt } else { v.y -= ph.gravity * dt }
        v *= max(0, 1 - ph.drag * dt)
        let prev = p.pos
        p.pos += v * dt
        var supported = false

        // People first: toys bounce off avatars, and walking into one kicks it. (Walls and
        // furniture come after, so a kick can never push a toy through them.)
        for c in clients.values {
            guard let info = c.info, info.roomID == room.id else { continue }
            let a = SIMD2(info.pose.x, info.pose.z)
            var d = SIMD2(p.pos.x, p.pos.z) - a
            let dist = simd_length(d)
            let reach = r + 0.3
            guard dist < reach, p.pos.y < info.pose.y + 1.75 + r, p.pos.y > info.pose.y - r else { continue }
            // A flung plate of food ends where it lands.
            if p.kind == .dish, simd_length(v) > 3.5, !splats.contains(where: { $0.prop == p.id }) {
                splats.append((room.id, p.id, c.id))
            }
            d = dist > 1e-4 ? d / dist : SIMD2(1, 0)
            p.pos.x = a.x + d.x * reach
            p.pos.z = a.y + d.y * reach
            let vh = SIMD2(v.x, v.z)
            let rel = simd_dot(vh - c.walkVelocity, d)
            if rel < 0 {
                let nv = vh - (1 + ph.restitution) * rel * d
                v.x = nv.x; v.z = nv.y
                if ph.buoyancy == 0 && p.kind == .beachBall { v.y += min(-rel, 4) * 0.4 }
            }
        }

        if p.pos.y < r {
            p.pos.y = r
            if v.y < 0 { v.y = -v.y * ph.restitution; if v.y < 0.5 { v.y = 0 } }
            if ph.buoyancy == 0 { supported = true }
        }
        let top = kWallHeight - r
        if p.pos.y > top {
            p.pos.y = top
            if v.y > 0 { v.y = ph.buoyancy > 0 ? 0 : -v.y * ph.restitution }
            if ph.buoyancy > 0 { supported = true }
        }

        // Furniture boxes: bounce off sides, land on tops. Repeated, because getting out of one
        // box can put a toy into its neighbor (a counter next to the fridge).
        for _ in 0..<3 {
        var touchedAny = false
        for bb in solidBoxes(room) {
            let c = simd_clamp(p.pos, bb.lo, bb.hi)
            let d = p.pos - c
            let dist = simd_length(d)
            guard dist < r else { continue }
            var nrm: SIMD3<Float>
            if dist > 1e-5 {
                nrm = d / dist
                p.pos = c + nrm * r
            } else if prev.y >= bb.hi.y - 1e-3 {
                // The center got inside from above: it lands on top.
                nrm = SIMD3(0, 1, 0)
                p.pos.y = bb.hi.y + r
            } else {
                // Inside from the side: leave through the face it came in by (else the nearest face),
                // but only to a spot that's in the room (furniture usually stands against a wall) and
                // not inside the next piece of furniture (a counter beside the fridge would otherwise
                // pass the toy back and forth forever). Nowhere free: it ends up on top.
                let boxes = solidBoxes(room)
                let hx = room.width / 2 - r, hz = room.depth / 2 - r
                func free(_ q: SIMD3<Float>) -> Bool {
                    guard abs(q.x) <= hx + 1e-3, abs(q.z) <= hz + 1e-3 else { return false }
                    return !boxes.contains { b in all(q .> b.lo - 1e-4) && all(q .< b.hi + 1e-4) }
                }
                let exits: [(Float, SIMD3<Float>)] = [
                    (p.pos.x - bb.lo.x, SIMD3(-1, 0, 0)), (bb.hi.x - p.pos.x, SIMD3(1, 0, 0)),
                    (p.pos.z - bb.lo.z, SIMD3(0, 0, -1)), (bb.hi.z - p.pos.z, SIMD3(0, 0, 1)),
                ]
                let open = exits.filter { free(p.pos + $0.1 * ($0.0 + r)) }
                let fromSide = open.filter { e in
                    (e.1.x < 0 && prev.x < bb.lo.x) || (e.1.x > 0 && prev.x > bb.hi.x) ||
                    (e.1.z < 0 && prev.z < bb.lo.z) || (e.1.z > 0 && prev.z > bb.hi.z)
                }
                if let e = (fromSide.isEmpty ? open : fromSide).min(by: { $0.0 < $1.0 }) {
                    nrm = e.1
                    p.pos += nrm * (e.0 + r)
                } else {
                    nrm = SIMD3(0, 1, 0)
                    // On top of the tallest piece under it, so it doesn't land inside a neighbor.
                    let tops = boxes.filter { p.pos.x > $0.lo.x && p.pos.x < $0.hi.x && p.pos.z > $0.lo.z && p.pos.z < $0.hi.z }.map(\.hi.y)
                    p.pos.y = min(kWallHeight - r, max(bb.hi.y, tops.max() ?? bb.hi.y) + r)
                }
            }
            let vn = simd_dot(v, nrm)
            if vn < 0 {
                v -= (1 + ph.restitution) * vn * nrm
                if nrm.y > 0.7 && v.y < 0.5 { v.y = 0 }
            }
            if nrm.y > 0.7 && ph.buoyancy == 0 { supported = true }
            touchedAny = true
        }
        if !touchedAny { break }
        }
        // Squeezed between pieces that keep passing it back: it ends up on top of the tallest.
        let under = solidBoxes(room).filter { all(p.pos .> $0.lo) && all(p.pos .< $0.hi) }
        if let top = under.map(\.hi.y).max() {
            let tops = solidBoxes(room).filter { p.pos.x > $0.lo.x && p.pos.x < $0.hi.x && p.pos.z > $0.lo.z && p.pos.z < $0.hi.z }.map(\.hi.y)
            p.pos.y = min(kWallHeight - r, max(top, tops.max() ?? top) + r)
            if v.y < 0 { v.y = 0 }
            if ph.buoyancy == 0 { supported = true }
        }

        // Room walls last: nothing ends up outside the room.
        let hx = room.width / 2 - r, hz = room.depth / 2 - r
        if p.pos.x < -hx { p.pos.x = -hx; v.x = abs(v.x) * ph.restitution } else if p.pos.x > hx { p.pos.x = hx; v.x = -abs(v.x) * ph.restitution }
        if p.pos.z < -hz { p.pos.z = -hz; v.z = abs(v.z) * ph.restitution } else if p.pos.z > hz { p.pos.z = hz; v.z = -abs(v.z) * ph.restitution }

        let speed = simd_length(v)
        if !speed.isFinite { v = .zero } else if speed > Self.maxToySpeed { v *= Self.maxToySpeed / speed }

        if supported {
            let f = max(0, 1 - ph.friction * dt)
            v.x *= f; v.z *= f
        }
        return supported && simd_length(v) < 0.06
    }

    func spawnPose(in room: Room) -> Pose {
        let p = room.spawnPoint()
        // On a start pad, face into the maze; elsewhere, any direction.
        let yaw = room.mazeStart.map { $0.angle } ?? Float.random(in: -.pi ... .pi)
        return Pose(x: p.x, y: 0, z: p.y, yaw: yaw, flags: 0)
    }

    // MARK: Movement relay

    /// Coalesces pose updates: at most one snapshot per room every 30 ms, and
    /// nothing at all (no timer) while nobody moves.
    func scheduleFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        queue.asyncAfter(deadline: .now() + .milliseconds(30)) { [weak self] in self?.flush() }
    }

    func flush() {
        flushScheduled = false
        var byRoom: [UInt32: [(UInt32, Pose)]] = [:]
        for c in clients.values where c.dirty {
            c.dirty = false
            if let info = c.info { byRoom[info.roomID, default: []].append((c.id, info.pose)) }
        }
        for (rid, entries) in byRoom {
            let frame = Wire.snapshotFrame(entries)
            for c in clients.values where c.info?.roomID == rid {
                // Don't echo a lone mover's own pose back to them.
                if entries.count == 1 && entries[0].0 == c.id { continue }
                c.conn.send(frame)
            }
        }
    }

    // MARK: Sending

    func send(_ msg: ServerMsg, to c: Client) {
        if let f = Wire.json(msg) { c.conn.send(f) }
    }

    func broadcast(_ msg: ServerMsg, except: UInt32? = nil) {
        guard let f = Wire.json(msg) else { return }   // encode once, send to all
        for c in clients.values where c.info != nil && c.id != except { c.conn.send(f) }
    }
}
