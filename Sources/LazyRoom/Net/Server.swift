import CryptoKit
import Foundation
import Network
import simd

/// The host. Runs inside whichever Mac pressed "Host". It owns the authoritative copy of the rooms
/// and relays movement.
///
/// Who does what, and where:
///  - `queue` (serial) owns the state below. It decides; it doesn't grind.
///  - Every connection has a queue of its own for decryption, JSON, rate limits and encryption.
///  - 30 times a second while something moves, `physicsTick` freezes what matters into SimRooms
///    and works on toys, drones, pool tables, lurkers and CPU players on all cores at once
///    (Par, Sim.swift), big drone swarms on the GPU if that's faster (GPUSim), then applies the
///    results in order.
///  - Computer opponents think on background threads.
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
        var skipped = Set<UInt32>()     // who's done reading the results
    }
    var races: [UInt32: RaceState] = [:]
    var raceToken = 0

    // Drones (from the drone launcher), by room, oldest first. Simulated here, like toys.
    var swarms: [UInt32: [SimDrone]] = [:]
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
    var stoves: [UInt32: StoveHostState] = [:]
    var baskets: [UInt32: [Ingredient]] = [:]
    var splats: [(room: UInt32, prop: UInt32, target: UInt32)] = []
    var chases: [UInt32: ChaseHostState] = [:]      // room → the round being played
    var lasers: [UInt32: LaserHostState] = [:]      // room → its laser tag match
    var laserToken = 0
    var nextBotID = kFirstBotID
    var parkourRuns: [UInt32: ParkourRun] = [:]     // player → the run they're on
    var cookToken = 0
    var lastEditor: [UInt32: (client: UInt32, time: Double)] = [:]   // furniture → who changed it last
    var thrown: [UInt32: (by: UInt32, time: Double)] = [:]           // toy → who just threw it
    let clockStart = ProcessInfo.processInfo.systemUptime
    private var nextTick: Double = 0
    var hostRNG = SplitMix64(seed: UInt64.random(in: 1...UInt64.max))

    var tickCache: [UInt32: SimRoom] = [:]
    private(set) var lastTickCost: Double = 0       // seconds of work in the latest physics tick

    var now: Double { ProcessInfo.processInfo.systemUptime }

    final class Client {
        let id: UInt32
        let conn: FramedConnection
        var info: PeerInfo?
        var wantedName = ""                 // what they call themselves (see withOwnName)
        var dirty = false
        var vel = SIMD2<Float>(0, 0)        // walking velocity, for kicking balls
        var lastPoseTime: Double = 0
        let address: String
        let gate: Gate
        var admitted = false                // proved they know the house code
        init(id: UInt32, conn: FramedConnection, address: String, gate: Gate) { self.id = id; self.conn = conn; self.address = address; self.gate = gate }

        /// Velocity estimate; zero once the avatar stops sending updates (stopped walking).
        var walkVelocity: SIMD2<Float> {
            ProcessInfo.processInfo.systemUptime - lastPoseTime < 0.15 ? vel : .zero
        }
    }

    /// Decides which of a client's messages get through. Runs on that client's connection queue,
    /// so a flood is turned away there and never takes a turn on the host's. (The lock is for the
    /// moment one connection is closing while its address's next one takes the limits over.)
    final class Gate {
        // Generous for real use, tight enough that a flood can't hurt anyone.
        private var poses = TokenBucket(rate: 90, burst: 180)
        private var messages = TokenBucket(rate: 40, burst: 120)
        private var chats = TokenBucket(rate: 1.5, burst: 6)
        private var pokes = TokenBucket(rate: 0.25, burst: 2)
        private var heavy = TokenBucket(rate: 0.5, burst: 4)        // new maze, start race
        private var roomOps = TokenBucket(rate: 0.5, burst: 6)      // create/delete room
        private var records = TokenBucket(rate: 0.5, burst: 3)      // solo maze times (sent automatically)
        private var settings = TokenBucket(rate: 10, burst: 30)     // room name/size/color (sliders, color pickers)
        private var profiles = TokenBucket(rate: 1, burst: 5)       // each change is broadcast to everyone
        private var shots = TokenBucket(rate: 4, burst: 8)
        private var squeaks = TokenBucket(rate: 4, burst: 10)       // using a toy is heard by the whole room
        private var joins = TokenBucket(rate: 0.2, burst: 6)        // coming online is announced to everyone
        private var big = TokenBucket(rate: 0.5, burst: 6)          // messages the size of a whole room
        var idleSince: Double = 0
        private var violations: Double = 0                          // dropped messages (decaying); too many and they're out
        private var lastViolation: Double = 0
        private let decoder = JSONDecoder()

        enum Verdict { case pose(Pose), message(ClientMsg), dropped, flooding }

        private let lock = NSLock()

        func check(_ kind: FrameKind, _ data: Data) -> Verdict {
            lock.lock()
            defer { lock.unlock() }
            switch kind {
            case .pose:
                guard poses.take() else { return violation() }
                var o = data.startIndex
                guard let p = Wire.readPose(data, at: &o) else { return .dropped }
                return .pose(p.sanitized())
            case .json:
                guard messages.take() else { return violation() }
                // Only a new room is ever big. Anything else that size is there to be slow to read.
                if data.count > 16_384, !data.starts(with: Array(#"{"createRoom""#.utf8)) || !big.take() { return violation(weight: 10) }
                guard let msg = try? decoder.decode(ClientMsg.self, from: data) else { return violation(weight: 10) }
                // Extra limits for messages that notify people or cost real work.
                let ok: Bool
                switch msg {
                case .hello: if joins.take() { ok = true } else { return .flooding }
                case .chat: ok = chats.take()
                case .poke: ok = pokes.take()
                case .setProfile: ok = profiles.take()
                case .createRoom, .deleteRoom: ok = roomOps.take()
                case .mazeSoloTime: ok = records.take()
                case .laserFire: ok = shots.take()
                case .useProp: ok = squeaks.take()
                case .updateRoom, .recallAllDrones, .soloRun, .catAction, .poolShoot, .poolRerack, .poolJoin, .poolLeave,
                     .laserJoin, .laserLeave, .laserGo, .laserEnd, .skipResults, .parkourStart, .parkourEnd: ok = settings.take()
                case .setHouseOptions, .arcadeCreate, .arcadeRematch, .regenMaze, .raceStart, .laserStart, .laserRestart, .laserNewMap, .regenParkour: ok = heavy.take()
                default: ok = true
                }
                return ok ? .message(msg) : violation()
            case .snapshot, .props, .drones, .pool, .lurkers:
                return violation(weight: 5)      // only hosts send these
            }
        }

        /// Counts a dropped message; the count drains at 2 per second, so only a sustained
        /// flood disconnects (an excited honest player never accumulates 300 over a long evening).
        private func violation(weight: Int = 1) -> Verdict {
            let t = ProcessInfo.processInfo.systemUptime
            violations = max(0, violations - (t - lastViolation) * 2) + Double(weight)
            lastViolation = t
            return violations > 300 ? .flooding : .dropped
        }
    }

    // Security
    let code: String
    var pw: SymmetricKey?
    let salt = randomBytes(16)
    var perAddress: [String: Int] = [:]          // open connections per remote address
    var gates: [String: [Gate]] = [:]            // limits of connections that closed: whoever reconnects gets theirs back
    var refusals = 0                             // connections being told no right now
    static let maxRefusals = 24
    var maxWaiting = 32                   // connections that haven't proved they know the code
    var failures: [String: [Double]] = [:]       // recent failed handshakes per address
    var lockedUntil: [String: Double] = [:]
    var maxConnections = 24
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
        var used = Set<UInt32>()
        self.rooms = clean.isEmpty ? Room.defaultHouse() : clean.map { room in
            let r = room.withFreshIDs(avoiding: used.contains)
            used.formUnion(r.items.map(\.id)); used.formUnion(r.props.map(\.id))
            return r
        }
    }

    func start(port: UInt16 = kDefaultPort) {
        queue.async {
            // Stretch the code once (slow on purpose), then open the door.
            guard let pw = HouseCode.stretch(self.code, salt: self.salt) else { self.fail("Couldn't set up encryption."); return }
            self.pw = pw
            // Saved toys may sit where generated rooms put them, a little above the floor.
            for ri in self.rooms.indices { self.wakeResting(inRoom: ri) }
            self.listen(on: port, fallback: true)
        }
    }

    func stop() {
        queue.async {
            self.listener?.cancel()
            self.listener = nil
            for c in self.clients.values { c.conn.closeSoon(nil) }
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
        let lane = DispatchQueue(label: "lazyroom.connection", qos: .userInteractive)
        let fc = FramedConnection(nw, queue: lane, role: .host(pw: pw, salt: salt),
                                  maxInbound: kMaxClientMessage, maxQueued: 8 << 20)
        // Saying no takes a socket for a moment. A thousand a second get no answer at all.
        func refuse() {
            guard refusals < Self.maxRefusals else { nw.cancel(); return }
            refusals += 1
            fc.refuse(.busy)
            queue.asyncAfter(deadline: .now() + 2.1) { [weak self] in self?.refusals -= 1 }
        }
        if let until = lockedUntil[address], until > now { refuse(); return }
        if clients.values.filter(\.admitted).count >= self.maxConnections || perAddress[address, default: 0] >= Self.maxPerAddress { refuse(); return }
        // Places are for people who know the code. Those still at the door wait in a line of their own,
        // and when it's full the one who has stood there longest goes, from the address with the most of them.
        let waiting = clients.values.filter { !$0.admitted }
        if waiting.count >= maxWaiting {
            let crowd = Dictionary(grouping: waiting, by: \.address).mapValues(\.count)
            if let out = waiting.max(by: { (crowd[$0.address]!, $1.id) < (crowd[$1.address]!, $0.id) }) {
                out.conn.closeSoon("making room")
                drop(out.id)
            }
        }
        if lockedUntil.count + failures.count + gates.count > 500 { forgetOldAddresses() }
        let id = nextID
        nextID &+= 1
        if nextID == 0 { nextID = 1 }
        // Leaving and coming back doesn't reset anyone's limits.
        gates[address]?.removeAll { now - $0.idleSince > Self.failureWindow }
        let c = Client(id: id, conn: fc, address: address, gate: gates[address]?.popLast() ?? Gate())
        clients[id] = c
        perAddress[address, default: 0] += 1
        // These run on the connection's queue and hand over to the host's, in order.
        let gate = c.gate
        fc.onFrame = { [weak self, weak c, weak fc] kind, data in
            guard let self, let c else { return }
            switch gate.check(kind, data) {
            case .pose(let p): self.queue.async { if self.clients[c.id] === c { self.handlePose(c, p) } }
            case .message(let m): self.queue.async { if self.clients[c.id] === c { self.handle(c, m) } }
            case .dropped: break
            case .flooding: fc?.close("flooding")
            }
        }
        fc.onReady = { [weak self, weak c] in
            self?.queue.async {
                guard let self, let c, self.clients[c.id] === c else { return }
                c.admitted = true
                if self.clients.values.filter(\.admitted).count > self.maxConnections {
                    self.send(.error("The house is full."), to: c)
                    c.conn.queue.asyncAfter(deadline: .now() + 0.5) { c.conn.close(nil) }
                    self.drop(c.id)
                    return
                }
                // In, so introduce yourself.
                self.queue.asyncAfter(deadline: .now() + 6) { [weak c] in if let c, c.info == nil { c.conn.closeSoon("never said hello") } }
            }
        }
        fc.onClose = { [weak self] _ in self?.queue.async { self?.drop(id) } }
        fc.start()
    }

    func forgetOldAddresses() {
        let t = now
        lockedUntil = lockedUntil.filter { $0.value > t }
        failures = failures.compactMapValues { let f = $0.filter { t - $0 < Self.failureWindow }; return f.isEmpty ? nil : f }
        gates = gates.compactMapValues { let g = $0.filter { t - $0.idleSince < Self.failureWindow }; return g.isEmpty ? nil : g }
    }

    func drop(_ id: UInt32) {
        guard let c = clients.removeValue(forKey: id) else { return }
        perAddress[c.address, default: 1] -= 1
        if perAddress[c.address] == 0 { perAddress[c.address] = nil }
        if c.admitted, gates[c.address, default: []].count < Self.maxPerAddress {
            c.gate.idleSince = now
            gates[c.address, default: []].append(c.gate)
        }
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
        removeDrones(owner: id)
        lastFire[id] = nil
        forgetPlayer(id)
        if let rid = c.info?.roomID { clearReadResults(rid) }
        if c.info != nil { broadcast(.peerLeft(id)) }
        // Whoever was "Alex (2)" only because of them (their own old connection, often) is Alex again.
        for o in clients.values {
            guard let have = o.info?.profile, have.name != o.wantedName else { continue }
            var want = have
            want.name = o.wantedName
            want = withOwnName(want, o)
            if want.name != have.name { o.info!.profile = want; broadcast(.peerUpserted(o.info!)) }
        }
    }

    // MARK: Messages

    func handlePose(_ c: Client, _ new: Pose) {
        guard let old = c.info?.pose else { return }
        let now = self.now
        let dt = Float(now - c.lastPoseTime)
        var v = dt > 0.01 && dt < 0.5 ? SIMD2(new.x - old.x, new.z - old.z) / dt : .zero
        // Teleports, sitting down, being moved by the host and network jitter all look like
        // impossible speeds; nobody sprints faster than 5.5 m/s.
        if simd_length(v) > 8 { v = .zero }
        c.vel = v
        c.lastPoseTime = now
        c.info!.pose = new
        c.dirty = true
        scheduleFlush()
        wakeTouchedProps(by: c)
        trackParkour(c, new)
        laserMoved(c, new)
    }

    func itemRoom(_ id: UInt32) -> Int? { rooms.firstIndex { $0.items.contains { $0.id == id } } }

    /// Two people with the same name couldn't be told apart in chat, invitations or records:
    /// the second one gets a number.
    func withOwnName(_ p: AvatarProfile, _ c: Client) -> AvatarProfile {
        var p = p
        let taken = Set(clients.values.filter { $0 !== c }.compactMap { $0.info?.profile.name.lookalikeKey } + ["computer", "lazyroom", ""])
        if p.name.lookalikeKey.isEmpty { p.name = "Housemate" }
        let base = String(p.name.prefix(15))
        var n = 2
        while taken.contains(p.name.lookalikeKey) { p.name = "\(base) (\(n))"; n += 1 }
        return p
    }

    func handle(_ c: Client, _ msg: ClientMsg) {
        if c.info == nil {
            guard case let .hello(version, profile) = msg else { return }
            guard version == kProtocolVersion else {
                send(.error("Version mismatch: the host runs a different LazyRoom build. Update both copies."), to: c)
                c.conn.queue.asyncAfter(deadline: .now() + 0.5) { c.conn.close(nil) }
                return
            }
            let room = rooms[0]
            c.wantedName = profile.sanitized().name
            let info = PeerInfo(id: c.id, profile: withOwnName(profile.sanitized(), c), roomID: room.id, pose: spawnPose(in: room))
            c.info = info
            let peers = clients.values.compactMap { $0.info } + lasers.values.flatMap { $0.botInfo.values }
            send(.welcome(yourID: c.id, house: houseName, rooms: rooms, peers: peers), to: c)
            send(.houseOptions(options), to: c)
            send(.houseClock(now - clockStart), to: c)
            sendFeatureState(to: c)
            broadcast(.peerUpserted(info), except: c.id)
            for rid in races.keys { send(.mazeRace(room: rid, race: raceSnapshot(rid)), to: c) }
            return
        }

        switch msg {
        case .hello:
            break
        case .setProfile(let p):
            c.wantedName = p.sanitized().name
            c.info!.profile = withOwnName(p.sanitized(), c)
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
            var used = Set(rooms.flatMap { $0.items.map(\.id) + $0.props.map(\.id) })
            used.formUnion(deletedItems)
            var r = room.sanitized().withFreshIDs(avoiding: used.contains)
            r.records = []                // nobody has run it yet, whatever it says
            rooms.append(r)
            broadcast(.roomUpserted(r))   // the creator too: the host's cleaned-up copy is the real one
            wakeResting(inRoom: rooms.count - 1)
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
            cancelLaser(rid)
            removeDrones(room: rid)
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
                guard rooms[i].items.count < kMaxItemsPerRoom, itemRoom(it.id) == nil else {
                    send(.itemRemoved(room: rid, item: it.id), to: c)   // they added it locally; take it back
                    return
                }
                rooms[i].items.append(it)
            }
            // If the host had to adjust it, the sender needs the adjusted version too. So do two
            // people moving the same piece at once: only an echo tells them who went last.
            let contested = lastEditor[it.id].map { $0.client != c.id && now - $0.time < 1.5 } ?? false
            lastEditor[it.id] = (c.id, now)
            broadcast(.itemUpserted(room: rid, item: it), except: it == item && !contested ? c.id : nil)
            wakeResting(inRoom: i)
        case .removeItem(let rid, let itemID):
            guard let i = rooms.firstIndex(where: { $0.id == rid }) else { return }
            if editLock(i) != .none {
                if let existing = rooms[i].items.first(where: { $0.id == itemID }) { send(.itemUpserted(room: rid, item: existing), to: c) }
                return
            }
            if rooms[i].items.contains(where: { $0.id == itemID }) {     // in this room: ids reach no further
                rememberDeleted(itemID)
                forgetItem(itemID)
            }
            rooms[i].items.removeAll { $0.id == itemID }
            broadcast(.itemRemoved(room: rid, item: itemID))   // the sender too, in case someone's edit crossed it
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
            thrown[pid] = (c.id, now)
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
                removeDrones(owner: c.id)   // recall: all your drones power down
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
            guard races[rid] == nil, let ri = rooms.firstIndex(where: { $0.id == rid }), rooms[ri].maze != nil || rooms[ri].arena != nil else { return }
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
            replaceRoom(ri, with: fresh)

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
            // Without the limit, the only ceiling left is what a drone frame can carry.
            while let first = swarms[rid]?.first, swarms[rid]!.count >= (options.unlimitedDrones ? 65_535 : Self.maxDronesPerRoom) { removeDrone(first.id, popped: true) }
            swarms[rid, default: []].append(SimDrone(id: nextDroneID, owner: c.id, pos: o, vel: d * 7))
            nextDroneID &+= 1
            broadcast(.propEvent(room: rid, prop: pid, event: "fire"))
            schedulePhysics()
        case .swatDrone(let id):
            guard let d = swarms[c.info!.roomID]?.first(where: { $0.id == id }) else { return }
            let p = c.info!.pose
            guard simd_distance(d.pos, SIMD3(p.x, p.y + 1.2, p.z)) < 4.5 else { return }
            removeDrone(id, popped: true)

        default:
            handleFeature(c, msg)
        }
    }

    // MARK: Rooms

    /// A new layout for a generated room: same id, everyone inside walks back to the start.
    func replaceRoom(_ ri: Int, with fresh: Room) {
        let old = rooms[ri], rid = old.id
        for p in old.props { moving[p.id] = nil; wokeAt[p.id] = nil }
        for it in old.items { rememberDeleted(it.id); forgetItem(it.id) }   // a late drag of an old wall can't come back
        rooms[ri] = fresh.sanitized()
        removeDrones(room: rid)
        for other in clients.values where other.info?.roomID == rid { other.info!.pose = spawnPose(in: rooms[ri]) }
        broadcast(.roomUpserted(rooms[ri]))
        wakeResting(inRoom: ri)
    }

    /// Moves a client into another room, at its spawn point (the start pad in mazes).
    func move(_ c: Client, to ri: Int) {
        releaseHeld(by: c)
        leftRoom(c)
        leaveRaces(c.id)
        let before = c.info!.roomID
        c.info!.roomID = rooms[ri].id
        clearReadResults(before)
        c.info!.pose = spawnPose(in: rooms[ri])
        c.vel = .zero
        c.lastPoseTime = 0   // the next pose must not count as a jump from here
        broadcast(.peerUpserted(c.info!))
        // Where everyone in there stands right now: poses only go to people in the same room,
        // so what the newcomer knows of someone standing still can be long out of date.
        let rid = rooms[ri].id
        var here = clients.values.compactMap { o -> (UInt32, Pose)? in
            guard o !== c, let i = o.info, i.roomID == rid else { return nil }
            return (o.id, i.pose)
        }
        here += (lasers[rid]?.bots ?? []).map { ($0.id, $0.pose) }
        if !here.isEmpty { c.conn.send(Wire.snapshotFrame(here)) }
        if rooms[ri].parkour != nil { send(.houseClock(now - clockStart), to: c) }
        if lasers[rid] != nil { send(.laserMatch(room: rid, match: laserSnapshot(rid)), to: c) }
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
        for rid in Array(swarms.keys) {
            guard let i = swarms[rid]?.firstIndex(where: { $0.id == id }) else { continue }
            swarms[rid]!.remove(at: i)
            if swarms[rid]!.isEmpty { swarms[rid] = nil }
            broadcast(.droneRemoved(room: rid, drone: id, popped: popped))
            return
        }
    }

    /// All of them, or only a room's, or only a person's.
    func removeDrones(room: UInt32? = nil, owner: UInt32? = nil) {
        dropDrones { rid, d in (room == nil || rid == room) && (owner == nil || d.owner == owner) }
    }

    func dropDrones(_ gone: (UInt32, SimDrone) -> Bool) {
        for rid in Array(swarms.keys) where room(rid) == nil || swarms[rid]!.contains(where: { gone(rid, $0) }) {
            let all = swarms[rid]!
            let keep = all.filter { !gone(rid, $0) }
            swarms[rid] = keep.isEmpty ? nil : keep
            let lost = all.filter { gone(rid, $0) }
            if lost.count <= 200 {
                for d in lost { broadcast(.droneRemoved(room: rid, drone: d.id, popped: true)) }
            } else {
                // Thousands at once: a few pops for show, and one frame with whoever's left.
                for d in lost.prefix(60) { broadcast(.droneRemoved(room: rid, drone: d.id, popped: true)) }
                sendRoom(rid, Wire.dronesFrame(keep))
            }
        }
    }

    func room(_ rid: UInt32) -> Room? { rooms.first { $0.id == rid } }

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
        guard !physicsScheduled, !moving.isEmpty || !swarms.isEmpty || poolActive || !chases.isEmpty || laserActive else { return }
        physicsScheduled = true
        // Counted from the last tick's due time, not from when its work was done: the world runs at
        // the same speed however much there is to compute.
        let t = now
        nextTick = t - nextTick > 0.1 ? t + Self.tickSeconds : nextTick + Self.tickSeconds
        queue.asyncAfter(deadline: .now() + max(0, nextTick - t), qos: .userInteractive) { [weak self] in self?.physicsTick() }
    }

    static let tickSeconds: Double = 1.0 / 30

    /// A room as the physics sees it this tick (built at most once per tick, when first needed).
    func simRoom(_ ri: Int) -> SimRoom {
        let rid = rooms[ri].id
        if let s = tickCache[rid] { return s }
        let people = clients.values.filter { $0.info?.roomID == rid }.sorted { $0.id < $1.id }.map { c in
            SimRoom.Person(id: c.id, pose: c.info!.pose, walk: c.walkVelocity, name: c.info!.profile.name, hasCat: c.info!.profile.cat != nil)
        }
        let s = SimRoom(rooms[ri], people: people)
        tickCache[rid] = s
        return s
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
        tickCache.removeAll(keepingCapacity: true)   // furniture and people have moved since last tick
        let began = now
        tickToys()
        tickDrones()
        tickPool()
        tickChases()
        tickLasers()
        resolveSplats()
        tickCache.removeAll(keepingCapacity: true)
        lastTickCost = now - began
        schedulePhysics()
    }

    func tickToys() {
        guard !moving.isEmpty else { return }
        // Freeze…
        let t = now
        var jobs: [ToyJob] = []
        var worlds: [SimRoom] = []
        var worldOf: [UInt32: Int] = [:]
        thrown = thrown.filter { t - $0.value.time < 0.3 }
        for (ri, r) in rooms.enumerated() where !r.props.isEmpty {
            for p in r.props {
                guard let v = moving[p.id] else { continue }
                guard p.holder == 0 else { moving[p.id] = nil; continue }
                if worldOf[r.id] == nil { worldOf[r.id] = worlds.count; worlds.append(simRoom(ri)) }
                jobs.append(ToyJob(prop: p, vel: v, room: worldOf[r.id]!, thrower: p.kind == .dish ? thrown[p.id]?.by ?? 0 : 0))
            }
        }
        if jobs.count < moving.count { let alive = Set(jobs.map(\.prop.id)); moving = moving.filter { alive.contains($0.key) } }
        // …compute, on every core if there's enough of it…
        let done = Par.map(jobs.count, grain: 12) { i in
            var j = jobs[i]
            for _ in 0..<2 { ToySim.step(&j, 1.0 / 60, room: worlds[j.room]) }
            return j
        }
        // …and apply.
        var updates: [UInt32: [(UInt32, SIMD3<Float>)]] = [:]
        var settled: [(UInt32, Prop)] = []
        for j in done {
            guard let (ri, pi) = findProp(j.prop.id) else { continue }
            let id = j.prop.id, rid = rooms[ri].id
            let moved = simd_distance(rooms[ri].props[pi].pos, j.prop.pos) > 1e-4
            rooms[ri].props[pi].pos = j.prop.pos
            if moved { updates[rid, default: []].append((id, j.prop.pos)) }
            if j.splat != 0 { splats.append((rid, id, j.splat)) }
            if j.resting {
                moving[id] = nil
                let start = wokeAt.removeValue(forKey: id)
                if start == nil || simd_distance(start!, j.prop.pos) > 0.003 { settled.append((rid, rooms[ri].props[pi])) }
            } else {
                moving[id] = j.vel
            }
        }
        for (rid, entries) in updates { sendRoom(rid, Wire.propsFrame(entries)) }
        // Final resting spot goes out reliably (and gets saved by everyone).
        for (rid, p) in settled { broadcast(.propUpserted(room: rid, prop: p)) }
    }

    func tickDrones() {
        for rid in Array(swarms.keys) {
            guard let ri = rooms.firstIndex(where: { $0.id == rid }) else { swarms[rid] = nil; continue }
            if !options.unlimitedDrones {
                while let d = swarms[rid]?.first, d.age > Float(Self.droneLife) { removeDrone(d.id, popped: true) }
            }
            guard var swarm = swarms.removeValue(forKey: rid) else { continue }   // moved out, so it's changed in place
            let world = simRoom(ri)
            DroneSim.tick(&swarm, room: world)
            for d in swarm where d.hit != 0 {
                broadcast(.droneBump(room: rid, target: world.people[Int(d.hit) - 1].id, from: d.owner, dir: SIMD3(d.hitDir.x, 0, d.hitDir.y)))
            }
            swarms[rid] = swarm
            sendRoom(rid, Wire.dronesFrame(swarm))
        }
    }

    func spawnPose(in room: Room) -> Pose {
        let p = room.spawnPoint()
        if room.parkour != nil { return Pose(x: p.x, y: 0, z: p.y, yaw: .pi, flags: 0) }   // facing the course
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
            let alone = entries.count == 1
            for c in clients.values where c.info?.roomID == rid {
                // Don't echo a lone mover's own pose back to them.
                if alone && entries[0].0 == c.id { continue }
                c.conn.send(frame)
            }
        }
    }

    // MARK: Sending

    func send(_ msg: ServerMsg, to c: Client) {
        if let f = Wire.json(msg) { c.conn.send(f) }
    }

    /// To everyone in one room.
    func sendRoom(_ rid: UInt32, _ p: Packet) {
        for c in clients.values where c.info?.roomID == rid { c.conn.send(p) }
    }

    func broadcast(_ msg: ServerMsg, except: UInt32? = nil) {
        guard let f = Wire.json(msg) else { return }   // encode once, send to all
        for c in clients.values where c.info != nil && c.id != except { c.conn.send(f) }
    }
}
