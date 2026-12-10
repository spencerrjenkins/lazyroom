import CryptoKit
import Foundation
import Network
import simd

/// `LazyRoom --securitytest`: attacks a real in-process host the way someone on the
/// network could, and checks every defense holds. Also fuzzes the parsers and sanitizers.
enum SecurityTest {
    private static var failures = 0

    private static func expect(_ cond: Bool, _ what: String) {
        print(cond ? "✓ \(what)" : "✗ \(what)")
        if !cond { failures += 1 }
    }

    static func run() -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        print("— crypto")
        crypto()
        print("— sanitizing and parsers")
        sanitizers()
        fuzz()
        print("— network attacks")
        let code = HouseCode.normalize(HouseCode.generate())!
        let server = RoomServer(houseName: "SecTest-\(Int.random(in: 1000...9999))", rooms: Room.defaultHouse(), code: code)
        server.onReady = { port in
            Thread.detachNewThread {
                attacks(port: port, code: code)
                print(failures == 0 ? "SECURITYTEST PASSED" : "SECURITYTEST FAILED (\(failures))")
                exit(failures == 0 ? 0 : 1)
            }
        }
        server.onFailure = { msg in print("host failed: \(msg)"); exit(1) }
        server.start(port: 0)
        DispatchQueue.main.asyncAfter(deadline: .now() + 180) { print("timed out"); exit(1) }
        _ = server
        dispatchMain()
    }

    // MARK: Offline

    private static func crypto() {
        let codes = (0..<2000).map { _ in HouseCode.generate() }
        expect(codes.allSatisfy { HouseCode.normalize($0) != nil } && Set(codes).count == codes.count,
               "2000 generated codes are valid and all different")
        expect(HouseCode.normalize("7k3m q9xa 2prd") == "7K3MQ9XA2PRD", "codes accept lower case and spaces")
        expect(HouseCode.normalize("OIL0-0000-0000") == "011000000000", "look-alike letters are forgiven")
        expect(HouseCode.normalize("7K3M-Q9XA-2PRU") == nil && HouseCode.normalize("ABC") == nil
               && HouseCode.normalize("7K3M-Q9XA-2PRD-") != nil && HouseCode.normalize("7K3M-Q9XA-2PRD0") == nil,
               "malformed codes are refused")

        let salt = randomBytes(16)
        let t0 = Date()
        let k1 = HouseCode.stretch("7K3MQ9XA2PRD", salt: salt)
        let took = Date().timeIntervalSince(t0)
        let k2 = HouseCode.stretch("7K3MQ9XA2PRD", salt: salt)
        let k3 = HouseCode.stretch("7K3MQ9XA2PRD", salt: randomBytes(16))
        let k4 = HouseCode.stretch("7K3MQ9XA2PRE", salt: salt)
        expect(k1 != nil && k1 == k2 && k1 != k3 && k1 != k4, "code stretching is deterministic and salted")
        print(String(format: "  one guess costs %.0f ms of PBKDF2", took * 1000))

        let a = SymmetricKeyPair()
        var tx = SecureChannel(sendKey: a.k1, recvKey: a.k2)
        var rx = SecureChannel(sendKey: a.k2, recvKey: a.k1)
        let m1 = tx.seal(Data("hello".utf8))!, m2 = tx.seal(Data("world".utf8))!
        var rx2 = rx
        expect(rx.open(m1) == Data("hello".utf8) && rx.open(m2) == Data("world".utf8), "encrypted messages round-trip")
        expect(rx.open(m1) == nil, "a replayed message is rejected")
        var tampered = Data(m2)
        tampered[0] ^= 1
        expect(rx2.open(m2) == nil, "a reordered message is rejected")
        var rx3 = SecureChannel(sendKey: a.k2, recvKey: a.k1)
        expect(rx3.open(tampered) == nil, "a modified message is rejected")
        expect(rx3.open(Data(count: 3)) == nil, "a too-short message is rejected")
        expect(!m1.contains(Data("hello".utf8)), "messages are not sent in the clear")

        let me = Curve25519.KeyAgreement.PrivateKey()
        let pw = HouseCode.stretch("7K3MQ9XA2PRD", salt: salt)!
        let lowOrder = Data(count: 32)
        expect(Handshake.keys(myPrivate: me, peerPublic: lowOrder, clientHello: Data(), hostPublic: Data(), hostNonce: Data(), salt: salt, pw: pw) == nil,
               "an all-zero (low-order) public key is refused")
        expect(Handshake.equal(Data([1, 2, 3]), Data([1, 2, 3])) && !Handshake.equal(Data([1, 2, 3]), Data([1, 2, 4]))
               && !Handshake.equal(Data([1, 2]), Data([1, 2, 3])), "proof comparison works")

        var bucket = TokenBucket(rate: 0.001, burst: 5)
        let taken = (0..<20).filter { _ in bucket.take() }.count
        expect(taken == 5, "rate limiter allows the burst, then blocks")
    }

    private static func sanitizers() {
        let rtl = "admin\u{202E}txt.exe\u{2066}\u{200F}"
        expect(!rtl.limited(40).unicodeScalars.contains { (0x2066...0x2069).contains($0.value) || (0x202A...0x202E).contains($0.value) || $0.value == 0x200F },
               "direction-flipping characters are removed from names")
        let zalgo = "a" + String(repeating: "\u{0301}", count: 500)
        expect(zalgo.limited(20).unicodeScalars.count <= 4, "stacked accents (Zalgo text) are capped")
        expect("a\u{0}b\nc\u{7}".limited(20) == "abc", "control characters are removed")
        expect(String(repeating: "x", count: 100_000).limited(20).count == 20, "long text is cut")
        expect("👨‍👩‍👧 hi".limited(20).hasPrefix("👨‍👩‍👧"), "emoji sequences survive cleaning")

        _ = [formatTime(.infinity), formatTime(-.infinity), formatTime(.nan), formatTime(1e300), formatTime(-5)]
        expect(formatTime(.nan) == "0:00.0", "absurd times display safely instead of crashing")

        var room = Room.livingRoom()
        room.width = 1e9
        room.depth = .nan
        room.name = String(repeating: "\u{202E}x", count: 1000)
        room.items = (0..<5000).map { i in RoomItem(id: UInt32(i % 3), kind: .chair, x: .infinity, z: -.nan, rot: Int.max, color: RGB(.nan, 9, -9)) }
        room.records = (0..<1000).map { MazeRecord(name: "x", seconds: $0 % 2 == 0 ? .nan : Double($0), race: false) }
        room.maze = MazeInfo(seed: 1, cols: Int.max, rows: -4)
        let s = room.sanitized(keepHolders: true)
        expect(kRoomSizeRange.contains(s.width) && kRoomSizeRange.contains(s.depth), "absurd room sizes are clamped")
        expect(s.items.count == 3 && s.items.allSatisfy { $0.x.isFinite && $0.z.isFinite && (0...3).contains($0.rot) && $0.color.r.isFinite },
               "duplicate and invalid furniture is cleaned up")
        expect(s.records.count <= kMaxRecords && s.records.allSatisfy { $0.seconds.isFinite } && s.maze == nil,
               "bad records and impossible maze grids are dropped")
        expect(s.name.count <= 32, "room names are capped")
        _ = NavGrid(room: s)   // would allocate gigabytes for an unclamped room

        let race = MazeRace(phase: .running, organizer: 1, organizerName: String(repeating: "y", count: 10_000),
                            participants: Array(0..<100_000), finishers: [MazeFinisher(id: 1, name: "z", seconds: .nan)],
                            remaining: .infinity, elapsed: -.nan)
        if case let .mazeRace(_, r?) = ServerMsg.mazeRace(room: 1, race: race).sanitized()! {
            expect(r.remaining.isFinite && r.elapsed.isFinite && r.finishers[0].seconds.isFinite
                   && r.participants.count <= 64 && r.organizerName.count <= 20, "a hostile host's race data is bounded")
        } else { expect(false, "race sanitizing") }
        let many = (0..<500).map { i in Room(id: UInt32(i), name: "r", width: 6, depth: 6, wallColor: RGB(1, 1, 1), floorColor: RGB(1, 1, 1), items: []) }
        if case let .welcome(_, _, rooms, _) = ServerMsg.welcome(yourID: 1, house: "h", rooms: many, peers: []).sanitized()! {
            expect(rooms.count == kMaxRooms, "a host can't flood us with rooms")
        }
        expect(ServerMsg.droneBump(room: 1, target: 1, from: 2, dir: SIMD3(.nan, 0, 0)).sanitized() == nil, "NaN knockback is ignored")

        expect(NetUtil.isLocal([127, 0, 0, 1]), "this Mac is local")
        for (what, c) in [("invisible characters", "\u{200B}"), ("control characters", "\u{7}"), ("accents", "\u{0301}")] {
            let long = String(repeating: c, count: 500_000)
            let t0 = Date()
            _ = long.limited(20)
            expect(Date().timeIntervalSince(t0) < 0.005, "half a million \(what) in a name cost nothing to clean up")
        }
        expect(!NetUtil.isLocal([8, 8, 8, 8]) && !NetUtil.isLocal([1, 1, 1, 1]) && !NetUtil.isLocal([100, 64, 0, 1]),
               "internet and VPN-style addresses are refused")
        expect(NetUtil.isLocal([0xFE, 0x80] + [UInt8](repeating: 0, count: 13) + [5]) && NetUtil.isLocal([UInt8](repeating: 0, count: 15) + [1]),
               "IPv6 link-local and loopback are local")
        expect(!NetUtil.isLocal([0x20, 0x01, 0x48, 0x60] + [UInt8](repeating: 0, count: 11) + [0x88]), "public IPv6 is refused")
        if let mine = NetUtil.lanAddress() {
            let parts = mine.split(separator: ".").compactMap { UInt8($0) }
            if parts.count == 4 {
                var neighbor = parts
                neighbor[3] = parts[3] == 200 ? 201 : 200
                expect(NetUtil.isLocal(neighbor), "a neighbor on this Mac's Wi-Fi/Ethernet subnet is local")
            }
        }
    }

    private static func fuzz() {
        var rng = SystemRandomNumberGenerator()
        func blob(_ max: Int) -> Data { Data((0..<Int.random(in: 0...max, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) }) }
        var total = 0
        for _ in 0..<20_000 {
            let d = blob(300)
            total += Wire.readSnapshot(d).count + Wire.readProps(d).count + Wire.readDrones(d).count
            var o = d.startIndex
            _ = Wire.readPose(d, at: &o)
            // Same bytes as a slice that doesn't start at index 0.
            if d.count > 3 {
                let slice = d.dropFirst(3)
                total += Wire.readSnapshot(slice).count + Wire.readProps(slice).count + Wire.readDrones(slice).count
            }
        }
        // Valid messages with a huge claimed count but cut short.
        let snap = Wire.snapshotFrame((0..<50).map { (UInt32($0), Pose(x: 1, y: 0, z: 1, yaw: 0, flags: 0)) }).payload!
        for n in 0..<snap.count { total += Wire.readSnapshot(snap.prefix(n)).count }
        var lying = snap
        lying[0] = 0xFF; lying[1] = 0xFF
        expect(Wire.readSnapshot(lying).count == 50, "a snapshot lying about its length reads only what's there")
        let nanProps = Wire.propsFrame([(1, SIMD3(.nan, 0, 0)), (2, SIMD3(1e30, 0, 0))]).payload!
        let props = Wire.readProps(nanProps)
        expect(props.count == 1 && abs(props[0].1.x) <= 60, "NaN and far-away toy positions are dropped or clamped")

        // Mutated JSON of every shape the host sends.
        let enc = JSONEncoder()
        let samples: [ServerMsg] = [
            .welcome(yourID: 1, house: "h", rooms: Room.defaultHouse(), peers: [PeerInfo(id: 1, profile: .random(), roomID: 1, pose: Pose())]),
            .mazeRace(room: 1, race: MazeRace(phase: .lobby, organizer: 1, organizerName: "a", participants: [1], finishers: [], remaining: 5, elapsed: 0)),
            .chat(from: 1, room: 1, text: "hi"), .droneBump(room: 1, target: 1, from: 2, dir: SIMD3(1, 0, 0)),
            .arcadeState(table: 1, state: ArcadeRules.view(ArcadeRules.new(.chess, seed: 1), seat: 0), seat: 0),
            .arcadeState(table: 1, state: ArcadeRules.view(ArcadeRules.new(.battleship, seed: 1), seat: 1), seat: 1),
            .arcadeState(table: 1, state: ArcadeRules.new(.morris, seed: 1), seat: -1),
            .arcadeTable(ArcadeTable(id: 1, kind: .go, seats: [1, 0], names: ["a", ""])),
            .poolState(room: 1, info: PoolGame(item: 1, seed: 1).info),
            .poolEvents(room: 1, item: 1, events: [PoolEvent(kind: .crack, target: 1, text: "x")]),
            .stove(room: 1, item: 1, state: StoveState(contents: [.egg], cooking: .scrambledEggs, elapsed: 1, chef: "a")),
            .basket([.egg, .choppedOnion]),
            .propUpserted(room: 1, prop: { var p = Prop(id: 1, kind: .dish, color: RGB(hex: 0), pos: .zero); p.dish = Dish(kind: .pizza, quality: .burnt); return p }()),
            .catEvent(room: 1, owner: 1, by: 2, action: "pet"),
            .arenaCaught(room: 1, player: 1, face: 2),
            .arenaPickups(room: 1, consumed: [1, 2], by: 1),
            .houseOptions(HouseOptions(unlimitedDrones: true)),
            .soloRunners(room: 1, ids: [1]),
            .roomUpserted(ArenaGenerator.makeRoom(name: "a", size: .small, seed: 1)),
            .laserMatch(room: 1, match: LaserMatch(phase: .running, organizer: 1, organizerName: "a", config: LaserConfig(),
                                                   players: [LaserPlayer(id: 1, name: "a", team: 0), LaserPlayer(id: kFirstBotID, name: "b", team: 1, cpu: true, score: 20, downFor: 4)],
                                                   bases: [LaserBaseState(team: 0, item: 5, downFor: 3, hitsBy: [0, 2])], teamScores: [10, 20], remaining: 200, winners: [1], verdict: "x")),
            .laserShot(room: 1, shot: LaserShot(shooter: 1, from: [0, 1, 0], to: [4, 1, 0], player: 2, part: .head, points: 20)),
            .laserSpawn(room: 1, pose: Pose(x: 1, y: 0, z: 1, yaw: 0, flags: 0)),
            .houseClock(12.5),
            .roomUpserted(.parkourRoom(name: "p", info: ParkourInfo(seed: 1, level: 5, ramp: true))),
        ]
        let asks: [ClientMsg] = [
            .laserStart(1, LaserConfig()), .laserJoin(1, team: 2), .laserFire(1, origin: [0, 1, 0], dir: [0, 0, 1]), .laserGo(1), .laserLeave(1), .laserNewMap(1), .laserEnd(1), .laserRestart(1), .skipResults(1),
            .parkourStart(1), .parkourEnd(1, meters: 50), .regenParkour(1, ParkourInfo(seed: 1, level: 3, ramp: false)),
        ]
        var decoded = 0, absurd = false
        let bases = samples.map { [UInt8](try! enc.encode($0)) } + asks.map { [UInt8](try! enc.encode($0)) }
        for base in bases {
            for _ in 0..<1500 {
                var b = base
                for _ in 0..<Int.random(in: 1...6, using: &rng) {
                    let i = Int.random(in: 0..<b.count, using: &rng)
                    switch Int.random(in: 0..<4, using: &rng) {
                    case 0: b[i] = UInt8.random(in: 0...255, using: &rng)
                    case 1: b[i] = Array("0123456789-e.:[]{}\"".utf8).randomElement(using: &rng)!
                    case 2: b.remove(at: i)
                    default: b.insert(contentsOf: Array("1e999".utf8), at: i)
                    }
                    if b.isEmpty { b = [0] }
                }
                if let msg = try? JSONDecoder().decode(ServerMsg.self, from: Data(b)) {
                    decoded += 1
                    if case let .laserMatch(_, m?)? = msg.sanitized() { absurd = absurd || m.players.count > 20 || m.winners.contains { $0 < 0 || $0 > 20 } || !m.remaining.isFinite }
                }
                _ = try? JSONDecoder().decode(ClientMsg.self, from: Data(b))
            }
        }
        expect(!absurd, "no mutant laser match gets through with impossible numbers")
        // Configs and courses from a client that makes things up.
        for _ in 0..<2000 {
            func wild() -> Int { [0, -1, 1, 2, 3, 4, 5, 20, 21, 1_000_000, Int.max, Int.min].randomElement()! }
            var c = LaserConfig(); c.teams = wild(); c.perTeam = wild(); c.solo = wild(); c.skill = wild()
            let s = c.sanitized(), p = ParkourInfo(seed: 1, level: wild(), ramp: true).sanitized()
            if s.capacity > 20 || s.capacity < 2 || !(1...10).contains(p.level) { expect(false, "wild settings are tamed: \(c)"); break }
        }
        // Deep nesting must fail cleanly, not blow the stack.
        let deep = Data((String(repeating: "[", count: 100_000) + String(repeating: "]", count: 100_000)).utf8)
        expect((try? JSONDecoder().decode(ClientMsg.self, from: deep)) == nil, "deeply nested JSON is refused without crashing")
        expect(true, "fuzzed 46 000 binary and \(bases.count * 1500) JSON messages without a crash (\(total) entries, \(decoded) mutants still decoded)")
    }

    // MARK: Network

    /// A raw TCP connection to the host, as an attacker's script would make.
    private final class Raw {
        let fd: Int32
        init?(port: UInt16) {
            fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            guard ok == 0 else { Darwin.close(fd); return nil }
        }
        deinit { Darwin.close(fd) }

        func send(_ d: Data) { _ = d.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, d.count, 0) } }

        /// Reads until the host closes the connection or `seconds` pass.
        func readUntilClosed(_ seconds: Double) -> (closed: Bool, data: Data, after: Double) {
            var tv = timeval(tv_sec: 0, tv_usec: 100_000)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            let start = Date()
            var out = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while Date().timeIntervalSince(start) < seconds {
                let n = recv(fd, &buf, buf.count, 0)
                if n > 0 { out.append(contentsOf: buf[0..<n]); continue }
                if n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK) { return (true, out, Date().timeIntervalSince(start)) }
            }
            return (false, out, seconds)
        }
    }

    private static func frame(_ type: UInt8, _ body: Data) -> Data {
        let len = UInt32(body.count + 1)
        return Data([UInt8(len >> 24), UInt8((len >> 16) & 0xFF), UInt8((len >> 8) & 0xFF), UInt8(len & 0xFF), type]) + body
    }

    private static func hello(version: UInt16 = Handshake.protocolVersion, key: Data? = nil) -> Data {
        var h = Handshake.magic
        h.append(UInt8(version >> 8)); h.append(UInt8(version & 0xFF))
        h.append(key ?? Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation)
        h.append(randomBytes(32))
        return frame(0x20, h)
    }

    /// Connects a normal client; returns once it's welcomed or disconnected.
    private static func client(port: UInt16, code: String, wait: Double = 8) -> (RoomClient, UInt32?, String?) {
        let c = RoomClient()
        let sem = DispatchSemaphore(value: 0)
        var id: UInt32?
        var reason: String?
        c.onMessage = { msg in if case let .welcome(yid, _, _, _) = msg, id == nil { id = yid; sem.signal() } }
        c.onDisconnect = { r in if id == nil && reason == nil { reason = r ?? "closed"; sem.signal() } }
        c.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!), profile: .random(), code: code)
        _ = sem.wait(timeout: .now() + wait)
        return (c, id, reason)
    }

    private static func open(_ server: RoomServer) -> UInt16 {
        let up = DispatchSemaphore(value: 0)
        var port: UInt16 = 0
        server.onReady = { port = $0; up.signal() }
        server.start(port: 0)
        _ = up.wait(timeout: .now() + 10)
        return port
    }

    /// Strangers without the code, standing in the doorway.
    private static func crowdedDoor() {
        let code = HouseCode.normalize(HouseCode.generate())!
        let server = RoomServer(houseName: "Door-\(Int.random(in: 1000...9999))", rooms: [.blank(name: "r")], code: code)
        server.maxWaiting = 2
        server.maxConnections = 2
        let port = open(server)
        let silent = (0..<3).compactMap { _ in Raw(port: port) }
        Thread.sleep(forTimeInterval: 0.3)
        let first = silent.first?.readUntilClosed(1)
        expect(first?.closed == true, "when the doorway is full, whoever stood there longest goes")
        let (x, xID, why) = client(port: port, code: code)
        expect(xID != nil, "strangers in the doorway don't keep housemates out (\(why ?? "ok"))")
        let (y, yID, _) = client(port: port, code: code)
        let (z, zID, full) = client(port: port, code: code)
        expect(yID != nil && zID == nil && full != nil, "a full house is still full")
        x.close(); y.close(); z.close()
        server.stop()
        withExtendedLifetime(silent) {}
    }

    /// A host that sends nonsense as fast as it can, to a Mac that's busy.
    private static func floodingHost() {
        let code = HouseCode.normalize(HouseCode.generate())!
        let salt = randomBytes(16), pw = HouseCode.stretch(code, salt: salt)!
        let q = DispatchQueue(label: "bad host")
        guard let l = try? NWListener(using: Wire.parameters(), on: .any) else { expect(false, "listener"); return }
        var bad: FramedConnection?
        let up = DispatchSemaphore(value: 0), down = DispatchSemaphore(value: 0)
        l.stateUpdateHandler = { if case .ready = $0 { up.signal() } }
        l.newConnectionHandler = { nw in
            let fc = FramedConnection(nw, queue: q, role: .host(pw: pw, salt: salt), maxInbound: 1 << 20, maxQueued: 1 << 30)
            bad = fc
            fc.onReady = { [weak fc] in
                let junk = Wire.json(ServerMsg.poked(from: 1))!
                for _ in 0..<60_000 { fc?.sendNow(junk) }
            }
            fc.start()
        }
        l.start(queue: q)
        _ = up.wait(timeout: .now() + 5)
        let c = RoomClient()
        var got = 0, most = 0, reason: String?
        c.onMessage = { _ in got += 1; if got % 100 == 0 { usleep(1000) }; most = max(most, c.waitingMessages) }
        c.onDisconnect = { reason = $0 ?? "closed"; down.signal() }
        c.connect(to: .hostPort(host: "127.0.0.1", port: l.port!), profile: .random(), code: code)
        let ended = down.wait(timeout: .now() + 30) == .success
        expect(ended && (reason ?? "").contains("far more"), "a host that floods a joiner is hung up on (\(reason ?? "never"), after \(got) messages)")
        expect(most < 5000, "and its messages never pile up in memory (\(most) at most)")
        c.close(); l.cancel(); bad?.closeSoon(nil)
    }

    private static func attacks(port: UInt16, code: String) {
        // Someone poking at the open port with other protocols.
        if let r = Raw(port: port) {
            r.send(Data("GET / HTTP/1.1\r\nHost: x\r\n\r\n".utf8))
            let res = r.readUntilClosed(3)
            expect(res.closed && res.data.isEmpty && res.after < 1, "an HTTP request is cut off immediately, answered with nothing")
        }
        if let r = Raw(port: port) {
            r.send(frame(1, Data(#"{"hello":{"version":3}}"#.utf8)))
            let res = r.readUntilClosed(3)
            expect(res.closed && res.data.isEmpty, "the old unencrypted protocol is refused")
        }
        if let r = Raw(port: port) {
            r.send(Data([0x7F, 0xFF, 0xFF, 0xFF, 0x20]))
            let res = r.readUntilClosed(3)
            expect(res.closed && res.after < 1, "a 2 GB length header is refused before any memory is reserved")
        }
        if let r = Raw(port: port) {
            r.send(randomBytes(600))
            expect(r.readUntilClosed(3).closed, "random garbage is refused")
        }
        if let r = Raw(port: port) {
            r.send(frame(0x7F, randomBytes(100)))
            expect(r.readUntilClosed(3).closed, "a forged encrypted message before the handshake is refused")
        }
        if let r = Raw(port: port) {
            r.send(hello(version: 99))
            let res = r.readUntilClosed(3)
            expect(res.closed && res.data == frame(0x21, Data([RejectReason.version.rawValue])), "a different protocol version is turned away politely")
        }
        if let r = Raw(port: port) {
            r.send(hello(key: Data(count: 32)))
            let res = r.readUntilClosed(3)
            expect(res.closed && res.data.isEmpty, "a low-order key exchange is refused (no proof handed out)")
        }
        if let r = Raw(port: port) {
            let res = r.readUntilClosed(10)
            expect(res.closed && res.after > 4 && res.after < 8, String(format: "a silent connection is dropped (after %.1f s)", res.after))
        }
        // Takes the host's half of the handshake and then just sits there.
        if let r = Raw(port: port) {
            r.send(hello())
            let res = r.readUntilClosed(10)
            expect(res.closed && res.data.count == 5 + Handshake.serverHelloSize,
                   "without the code you get only the key exchange: no rooms, names or chat")
        }

        // Wrong code: the joiner notices the host can't prove the code and stops.
        let (_, wid, wreason) = client(port: port, code: HouseCode.normalize(HouseCode.generate())!)
        expect(wid == nil && (wreason ?? "").contains("Wrong house code"), "a wrong house code can't join")

        // Two real housemates; B turns hostile once inside.
        let (a, aID, aReason) = client(port: port, code: code)
        expect(aID != nil, "the right code joins (\(aReason ?? "ok"))")
        let (b, bID, _) = client(port: port, code: code)
        guard let aID, let bID else { return }
        var chatsFromB = 0, pokes = 0, aDropped = false, bDropped = false
        var echo = false
        let lock = NSLock()
        a.onMessage = { msg in
            lock.lock(); defer { lock.unlock() }
            switch msg {
            case let .chat(from, _, text): if from == bID { chatsFromB += 1 }; if text == "still here" { echo = true }
            case .poked: pokes += 1
            default: break
            }
        }
        a.onDisconnect = { _ in aDropped = true }
        b.onDisconnect = { _ in bDropped = true }
        for _ in 0..<60 { b.send(.poke(aID)) }
        for i in 0..<1000 { b.send(.chat("spam \(i)")) }
        for _ in 0..<2000 { b.send(.setProfile(.random())) }
        Thread.sleep(forTimeInterval: 2)
        a.send(.chat("still here"))
        Thread.sleep(forTimeInterval: 1)
        lock.lock()
        expect(pokes <= 3, "poke spam is throttled (\(pokes) of 60 got through)")
        expect(chatsFromB <= 10, "chat spam is throttled (\(chatsFromB) of 1000 got through)")
        expect(bDropped, "the flooder is disconnected")
        expect(!aDropped && echo, "everyone else stays connected and chatting")
        lock.unlock()

        // Hanging up and dialing again doesn't wash off the limits.
        lock.lock(); chatsFromB = 0; lock.unlock()
        var fromAnyone = 0, joins = 0
        a.onMessage = { msg in
            lock.lock(); defer { lock.unlock() }
            switch msg {
            case let .chat(_, _, text): if text == "again" { fromAnyone += 1 }
            case .peerLeft: joins += 1
            default: break
            }
        }
        for _ in 0..<60 {
            let (x, _, _) = client(port: port, code: code, wait: 1)
            for _ in 0..<6 { x.send(.chat("again")) }
            Thread.sleep(forTimeInterval: 0.02)
            x.close()
            Thread.sleep(forTimeInterval: 0.02)
        }
        Thread.sleep(forTimeInterval: 0.5)
        lock.lock()
        expect(joins >= 5 && joins <= 35 && fromAnyone <= 60, "coming and going 60 times in a row doesn't reset anyone's limits (\(joins) arrivals, \(fromAnyone) of 360 chats)")
        lock.unlock()
        expect(!aDropped, "and nobody else is thrown out for it")

        // Knows the code, but never says who they are.
        let quiet = FramedConnection(NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: Wire.parameters()),
                                     queue: DispatchQueue(label: "quiet"), role: .client(code: code), maxInbound: 1 << 20, maxQueued: 1 << 20)
        let gone = DispatchSemaphore(value: 0)
        quiet.onClose = { _ in gone.signal() }
        quiet.start()
        expect(gone.wait(timeout: .now() + 12) == .success && quiet.authenticated, "a connection that never says hello is let go")

        // Hundreds of connections a second.
        var flood: [Raw] = []
        for _ in 0..<1500 { if let r = Raw(port: port) { flood.append(r) }; if flood.count > 600 { flood.removeFirst(300) } }
        Thread.sleep(forTimeInterval: 0.3)
        let open = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0
        expect(open < flood.count + 150, "1500 connections in a burst don't use up the host's sockets (\(open - flood.count) open besides the attacker's)")
        flood.removeAll()
        Thread.sleep(forTimeInterval: 2.5)
        expect(!aDropped, "and everyone inside stays inside")

        crowdedDoor()
        floodingHost()

        // Connection flood: one address can't hog the host.
        var raws: [Raw] = []
        for _ in 0..<20 { if let r = Raw(port: port) { r.send(Data()); raws.append(r) } }
        let group = DispatchGroup()
        var refused = 0
        for r in raws {
            group.enter()
            DispatchQueue.global().async {
                let res = r.readUntilClosed(1.5)
                if res.closed && res.data == frame(0x21, Data([RejectReason.busy.rawValue])) { lock.lock(); refused += 1; lock.unlock() }
                group.leave()
            }
        }
        group.wait()
        expect(refused >= 16, "a connection flood from one address is turned away (\(refused) of 20)")
        raws.removeAll()
        Thread.sleep(forTimeInterval: 0.5)
        expect(!aDropped, "existing players don't notice the flood")
        a.close()
        Thread.sleep(forTimeInterval: 0.5)
        let (_, cID, cReason) = client(port: port, code: code)
        expect(cID != nil, "a real housemate can join right after the flood (\(cReason ?? "ok"))")

        // Guessing codes: after a few wrong tries the address is locked out, even with the right code.
        var lastReason = ""
        for _ in 0..<5 {
            let (_, _, r) = client(port: port, code: HouseCode.normalize(HouseCode.generate())!)
            lastReason = r ?? ""
            Thread.sleep(forTimeInterval: 0.3)
            if lastReason.contains("turned this Mac away") { break }
        }
        let (_, lockedID, lockedReason) = client(port: port, code: code)
        expect(lockedID == nil && (lockedReason ?? "").contains("turned this Mac away"),
               "after repeated wrong codes the guesser is locked out for 10 minutes")
    }
}

private struct SymmetricKeyPair {
    let k1 = SymmetricKey(size: .bits256), k2 = SymmetricKey(size: .bits256)
}
