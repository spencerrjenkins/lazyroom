import CryptoKit
import Foundation
import Network
import simd

// Wire format, hand-rolled on top of TCP. Everything below travels inside the encrypted,
// authenticated channel set up by FramedConnection (see Crypto.swift):
//
//   message = u8 kind | payload
//   kind 1  = JSON control message (rare: joins, chat, room edits)
//   kind 2  = binary pose (client -> host, hot path, 17 bytes)
//   kind 3  = binary snapshot (host -> clients, hot path, 2 + 21*n bytes)
//
// Movement never touches JSON; only infrequent events do.

enum FrameKind: UInt8 {
    case json = 1
    case pose = 2
    case snapshot = 3
    case props = 4      // host -> clients: positions of flying/rolling toys (2 + 16*n bytes)
    case drones = 5     // host -> clients: drone positions (2 + 20*n bytes: id, owner, xyz)
    case pool = 6       // host -> clients: balls of a pool table in play (5 + 14*n bytes)
    case lurkers = 7    // host -> clients: chase arena monsters (same layout as drones: id, face, xyz)
}

let kMaxClientMessage = 1 << 20      // host accepts at most 1 MB per message (a big maze room is ~60 KB)
let kMaxHostMessage = 16 << 20       // joiners accept up to 16 MB (the welcome carries every room)

enum ClientMsg: Codable {
    case hello(version: Int, profile: AvatarProfile)
    case setProfile(AvatarProfile)
    case joinRoom(UInt32)
    case chat(String)
    case poke(UInt32)
    case createRoom(Room)
    case updateRoom(RoomSettings)
    case deleteRoom(UInt32)
    case upsertItem(room: UInt32, item: RoomItem)
    case removeItem(room: UInt32, item: UInt32)
    case spawnProp(room: UInt32, prop: Prop)
    case removeProp(room: UInt32, prop: UInt32)
    case grabProp(UInt32)
    case throwProp(UInt32, origin: SIMD3<Float>, velocity: SIMD3<Float>)
    case useProp(UInt32)
    // Mazes
    case raceStart(UInt32)                       // room
    case raceJoin(UInt32)
    case raceFinish(UInt32)
    case mazeSoloTime(room: UInt32, seconds: Double)
    case regenMaze(room: UInt32, size: Int)
    // Drones
    case fireDrone(UInt32, origin: SIMD3<Float>, dir: SIMD3<Float>)   // launcher prop id
    case swatDrone(UInt32)
    // House options (Settings → Experimental)
    case setHouseOptions(HouseOptions)
    case recallAllDrones
    // A solo run on a course started/stopped (a run in progress locks the course for editing)
    case soloRun(room: UInt32, running: Bool)
    // Computers
    case arcadeCreate(kind: ArcadeKind, cpu: Bool, invite: UInt32?)
    case arcadeJoin(UInt32)
    case arcadeWatch(UInt32)
    case arcadeLeave(UInt32)
    case arcadeMove(UInt32, ArcadeMove)
    case arcadeResign(UInt32)
    case arcadeRematch(UInt32)
    // Pool
    case poolJoin(item: UInt32)
    case poolLeave(item: UInt32)
    case poolShoot(item: UInt32, angle: Float, power: Float, elevation: Float)
    case poolRerack(item: UInt32)
    // Cooking
    case cookTake(Ingredient)
    case cookDiscard(Ingredient)
    case cookChop(Ingredient)
    case cookAdd(stove: UInt32, Ingredient)
    case cookEmpty(stove: UInt32)
    case cookStart(stove: UInt32)
    case cookServe(stove: UInt32)
    // Cats
    case catAction(owner: UInt32, action: String)
    // Chase arenas
    case arenaPickup(room: UInt32, item: UInt32)
    // Laser tag
    case laserStart(UInt32, LaserConfig)         // room
    case laserJoin(UInt32, team: Int?)
    case laserLeave(UInt32)
    case laserGo(UInt32)                         // don't wait out the lobby
    case laserFire(UInt32, origin: SIMD3<Float>, dir: SIMD3<Float>)
    case laserNewMap(UInt32)
    case laserEnd(UInt32)                        // the organizer: it's over, for everyone
    case laserRestart(UInt32)                    // same people, same map, from zero
    // Races, chases and laser tag: done reading the results
    case skipResults(UInt32)
    // Parkour
    case parkourStart(UInt32)
    case parkourEnd(UInt32, meters: Float)
    case regenParkour(UInt32, ParkourInfo)
}

enum ServerMsg: Codable {
    case welcome(yourID: UInt32, house: String, rooms: [Room], peers: [PeerInfo])
    case roomUpserted(Room)
    case roomRemoved(UInt32)
    case roomSettings(RoomSettings)                // name/size/colors changed (items are adjusted the same way everywhere)
    case itemUpserted(room: UInt32, item: RoomItem)
    case itemRemoved(room: UInt32, item: UInt32)
    case peerUpserted(PeerInfo)
    case peerLeft(UInt32)
    case chat(from: UInt32, room: UInt32, text: String)
    case poked(from: UInt32)
    case propUpserted(room: UInt32, prop: Prop)
    case propRemoved(room: UInt32, prop: UInt32)
    case propEvent(room: UInt32, prop: UInt32, event: String)
    case mazeRace(room: UInt32, race: MazeRace?)
    case mazeRecords(room: UInt32, records: [MazeRecord])
    case droneRemoved(room: UInt32, drone: UInt32, popped: Bool)
    case droneBump(room: UInt32, target: UInt32, from: UInt32, dir: SIMD3<Float>)
    case error(String)
    case notice(String)                            // something a player should read in the chat
    case houseOptions(HouseOptions)
    case soloRunners(room: UInt32, ids: [UInt32])  // who's on a timed run right now
    // Computers
    case arcadeTable(ArcadeTable)
    case arcadeTableGone(UInt32)
    case arcadeState(table: UInt32, state: ArcadeState, seat: Int)
    case arcadeInvite(table: UInt32, from: UInt32)
    // Pool
    case poolState(room: UInt32, info: PoolInfo)
    case poolGone(room: UInt32, item: UInt32)
    case poolEvents(room: UInt32, item: UInt32, events: [PoolEvent])
    // Cooking
    case basket([Ingredient])
    case stove(room: UInt32, item: UInt32, state: StoveState?)
    case propSplat(room: UInt32, target: UInt32, dish: Dish?)
    // Cats
    case catEvent(room: UInt32, owner: UInt32, by: UInt32, action: String)
    // Chase arenas
    case arenaCaught(room: UInt32, player: UInt32, face: Int)
    case arenaPickups(room: UInt32, consumed: [UInt32], by: UInt32)
    // Laser tag
    case laserMatch(room: UInt32, match: LaserMatch?)
    case laserShot(room: UInt32, shot: LaserShot)
    case laserSpawn(room: UInt32, pose: Pose)      // where you start
    // Parkour: moving platforms are where this clock says, on every Mac
    case houseClock(Double)
}

enum Wire {
    static func frame(_ kind: FrameKind, _ payload: Data) -> Packet {
        Packet(kind: kind, payload: payload)
    }

    /// Encoding happens on whichever connection's queue gets there first, not here.
    static func json<T: Encodable>(_ msg: T) -> Packet? {
        Packet(kind: .json) {
            do {
                return try JSONEncoder().encode(msg)
            } catch {
                // Only possible with a non-finite number somewhere: a bug worth hearing about.
                FileHandle.standardError.write(Data("LazyRoom: couldn't encode \(String(describing: msg).prefix(120)): \(error)\n".utf8))
                return nil
            }
        }
    }

    // MARK: Pose (17 bytes)

    static func appendPose(_ p: Pose, to d: inout Data) {
        appendF(p.x, &d); appendF(p.y, &d); appendF(p.z, &d); appendF(p.yaw, &d)
        d.append(p.flags)
    }

    static func poseFrame(_ p: Pose) -> Packet {
        var d = Data(capacity: 17)
        appendPose(p, to: &d)
        return frame(.pose, d)
    }

    static func readPose(_ d: Data, at o: inout Int) -> Pose? {
        guard d.endIndex - o >= 17 else { return nil }
        let p = Pose(x: readF(d, &o), y: readF(d, &o), z: readF(d, &o), yaw: readF(d, &o), flags: d[o])
        o += 1
        return p
    }

    // MARK: Snapshot

    static func snapshotFrame(_ entries: [(UInt32, Pose)]) -> Packet {
        var d = Data(capacity: 2 + entries.count * 21)
        let n = UInt16(min(entries.count, Int(UInt16.max)))
        d.append(UInt8(n & 0xFF)); d.append(UInt8(n >> 8))
        for (id, p) in entries.prefix(Int(n)) {
            var le = id.littleEndian
            withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
            appendPose(p, to: &d)
        }
        return frame(.snapshot, d)
    }

    static func readSnapshot(_ d: Data) -> [(UInt32, Pose)] {
        guard d.count >= 2 else { return [] }
        var o = d.startIndex
        let n = Int(d[o]) | (Int(d[o + 1]) << 8)
        o += 2
        var out: [(UInt32, Pose)] = []
        out.reserveCapacity(n)
        for _ in 0..<n {
            guard d.endIndex - o >= 21 else { break }
            let id = UInt32(d[o]) | UInt32(d[o + 1]) << 8 | UInt32(d[o + 2]) << 16 | UInt32(d[o + 3]) << 24
            o += 4
            guard let p = readPose(d, at: &o) else { break }
            out.append((id, p.sanitized()))   // never trust numbers from the network
        }
        return out
    }

    // MARK: Prop positions

    static func propsFrame(_ entries: [(UInt32, SIMD3<Float>)]) -> Packet {
        var d = Data(capacity: 2 + entries.count * 16)
        let n = UInt16(min(entries.count, Int(UInt16.max)))
        d.append(UInt8(n & 0xFF)); d.append(UInt8(n >> 8))
        for (id, p) in entries.prefix(Int(n)) {
            var le = id.littleEndian
            withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
            appendF(p.x, &d); appendF(p.y, &d); appendF(p.z, &d)
        }
        return frame(.props, d)
    }

    static func readProps(_ d: Data) -> [(UInt32, SIMD3<Float>)] {
        guard d.count >= 2 else { return [] }
        var o = d.startIndex
        let n = Int(d[o]) | (Int(d[o + 1]) << 8)
        o += 2
        var out: [(UInt32, SIMD3<Float>)] = []
        for _ in 0..<n {
            guard d.endIndex - o >= 16 else { break }
            let id = UInt32(d[o]) | UInt32(d[o + 1]) << 8 | UInt32(d[o + 2]) << 16 | UInt32(d[o + 3]) << 24
            o += 4
            let p = SIMD3(readF(d, &o), readF(d, &o), readF(d, &o))
            if p.x.isFinite && p.y.isFinite && p.z.isFinite { out.append((id, simd_clamp(p, SIMD3(repeating: -60), SIMD3(repeating: 60)))) }
        }
        return out
    }

    // MARK: Drones

    static func dronesFrame(_ entries: [(id: UInt32, owner: UInt32, pos: SIMD3<Float>)]) -> Packet {
        Packet(kind: .drones) { dronesPayload(entries.count) { let e = entries[$0]; return (e.id, e.owner, e.pos) } }
    }

    static func dronesFrame(_ swarm: [SimDrone]) -> Packet {
        Packet(kind: .drones) { dronesPayload(swarm.count) { (swarm[$0].id, swarm[$0].owner, swarm[$0].pos) } }
    }

    /// Tens of thousands of drones 30 times a second are a lot of bytes: written straight into
    /// place, by several cores when there are many.
    static func dronesPayload(_ count: Int, _ entry: (Int) -> (UInt32, UInt32, SIMD3<Float>)) -> Data {
        let n = min(count, Int(UInt16.max))
        var d = Data(count: 2 + n * 20)
        d.withUnsafeMutableBytes { raw in
            raw[0] = UInt8(n & 0xFF); raw[1] = UInt8(n >> 8)
            let base = UnsafeSendableBox(raw.baseAddress! + 2)
            Par.chunks(n, grain: 4000) { _, range in
                for i in range {
                    let (id, owner, p) = entry(i)
                    let o = base.value + i * 20
                    func put(_ v: UInt32, _ at: Int) { withUnsafeBytes(of: v.littleEndian) { (o + at).copyMemory(from: $0.baseAddress!, byteCount: 4) } }
                    put(id, 0); put(owner, 4)
                    put(p.x.bitPattern, 8); put(p.y.bitPattern, 12); put(p.z.bitPattern, 16)
                }
            }
        }
        return d
    }

    static func readDrones(_ d: Data) -> [(id: UInt32, owner: UInt32, pos: SIMD3<Float>)] {
        guard d.count >= 2 else { return [] }
        var o = d.startIndex
        let n = Int(d[o]) | (Int(d[o + 1]) << 8)
        o += 2
        var out: [(id: UInt32, owner: UInt32, pos: SIMD3<Float>)] = []
        for _ in 0..<n {
            guard d.endIndex - o >= 20 else { break }
            func u32() -> UInt32 {
                let v = UInt32(d[o]) | UInt32(d[o + 1]) << 8 | UInt32(d[o + 2]) << 16 | UInt32(d[o + 3]) << 24
                o += 4
                return v
            }
            let id = u32(), owner = u32()
            let p = SIMD3(readF(d, &o), readF(d, &o), readF(d, &o))
            if p.x.isFinite && p.y.isFinite && p.z.isFinite { out.append((id, owner, simd_clamp(p, SIMD3(repeating: -60), SIMD3(repeating: 60)))) }
        }
        return out
    }

    // MARK: Pool balls

    static func poolFrame(item: UInt32, balls: [(id: Int, pos: SIMD3<Float>, on: Bool, escaped: Bool)]) -> Packet {
        var d = Data(capacity: 5 + balls.count * 14)
        var le = item.littleEndian
        withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        d.append(UInt8(min(balls.count, 16)))
        for b in balls.prefix(16) {
            d.append(UInt8(truncatingIfNeeded: b.id))
            d.append((b.on ? 1 : 0) | (b.escaped ? 2 : 0))
            appendF(b.pos.x, &d); appendF(b.pos.y, &d); appendF(b.pos.z, &d)
        }
        return frame(.pool, d)
    }

    static func readPool(_ d: Data) -> (item: UInt32, balls: [(id: Int, pos: SIMD3<Float>, on: Bool, escaped: Bool)])? {
        guard d.count >= 5 else { return nil }
        var o = d.startIndex
        let item = UInt32(d[o]) | UInt32(d[o + 1]) << 8 | UInt32(d[o + 2]) << 16 | UInt32(d[o + 3]) << 24
        let n = min(Int(d[o + 4]), 16)
        o += 5
        var out: [(id: Int, pos: SIMD3<Float>, on: Bool, escaped: Bool)] = []
        for _ in 0..<n {
            guard d.endIndex - o >= 14 else { break }
            let id = min(Int(d[o]), 15), f = d[o + 1]
            o += 2
            let p = SIMD3(readF(d, &o), readF(d, &o), readF(d, &o))
            if p.x.isFinite && p.y.isFinite && p.z.isFinite {
                out.append((id, simd_clamp(p, SIMD3(repeating: -80), SIMD3(repeating: 80)), f & 1 != 0, f & 2 != 0))
            }
        }
        return (item, out)
    }

    // MARK: Little-endian floats

    @inline(__always) static func appendF(_ v: Float, _ d: inout Data) {
        var b = v.bitPattern.littleEndian
        withUnsafeBytes(of: &b) { d.append(contentsOf: $0) }
    }

    @inline(__always) static func readF(_ d: Data, _ o: inout Int) -> Float {
        let b = UInt32(d[o]) | UInt32(d[o + 1]) << 8 | UInt32(d[o + 2]) << 16 | UInt32(d[o + 3]) << 24
        o += 4
        return Float(bitPattern: b)
    }

    // MARK: Transport parameters

    static func parameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true                 // no Nagle batching: send movement immediately
        tcp.enableKeepalive = true         // notice vanished laptops (lid closed) quickly
        tcp.keepaliveIdle = 8
        tcp.keepaliveInterval = 3
        tcp.keepaliveCount = 3
        tcp.connectionTimeout = 6
        tcp.connectionDropTime = 15        // unanswered data: keepalives alone don't catch this case
        let p = NWParameters(tls: nil, tcp: tcp)
        p.includePeerToPeer = false
        p.serviceClass = .responsiveData
        p.allowLocalEndpointReuse = true
        return p
    }
}

/// One message to send: its kind and payload. Each connection encrypts it with its own keys.
/// The payload is made once, by the first connection that needs it, on that connection's queue:
/// the host's own queue only ever hands messages over, and several get encoded at the same time.
final class Packet: @unchecked Sendable {
    let kind: FrameKind
    private var make: (() -> Data?)?
    private var made: Data?
    private let lock = NSLock()

    init(kind: FrameKind, payload: Data) { self.kind = kind; made = payload }
    init(kind: FrameKind, _ make: @escaping () -> Data?) { self.kind = kind; self.make = make }

    var payload: Data? {
        lock.lock()
        defer { lock.unlock() }
        if let m = make { made = m(); make = nil }
        return made
    }
}

/// Length-prefixed framing over an NWConnection, with the authenticated key exchange
/// (see Crypto.swift) in front. Until the exchange succeeds, only tiny handshake frames
/// are accepted; afterwards every frame must decrypt and authenticate, or the
/// connection is dropped. All callbacks run on `queue`; everything in here does. The host gives
/// every connection a queue of its own, so twenty people's encryption, framing and decoding use
/// twenty queues' worth of cores instead of taking turns on one.
///
///   wire frame = u32 length (big-endian) | u8 type | body
///   type 0x20 handshake, 0x21 reject (cleartext, before keys exist)
///   type 0x7F sealed: ChaCha20-Poly1305(inner kind u8 | payload)
final class FramedConnection {
    enum Role {
        case client(code: String)                  // normalized house code
        case host(pw: SymmetricKey, salt: Data)    // code stretched once when hosting starts
    }

    let connection: NWConnection
    let queue: DispatchQueue
    let role: Role
    var onReady: (() -> Void)?
    var onFrame: ((FrameKind, Data) -> Void)?
    var onClose: ((String?) -> Void)?
    /// Largest decrypted message accepted from the peer.
    var maxInbound: Int
    /// Drop the peer if this much outgoing data piles up unread (a stalled or hostile reader).
    var maxQueued: Int
    /// The handshake must finish within this many seconds of connecting.
    var handshakeTimeout: Double

    private(set) var authenticated = false
    /// The peer got as far as receiving our proof, then failed or vanished (counts toward lockouts).
    private(set) var failedAuth = false
    private(set) var queuedBytes = 0
    private(set) var closed = false

    private var buffer = Data()
    private var everReady = false
    private var channel: SecureChannel?
    private let ephemeral = Curve25519.KeyAgreement.PrivateKey()
    private var keys: Handshake.Keys?
    private var hostProof: Data?

    static let unreachable = "No LazyRoom host answered at that address. Make sure someone has clicked Host and is on the same network."
    private static let typeHandshake: UInt8 = 0x20, typeReject: UInt8 = 0x21, typeSealed: UInt8 = 0x7F
    private static let maxHandshakeFrame = 256

    init(_ connection: NWConnection, queue: DispatchQueue, role: Role, maxInbound: Int, maxQueued: Int) {
        self.connection = connection
        self.queue = queue
        self.role = role
        self.maxInbound = maxInbound
        self.maxQueued = maxQueued
        if case .client = role { handshakeTimeout = 12 } else { handshakeTimeout = 6 }
    }

    var isClient: Bool { if case .client = role { return true } else { return false } }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.everReady = true
                self.beginHandshake()
            case .waiting: self.close(Self.unreachable)
            case .failed(let err):
                if !self.isClient, !self.authenticated, self.hostProof != nil { self.failedAuth = true }
                self.close(self.everReady ? err.localizedDescription : Self.unreachable)
            case .cancelled: self.close(nil)
            default: break
            }
        }
        connection.start(queue: queue)
        receive()
        queue.asyncAfter(deadline: .now() + handshakeTimeout) { [weak self] in
            guard let self, !self.authenticated, !self.closed else { return }
            if self.hostProof != nil { self.failedAuth = true }
            self.close(self.isClient ? "The host didn't finish the secure handshake in time." : "handshake timeout")
        }
    }

    // MARK: Key exchange

    private func beginHandshake() {
        guard case .client = role else { return }
        var hello = Handshake.magic
        hello.append(UInt8(Handshake.protocolVersion >> 8)); hello.append(UInt8(Handshake.protocolVersion & 0xFF))
        hello.append(ephemeral.publicKey.rawRepresentation)
        hello.append(randomBytes(32))
        clientHello = hello
        sendRaw(Self.typeHandshake, hello)
    }

    private var clientHello: Data?

    private func handshake(_ body: Data) {
        let b = Data(body)   // re-based at index 0
        switch role {
        case let .host(pw, salt):
            if keys == nil {
                guard b.count == Handshake.clientHelloSize, b.prefix(4) == Handshake.magic else { close("bad hello"); return }
                let version = UInt16(b[4]) << 8 | UInt16(b[5])
                guard version == Handshake.protocolVersion else { reject(.version); return }
                let hostPublic = ephemeral.publicKey.rawRepresentation
                let nonce = randomBytes(32)
                guard let k = Handshake.keys(myPrivate: ephemeral, peerPublic: b.subdata(in: 6..<38), clientHello: b,
                                             hostPublic: hostPublic, hostNonce: nonce, salt: salt, pw: pw) else { close("bad key"); return }
                keys = k
                let proof = k.hostProof
                hostProof = proof
                var reply = Handshake.magic
                reply.append(UInt8(Handshake.protocolVersion >> 8)); reply.append(UInt8(Handshake.protocolVersion & 0xFF))
                reply.append(hostPublic); reply.append(nonce); reply.append(salt); reply.append(proof)
                sendRaw(Self.typeHandshake, reply)
            } else if let k = keys, let hp = hostProof {
                guard b.count == Handshake.finishSize, Handshake.equal(b, k.clientProof(after: hp)) else {
                    failedAuth = true
                    reject(.badCode)
                    return
                }
                channel = k.channel(isClient: false)
                finishHandshake()
            }
        case .client(let code):
            guard keys == nil, let hello = clientHello else { close("unexpected handshake message"); return }
            guard b.count == Handshake.serverHelloSize, b.prefix(4) == Handshake.magic else {
                close("This doesn't look like a LazyRoom host."); return
            }
            let version = UInt16(b[4]) << 8 | UInt16(b[5])
            guard version == Handshake.protocolVersion else { close(RejectReason.version.message); return }
            let hostPublic = b.subdata(in: 6..<38), nonce = b.subdata(in: 38..<70)
            let salt = b.subdata(in: 70..<86), proof = b.subdata(in: 86..<118)
            guard let pw = HouseCode.stretch(code, salt: salt),
                  let k = Handshake.keys(myPrivate: ephemeral, peerPublic: hostPublic, clientHello: hello,
                                         hostPublic: hostPublic, hostNonce: nonce, salt: salt, pw: pw) else {
                close("The secure handshake failed."); return
            }
            // Check the host knows the code before proving that we do.
            guard Handshake.equal(proof, k.hostProof) else {
                close("Wrong house code, or this isn't the real host. Check the code shown in the host's toolbar.")
                return
            }
            keys = k
            sendRaw(Self.typeHandshake, k.clientProof(after: proof))
            channel = k.channel(isClient: true)
            finishHandshake()
        }
    }

    private func finishHandshake() {
        authenticated = true
        clientHello = nil
        onReady?()
    }

    private func reject(_ r: RejectReason) {
        sendRaw(Self.typeReject, Data([r.rawValue]))
        // Give the reason a moment to go out, but stop listening immediately.
        let reason = r == .badCode ? "wrong code" : "rejected"
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
        closeQuietly(reason)
        queue.asyncAfter(deadline: .now() + 0.3) { [connection] in connection.cancel() }
    }

    /// Host side: turn a connection away before any key exchange.
    /// Nobody else holds on to a refused connection, so it keeps itself alive (strong
    /// captures) until it's closed; close() clears the handler, ending the cycle, and the
    /// 2-second deadline guarantees that happens even if the peer never responds.
    func refuse(_ r: RejectReason) {
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: self.reject(r)
            case .failed, .cancelled: self.close(nil)
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 2) { self.close("refused"); self.connection.cancel() }
    }

    // MARK: Receiving

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, complete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                self.parse()
                if self.closed { return }
            }
            if !self.authenticated && (complete || error != nil) {
                if self.hostProof != nil { self.failedAuth = true }   // took the host's proof and left
                self.close(self.everReady && !self.isClient ? "left during handshake" : Self.unreachable)
                return
            }
            if complete { self.close("The host closed the connection (they may have quit or left)."); return }
            if let error { self.close(error.localizedDescription); return }
            self.receiveWhenReady()
        }
    }

    /// Reads no faster than the game can keep up with: what isn't read waits with the sender.
    var backlogged: (() -> Bool)?
    private func receiveWhenReady() {
        guard !closed else { return }
        guard backlogged?() == true else { receive(); return }
        queue.asyncAfter(deadline: .now() + 0.008) { [weak self] in self?.receiveWhenReady() }
    }

    private func parse() {
        var o = buffer.startIndex
        while !closed, buffer.endIndex - o >= 5 {
            let len = Int(buffer[o]) << 24 | Int(buffer[o + 1]) << 16 | Int(buffer[o + 2]) << 8 | Int(buffer[o + 3])
            let limit = authenticated ? maxInbound + 64 : Self.maxHandshakeFrame
            guard len >= 1, len <= limit else { close("Bad data from peer."); return }
            guard buffer.endIndex - o - 4 >= len else { break }
            let type = buffer[o + 4]
            let body = buffer.subdata(in: (o + 5)..<(o + 4 + len))
            o += 4 + len
            handleFrame(type, body)
        }
        if closed { buffer = Data(); return }
        if o == buffer.endIndex {
            buffer.removeAll(keepingCapacity: true)
        } else if o != buffer.startIndex {
            buffer = buffer.subdata(in: o..<buffer.endIndex)
        }
    }

    private func handleFrame(_ type: UInt8, _ body: Data) {
        if !authenticated {
            switch type {
            case Self.typeHandshake:
                handshake(body)
            case Self.typeReject where isClient:
                close(body.first.flatMap(RejectReason.init(rawValue:))?.message ?? "The host refused the connection.")
            default:
                close("Bad data from peer.")
            }
            return
        }
        guard type == Self.typeSealed, var ch = channel else { close("Bad data from peer."); return }
        guard let plain = ch.open(body), let first = plain.first else {
            close("A message failed its integrity check, so the connection was dropped.")
            return
        }
        channel = ch
        guard plain.count - 1 <= maxInbound else { close("Bad data from peer."); return }
        guard let kind = FrameKind(rawValue: first) else { close("Bad data from peer."); return }
        onFrame?(kind, plain.subdata(in: 1..<plain.count))
    }

    // MARK: Sending

    private func sendRaw(_ type: UInt8, _ body: Data) {
        guard !closed else { return }
        var d = Data(capacity: body.count + 5)
        let len = UInt32(body.count + 1)
        d.append(UInt8(len >> 24)); d.append(UInt8((len >> 16) & 0xFF))
        d.append(UInt8((len >> 8) & 0xFF)); d.append(UInt8(len & 0xFF))
        d.append(type)
        d.append(body)
        queuedBytes += d.count
        let n = d.count
        connection.send(content: d, completion: .contentProcessed { [weak self] _ in self?.queuedBytes -= n })
        if queuedBytes > maxQueued { close("The other side stopped reading.") }
    }

    /// Encrypts and sends a message, from any thread; messages go out in the order of the calls.
    /// Ignored before the handshake completes.
    func send(_ p: Packet) {
        queue.async { self.sendNow(p) }
    }

    /// The same, when already on `queue`.
    func sendNow(_ p: Packet) {
        guard !closed, authenticated, var ch = channel, let payload = p.payload else { return }
        var plain = Data(capacity: payload.count + 1)
        plain.append(p.kind.rawValue)
        plain.append(payload)
        guard let sealed = ch.seal(plain) else { close("encryption failed"); return }
        channel = ch
        sendRaw(Self.typeSealed, sealed)
    }

    private func closeQuietly(_ reason: String?) {
        guard !closed else { return }
        closed = true
        connection.stateUpdateHandler = nil
        let cb = onClose
        onClose = nil
        onReady = nil
        onFrame = nil
        cb?(reason)
    }

    /// Must be called on `queue`.
    func close(_ reason: String?) {
        guard !closed else { return }
        closeQuietly(reason)
        connection.cancel()
    }

    /// From any thread. Messages already handed to `send` go first.
    func closeSoon(_ reason: String?) {
        queue.async { self.close(reason) }
    }
}


// MARK: - Distrust the host

extension ServerMsg {
    /// A joiner never takes the host's word for anything: every number is bounded,
    /// every string cleaned, every list capped, before the message reaches the game.
    /// (A rogue or buggy host could otherwise crash or freeze us with NaN times,
    /// enormous rooms or millions of entries.) Returns nil for messages to drop.
    func sanitized() -> ServerMsg? {
        func race(_ r: MazeRace) -> MazeRace {
            var r = r
            r.organizerName = r.organizerName.limited(20)
            r.participants = Array(r.participants.prefix(64))
            r.finishers = Array(r.finishers.prefix(64)).map {
                MazeFinisher(id: $0.id, name: $0.name.limited(20), seconds: $0.seconds.clamped(0, 86_400))
            }
            r.remaining = r.remaining.clamped(0, 600)
            r.elapsed = r.elapsed.clamped(0, 86_400)
            return r
        }
        func peer(_ p: PeerInfo) -> PeerInfo {
            PeerInfo(id: p.id, profile: p.profile.sanitized(), roomID: p.roomID, pose: p.pose.sanitized(), bot: p.bot)
        }
        switch self {
        case let .welcome(id, house, rooms, peers):
            var seen = Set<UInt32>()
            let rs = rooms.filter { seen.insert($0.id).inserted }.prefix(kMaxRooms).map { $0.sanitized(keepHolders: true) }
            seen.removeAll()
            let ps = peers.filter { seen.insert($0.id).inserted }.prefix(512).map(peer)
            return .welcome(yourID: id, house: house.limited(40), rooms: Array(rs), peers: Array(ps))
        case .roomUpserted(let r):
            return .roomUpserted(r.sanitized(keepHolders: true))
        case let .itemUpserted(room, item):
            return .itemUpserted(room: room, item: item.sanitized())   // clamped into its room by the game
        case .peerUpserted(let p):
            return .peerUpserted(peer(p))
        case let .chat(from, room, text):
            let t = text.limited(280)
            return t.isEmpty ? nil : .chat(from: from, room: room, text: t)
        case let .propUpserted(room, prop):
            var p = prop
            p.color = p.color.sanitized()
            guard p.pos.x.isFinite, p.pos.y.isFinite, p.pos.z.isFinite else { return nil }
            p.pos = simd_clamp(p.pos, SIMD3(repeating: -60), SIMD3(repeating: 60))
            return .propUpserted(room: room, prop: p)
        case let .propEvent(room, prop, event):
            return .propEvent(room: room, prop: prop, event: event.limited(16))
        case let .mazeRace(room, r):
            return .mazeRace(room: room, race: r.map(race))
        case let .mazeRecords(room, records):
            let rs = records.filter { $0.seconds.isFinite && $0.seconds > 0 }.prefix(kMaxRecords).map {
                MazeRecord(name: $0.name.limited(24), seconds: min($0.seconds, kMaxRecordValue), race: $0.race)
            }
            return .mazeRecords(room: room, records: Array(rs))
        case let .droneBump(room, target, from, dir):
            guard dir.x.isFinite, dir.y.isFinite, dir.z.isFinite else { return nil }
            return .droneBump(room: room, target: target, from: from, dir: dir)
        case .error(let text):
            return .error(text.limited(200))
        case .roomSettings(let st):
            return .roomSettings(st)   // Room.apply() bounds every field
        case .notice(let text):
            let t = text.limited(200)
            return t.isEmpty ? nil : .notice(t)
        case let .soloRunners(room, ids):
            return .soloRunners(room: room, ids: Array(ids.prefix(64)))
        case .arcadeTable(let t):
            return t.sanitized().map { .arcadeTable($0) }
        case let .arcadeState(table, state, seat):
            guard let st = state.sanitized() else { return nil }
            return .arcadeState(table: table, state: st, seat: (-1...1).contains(seat) ? seat : -1)
        case let .poolState(room, info):
            return info.sanitized().map { .poolState(room: room, info: $0) }
        case let .poolEvents(room, item, events):
            let clean = events.prefix(32).map { PoolEvent(kind: $0.kind, target: $0.target, text: $0.text.limited(160)) }
            return .poolEvents(room: room, item: item, events: Array(clean))
        case .basket(let b):
            return .basket(Array(b.prefix(kBasketSize)))
        case let .stove(room, item, state):
            guard var st = state else { return .stove(room: room, item: item, state: nil) }
            st.contents = Array(st.contents.prefix(kPotSize))
            st.elapsed = st.elapsed.clamped(0, 86_400)
            st.chef = st.chef.limited(20)
            return .stove(room: room, item: item, state: st)
        case let .catEvent(room, owner, by, action):
            return .catEvent(room: room, owner: owner, by: by, action: action.limited(12))
        case let .arenaCaught(room, player, face):
            return .arenaCaught(room: room, player: player, face: min(max(face, 0), kLurkerFaces - 1))
        case let .arenaPickups(room, consumed, by):
            return .arenaPickups(room: room, consumed: Array(consumed.prefix(64)), by: by)
        case let .laserMatch(room, match):
            return .laserMatch(room: room, match: match?.sanitized())
        case let .laserShot(room, s):
            guard [s.from, s.to].allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }) else { return nil }
            var s = s
            s.from = simd_clamp(s.from, SIMD3(repeating: -60), SIMD3(repeating: 60))
            s.to = simd_clamp(s.to, SIMD3(repeating: -60), SIMD3(repeating: 60))
            s.points = min(max(s.points, 0), 1000)
            return .laserShot(room: room, shot: s)
        case let .laserSpawn(room, pose):
            return .laserSpawn(room: room, pose: pose.sanitized())
        case .houseClock(let t):
            return .houseClock(t.clamped(0, 1e9))
        case .roomRemoved, .itemRemoved, .peerLeft, .poked, .propRemoved, .droneRemoved, .houseOptions,
             .arcadeTableGone, .arcadeInvite, .poolGone, .propSplat:
            return self
        }
    }
}
