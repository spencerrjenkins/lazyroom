import Foundation
import Network

/// Connection to a host. Decoding happens off the main thread; results are
/// delivered on the main thread.
final class RoomClient {
    let queue = DispatchQueue(label: "lazyroom.client", qos: .userInteractive)

    var onMessage: ((ServerMsg) -> Void)?
    var onSnapshot: (([(UInt32, Pose)]) -> Void)?
    var onProps: (([(UInt32, SIMD3<Float>)]) -> Void)?
    var onDrones: (([(id: UInt32, owner: UInt32, pos: SIMD3<Float>)]) -> Void)?
    var onLurkers: (([(id: UInt32, owner: UInt32, pos: SIMD3<Float>)]) -> Void)?
    var onPool: (((item: UInt32, balls: [(id: Int, pos: SIMD3<Float>, on: Bool, escaped: Bool)])) -> Void)?
    var onDisconnect: ((String?) -> Void)?

    private var conn: FramedConnection?
    private let decoder = JSONDecoder()
    /// Messages decoded but not yet dealt with on the main thread.
    private let undelivered = Locked(0)
    static let maxUndelivered = 500
    var waitingMessages: Int { undelivered.with { $0 } }
    // Far above anything a real host sends; a stream beyond this is meant to keep this Mac busy.
    private var events = TokenBucket(rate: 800, burst: 15_000)
    private var movement = TokenBucket(rate: 500, burst: 5_000)

    private func deliver(_ f: @escaping () -> Void) {
        undelivered.with { $0 += 1 }
        DispatchQueue.main.async { [self] in
            f()
            undelivered.with { $0 -= 1 }
        }
    }

    /// - code: the normalized house code. Nothing is sent until the host has proven it knows it too.
    func connect(to endpoint: NWEndpoint, profile: AvatarProfile, code: String) {
        let params = Wire.parameters()
        params.prohibitedInterfaceTypes = [.cellular]
        let fc = FramedConnection(NWConnection(to: endpoint, using: params), queue: queue,
                                  role: .client(code: code), maxInbound: kMaxHostMessage, maxQueued: 4 << 20)
        conn = fc
        fc.onReady = { [weak fc] in
            if let f = Wire.json(ClientMsg.hello(version: kProtocolVersion, profile: profile)) { fc?.sendNow(f) }
        }
        fc.backlogged = { [weak self] in (self?.undelivered.with { $0 } ?? 0) > Self.maxUndelivered }
        fc.onFrame = { [weak self, weak fc] kind, data in
            guard let self else { return }
            guard kind == .json ? self.events.take() : self.movement.take() else {
                fc?.close("The host was sending far more than any game needs, so the connection was dropped.")
                return
            }
            switch kind {
            case .json:
                guard let raw = try? self.decoder.decode(ServerMsg.self, from: data), let msg = raw.sanitized() else { return }
                self.deliver { self.onMessage?(msg) }
            case .snapshot:
                let entries = Wire.readSnapshot(data)
                self.deliver { self.onSnapshot?(entries) }
            case .props:
                let entries = Wire.readProps(data)
                self.deliver { self.onProps?(entries) }
            case .drones:
                let entries = Wire.readDrones(data)
                self.deliver { self.onDrones?(entries) }
            case .lurkers:
                let entries = Wire.readDrones(data)
                self.deliver { self.onLurkers?(entries) }
            case .pool:
                if let p = Wire.readPool(data) { self.deliver { self.onPool?(p) } }
            case .pose:
                break
            }
        }
        fc.onClose = { [weak self] reason in
            DispatchQueue.main.async { self?.onDisconnect?(reason) }
        }
        fc.start()
    }

    func send(_ msg: ClientMsg) {
        guard let f = Wire.json(msg) else { return }
        conn?.send(f)
    }

    func sendPose(_ p: Pose) {
        let f = Wire.poseFrame(p)
        conn?.send(f)
    }

    func close() {
        onDisconnect = nil
        onMessage = nil
        onSnapshot = nil
        onProps = nil
        onDrones = nil
        onLurkers = nil
        onPool = nil
        // Capture the connection itself: whoever called close() usually lets go of this
        // RoomClient right away, and a weak capture would then skip the close entirely,
        // leaving a ghost connection (and a ghost player) on the host.
        let c = conn
        conn = nil
        c?.closeSoon(nil)
    }
}

struct FoundHouse: Identifiable, Hashable {
    let name: String
    let endpoint: NWEndpoint
    var id: String { name }
}

/// Bonjour browser for hosts on the LAN.
final class HouseBrowser: ObservableObject {
    @Published var houses: [FoundHouse] = []
    private var browser: NWBrowser?

    func start() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjour(type: kServiceType, domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let found = results.compactMap { r -> FoundHouse? in
                // Anyone on the network can advertise any name: cleaned up like all other text.
                if case let .service(raw, _, _, _) = r.endpoint { let name = raw.limited(40); return name.isEmpty ? nil : FoundHouse(name: name, endpoint: r.endpoint) }
                return nil
            }
            // The same house can be seen on Wi-Fi and Ethernet at once: list it once.
            var seen = Set<String>()
            let unique = found.filter { seen.insert($0.name).inserted }.sorted { $0.name < $1.name }
            DispatchQueue.main.async { self?.houses = Array(unique.prefix(40)) }
        }
        browser = b
        b.start(queue: .main)
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }
}

enum NetUtil {
    /// Is this remote address on a network this Mac is directly attached to (its own
    /// Wi-Fi/Ethernet subnets, or this Mac itself)? Also returns a key that
    /// identifies the address, for per-address limits.
    static func classify(_ endpoint: NWEndpoint) -> (local: Bool, key: String) {
        guard case let .hostPort(host, _) = endpoint else { return (false, "?") }
        var bytes: [UInt8]
        switch host {
        case .ipv4(let a): bytes = Array(a.rawValue)
        case .ipv6(let a):
            bytes = Array(a.rawValue)
            // Every link has link-local addresses, VPN tunnels too: only Ethernet, Wi-Fi and this Mac count.
            if let via = a.interface?.name, !["en", "bridge", "lo"].contains(where: via.hasPrefix) { return (false, "tunnel") }
        default: return (false, "\(host)")
        }
        // IPv4-mapped IPv6 (::ffff:a.b.c.d) → plain IPv4.
        if bytes.count == 16 && bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
            bytes = Array(bytes[12..<16])
        }
        let key = bytes.map { String(format: "%02x", $0) }.joined()
        return (isLocal(bytes), key)
    }

    static func isLocal(_ b: [UInt8]) -> Bool {
        if b.count == 4 {
            if b[0] == 127 { return true }                                  // loopback
        } else if b.count == 16 {
            if b[0..<15].allSatisfy({ $0 == 0 }) && b[15] == 1 { return true }  // ::1
            if b[0] == 0xFE && (b[1] & 0xC0) == 0x80 { return true }        // fe80::/10
        } else { return false }
        // Otherwise it must fall inside the subnet of one of our Ethernet/Wi-Fi/bridge
        // interfaces. VPN tunnels (utun), cellular and anything routed are refused.
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return false }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            let name = String(cString: ifa.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge"),
                  (ifa.ifa_flags & UInt32(IFF_UP)) != 0,
                  let sa = ifa.ifa_addr, let mask = ifa.ifa_netmask else { continue }
            guard let mine = rawAddress(sa), let m = rawAddress(mask, family: sa.pointee.sa_family),
                  mine.count == b.count, m.count == b.count else { continue }
            // A /32 or /128 "subnet" means a point-to-point link; nothing else is on it.
            if m.allSatisfy({ $0 == 0xFF }) { continue }
            if zip(zip(mine, m), b).allSatisfy({ ($0.0 & $0.1) == ($1 & $0.1) }) { return true }
        }
        return false
    }

    private static func rawAddress(_ sa: UnsafeMutablePointer<sockaddr>, family: sa_family_t? = nil) -> [UInt8]? {
        switch family ?? sa.pointee.sa_family {
        case sa_family_t(AF_INET):
            return sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { p in
                withUnsafeBytes(of: p.pointee.sin_addr) { Array($0) }
            }
        case sa_family_t(AF_INET6):
            return sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { p in
                withUnsafeBytes(of: p.pointee.sin6_addr) { Array($0) }
            }
        default: return nil
        }
    }

    /// Best-effort LAN IPv4 address of this Mac, for manual joins.
    static func lanAddress() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var best: String?
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: ifa.ifa_name)
            guard name.hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let s = String(cString: host)
                if name == "en0" { return s }
                best = best ?? s
            }
        }
        return best
    }

    /// Parses "192.168.1.5", "nicks-mac.local" or "host:port".
    static func endpoint(from text: String) -> NWEndpoint? {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return nil }
        var host = t
        var port = kDefaultPort
        if t.hasPrefix("["), let close = t.firstIndex(of: "]") {
            // [fe80::1%en0]:47474
            host = String(t[t.index(after: t.startIndex)..<close])
            let rest = t[t.index(after: close)...]
            if rest.hasPrefix(":"), let p = UInt16(rest.dropFirst()) { port = p }
        } else if t.filter({ $0 == ":" }).count == 1, let i = t.lastIndex(of: ":"), let p = UInt16(t[t.index(after: i)...]) {
            host = String(t[..<i])   // name:port or 1.2.3.4:port (several colons = a bare IPv6 address)
            port = p
        }
        guard !host.isEmpty, let nwPort = NWEndpoint.Port(rawValue: port) else { return nil }
        return .hostPort(host: NWEndpoint.Host(host), port: nwPort)
    }
}

/// Every client keeps a copy of the rooms it last saw, so whoever hosts next
/// starts from the latest layout.
enum WorldStore {
    static var url: URL {
        // Developer override, e.g. to test with a throwaway house.
        if let path = ProcessInfo.processInfo.environment["LAZYROOM_WORLD"], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        // The real ~/Library/Application Support, not the sandbox container's copy, so the
        // rooms stay where they've always been (the sandbox grants this one folder).
        return realHome.appendingPathComponent("Library/Application Support/LazyRoom", isDirectory: true)
            .appendingPathComponent("rooms.json")
    }

    /// The user's actual home folder (inside the sandbox, NSHomeDirectory points into the container).
    static var realHome: URL {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir { return URL(fileURLWithPath: String(cString: dir), isDirectory: true) }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    /// First sandboxed launch: settings now live in the container, so bring over the
    /// avatar, house code and preferences saved by earlier (unsandboxed) versions.
    static func importOldPreferences() {
        let d = UserDefaults.standard
        guard !d.bool(forKey: "lazyroom.prefsImported") else { return }
        defer { d.set(true, forKey: "lazyroom.prefsImported") }
        guard let id = Bundle.main.bundleIdentifier else { return }
        let old = realHome.appendingPathComponent("Library/Preferences/\(id).plist")
        guard let data = try? Data(contentsOf: old), data.count < 1 << 20,
              let dict = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else { return }
        for (k, v) in dict where k.hasPrefix("lazyroom.") && d.object(forKey: k) == nil { d.set(v, forKey: k) }
    }

    static func load() -> [Room]? {
        // Refuse absurdly large files rather than decoding them into memory.
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int, size > 64 << 20 { return nil }
        guard let d = try? Data(contentsOf: url) else { return nil }
        if let rooms = try? JSONDecoder().decode([Room].self, from: d) { return rooms }
        // Can't be read (damaged, or from a newer version). The next save would overwrite it, so
        // put it aside instead of losing it, and fall back on the copy from an hour ago.
        let aside = url.deletingLastPathComponent().appendingPathComponent("rooms.unreadable.json")
        try? FileManager.default.removeItem(at: aside)
        try? FileManager.default.moveItem(at: url, to: aside)
        return (try? Data(contentsOf: backupURL)).flatMap { try? JSONDecoder().decode([Room].self, from: $0) }
    }

    /// The copy kept before the last overwrite, in case a host wiped or vandalized the rooms.
    static var backupURL: URL { url.deletingLastPathComponent().appendingPathComponent("rooms.previous.json") }

    /// Copies of the rooms from before each visit or evening of hosting. Joining a house replaces your
    /// saved rooms with theirs, so there has to be a way back to your own.
    static var backupFolder: URL { url.deletingLastPathComponent().appendingPathComponent("Backups", isDirectory: true) }
    static let backupsKept = 20
    private static var backupDue = true        // only touched on saveQueue

    /// A house was just entered: the next save sets the current file aside first.
    static func houseEntered() { saveQueue.async { backupDue = true } }

    private static func backUp() {
        guard backupDue else { return }
        backupDue = false
        let fm = FileManager.default
        guard let current = try? Data(contentsOf: url) else { return }
        try? fm.createDirectory(at: backupFolder, withIntermediateDirectories: true)
        func all() -> [URL] {
            ((try? fm.contentsOfDirectory(at: backupFolder, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.lastPathComponent.hasPrefix("rooms ") && $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        if let newest = all().last, (try? Data(contentsOf: newest)) == current { return }      // nothing changed since
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        try? current.write(to: backupFolder.appendingPathComponent("rooms \(f.string(from: Date())).json"), options: .atomic)
        for old in all().dropLast(backupsKept) { try? fm.removeItem(at: old) }
    }

    /// One save at a time, in order: two overlapping saves could otherwise finish out of order
    /// and leave the older rooms on disk.
    private static let saveQueue = DispatchQueue(label: "lazyroom.save", qos: .utility)

    /// Waits for any save in progress (used when quitting).
    static func flush() { saveQueue.sync {} }

    static func save(_ rooms: [Room]) {
        let u = url
        saveQueue.async {
            try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            guard let d = try? enc.encode(rooms) else { return }
            backUp()
            // Keep the previous version once per hour at most, so a burst of saves can't rotate it away.
            // (A copy keeps the original's date, so the copy is stamped with the time it was made.)
            let b = backupURL
            let fm = FileManager.default
            let backupAge = ((try? fm.attributesOfItem(atPath: b.path)[.modificationDate]) as? Date).map { -$0.timeIntervalSinceNow } ?? .infinity
            if backupAge > 3600, fm.fileExists(atPath: u.path) {
                // (Written beside it first: a copy that fails must not cost us the one we have.)
                if let old = try? Data(contentsOf: u) { try? old.write(to: b, options: .atomic) }
                try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: b.path)
            }
            try? d.write(to: u, options: .atomic)
        }
    }
}
