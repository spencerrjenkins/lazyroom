import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import simd

@main
enum Entry {
    static func main() {
        // The default is 256 open files, and every connection is one.
        var files = rlimit()
        if getrlimit(RLIMIT_NOFILE, &files) == 0, files.rlim_cur < 4096 {
            files.rlim_cur = min(4096, files.rlim_max)
            setrlimit(RLIMIT_NOFILE, &files)
        }
        let args = CommandLine.arguments
        WorldStore.importOldPreferences()
        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            exit(Diagnostics.snapshot(to: args[i + 1]) ? 0 : 1)
        }
        if let i = args.firstIndex(of: "--bot") {
            Diagnostics.bot(address: i + 1 < args.count ? args[i + 1] : nil)   // never returns
        }
        if let i = args.firstIndex(of: "--uxtest") {
            let seed = i + 1 < args.count ? UInt64(args[i + 1]) ?? 1 : 1
            let secs = i + 2 < args.count ? Double(args[i + 2]) ?? 60 : 60
            MainActor.assumeIsolated { UXTest.run(seed: seed, seconds: secs) }
        }
        if args.contains("--securitytest") {
            SecurityTest.run()   // never returns
        }
        if args.contains("--featuretest") {
            MainActor.assumeIsolated { FeatureTest.run() }
        }
        if args.contains("--livetest") { MainActor.assumeIsolated { LiveTest.run() } }
        if args.contains("--bench") { FeatureTest.bench() }
        if args.contains("--selftest") {
            Diagnostics.selfTest()   // never returns
        }
        if let i = args.firstIndex(of: "--maze-world"), i + 1 < args.count {
            // Developer: writes a throwaway house whose first room is a maze (use with LAZYROOM_WORLD).
            let rooms = [MazeGenerator.makeRoom(name: "Maze", size: .medium), Room.livingRoom()]
            let ok = (try? JSONEncoder().encode(rooms).write(to: URL(fileURLWithPath: args[i + 1]))) != nil
            exit(ok ? 0 : 1)
        }
        if let i = args.firstIndex(of: "--panels"), i + 1 < args.count {
            exit(MainActor.assumeIsolated { FeatureDemo.panels(to: args[i + 1]) } ? 0 : 1)
        }
        if let i = args.firstIndex(of: "--icon"), i + 1 < args.count {
            exit(MainActor.assumeIsolated { Diagnostics.icon(to: args[i + 1]) } ? 0 : 1)
        }
        LazyRoomApp.main()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct LazyRoomApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var game = GameState()

    var body: some Scene {
        // One window: a second one (⌘N) would be a second camera fighting over the same game.
        Window("LazyRoom", id: "main") {
            ContentView()
                .environmentObject(game)
                .frame(minWidth: 980, minHeight: 640)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    game.saveBeforeQuit()   // the last second of edits
                }
        }
        .windowResizability(.contentMinSize)
    }
}

struct ContentView: View {
    @EnvironmentObject var game: GameState

    var body: some View {
        switch game.phase {
        case .lobby:
            LobbyView()
        case .connecting(let text):
            VStack(spacing: 14) {
                ProgressView()
                Text(text)
                Button("Cancel") { game.leave() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .inRoom:
            RoomScreen()
        }
    }
}

/// Headless checks used during development.
enum Diagnostics {
    /// Writes a 1024 px app icon PNG (build.sh turns it into AppIcon.icns).
    @MainActor static func icon(to path: String) -> Bool {
        let p = AvatarProfile(name: "", bodyColor: RGB(hex: 0x4C8DE2), headColor: RGB(hex: 0xF0C8A0), hatColor: RGB(hex: 0xF2C14E),
                              hat: .beanie, face: .wide, statusEmoji: "", statusText: "")
        let view = ZStack {
            RoundedRectangle(cornerRadius: 190, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.98, green: 0.74, blue: 0.42), Color(red: 0.86, green: 0.42, blue: 0.36)],
                                     startPoint: .top, endPoint: .bottom))
                .frame(width: 824, height: 824)
            Ellipse().fill(.black.opacity(0.18)).frame(width: 300, height: 60).offset(y: 300)
            AvatarPreview(profile: p, size: 480).offset(y: 10)
        }
        .frame(width: 1024, height: 1024)
        let r = ImageRenderer(content: view)
        r.scale = 1
        guard let img = r.cgImage,
              let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImage(dest, img, nil)
        return CGImageDestinationFinalize(dest)
    }

    /// Renders the demo house offscreen to a PNG.
    static func snapshot(to path: String) -> Bool {
        guard let device = MTLCreateSystemDefaultDevice(), let r = Renderer(device: device) else {
            print("No Metal device"); return false
        }
        let game = GameState()
        let args = CommandLine.arguments
        RenderSettings.persist = false
        func number(_ flag: String) -> Float? { args.firstIndex(of: flag).flatMap { args.indices.contains($0 + 1) ? Float(args[$0 + 1]) : nil } }
        game.settings = RenderSettings()
        if let v = number("--fx") { game.settings.effects = Int(v) }
        if let v = number("--dof") { game.settings.dofAmount = v }
        if let v = number("--focus") { game.settings.dofAuto = false; game.settings.dofDistance = v }
        let scale = number("--scale") ?? 1
        let savedFP = UserDefaults.standard.bool(forKey: "lazyroom.firstPerson")
        if let scene = ["--den", "--pool", "--kitchen", "--arena", "--cats", "--parkour", "--laser"].first(where: args.contains) {
            FeatureDemo.load(game, scene: scene)
        } else if args.contains("--maze") {
            let size: MazeSize = args.contains("--large") ? .large : args.contains("--small") ? .small : .medium
            game.loadMazeDemo(overview: args.contains("--overview"), size: size)
        } else {
            game.loadDemo()
            game.firstPerson = args.contains("--fp")
            if game.firstPerson, let me = game.me {
                game.camYaw = wrapAngle(me.yaw + .pi + 0.35)
                game.fpPitch = -0.15
            }
        }
        UserDefaults.standard.set(savedFP, forKey: "lazyroom.firstPerson")   // don't change the user's preference
        r.game = game
        game.aspect = 1280.0 / 800.0
        _ = game.update(dt: 0, now: 0)
        for _ in 0..<60 { _ = game.updateFocus(dt: 0.1) }
        let t0 = CACurrentMediaTime()
        guard let img = r.renderImage(width: 1280, height: 800, scale: scale) else { print("render failed"); return false }
        let t1 = CACurrentMediaTime()
        // Time steady-state frames (static geometry already uploaded).
        var times: [Double] = []
        for _ in 0..<60 {
            let a = CACurrentMediaTime()
            _ = r.renderImage(width: 1280, height: 800, scale: scale)
            times.append(CACurrentMediaTime() - a)
        }
        times.sort()
        print(String(format: "first frame %.1f ms, median frame (incl. readback) %.2f ms", (t1 - t0) * 1000, times[30] * 1000))
        let st = r.stats.with { $0 }
        print(String(format: "scene %.2f ms, encoding %.2f ms, GPU %.2f ms", st.build * 1000, st.encode * 1000, st.gpu * 1000))
        let url = URL(fileURLWithPath: path) as CFURL
        guard let dest = CGImageDestinationCreateWithURL(url, UTType.png.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(dest, img, nil)
        return CGImageDestinationFinalize(dest)
    }

    private static var botTimer: DispatchSourceTimer?
    private static var botClient: RoomClient?

    /// A headless housemate for testing alone: joins, says hi, walks laps.
    /// With no address it finds a host via Bonjour (like the Join list does),
    /// falling back to this Mac.
    static func bot(address: String?) -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        if let address {
            guard let ep = NetUtil.endpoint(from: address) else { print("That address doesn't look right: \(address)"); exit(1) }
            runBot(ep, label: address)
        } else {
            print("Looking for a LazyRoom host on the network…")
            let browser = NWBrowser(for: .bonjour(type: kServiceType, domain: nil), using: .tcp)
            var started = false
            browser.browseResultsChangedHandler = { results, _ in
                guard !started, let r = results.first, case let .service(name, _, _, _) = r.endpoint else { return }
                started = true
                browser.cancel()
                runBot(r.endpoint, label: name)
            }
            browser.start(queue: .main)
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                guard !started else { return }
                started = true
                browser.cancel()
                print("No host found via Bonjour; trying this Mac (127.0.0.1)…")
                runBot(NWEndpointHelper.local(kDefaultPort), label: "this Mac")
            }
        }
        dispatchMain()
    }

    private static func runBot(_ ep: NWEndpoint, label: String) {
        print("Connecting to \(label)…")
        let c = RoomClient()
        botClient = c
        var profile = AvatarProfile.random()
        profile.name = "Robo"
        profile.statusEmoji = "🤖"
        profile.statusText = "walking laps"
        profile.hat = .party
        var t: Float = 0
        var joined = false
        c.onDisconnect = { reason in
            print("Disconnected: \(reason ?? "connection closed")")
            if !joined { print("Tip: open LazyRoom, click Host, then run --bot again (or pass the host's address, e.g. --bot 192.168.1.20).") }
            exit(joined ? 0 : 1)
        }
        c.onMessage = { msg in
            switch msg {
            case let .welcome(id, house, rooms, _):
                joined = true
                print("Joined \(house) as #\(id). Walking laps; press Ctrl-C to stop.")
                c.send(.chat("beep boop, hi everyone 👋"))
                if ProcessInfo.processInfo.environment["LAZYROOM_BOT_RACE"] == "1", let r = rooms.first, r.hasCourse {
                    print("Starting a race in \(r.name).")
                    c.send(.raceStart(r.id))
                }
                let timer = DispatchSource.makeTimerSource(queue: .main)
                timer.schedule(deadline: .now(), repeating: 0.05)
                timer.setEventHandler {
                    t += 0.05
                    let a = t * 0.6
                    c.sendPose(Pose(x: 2.2 * sin(a), y: 0, z: 1.2 + 1.2 * cos(a), yaw: a + .pi / 2, flags: Pose.flags(walking: true, emote: .none)))
                }
                timer.resume()
                botTimer = timer
            case let .chat(_, _, text):
                print("chat: \(text)")
            case let .mazeRace(_, race):
                print("race: \(race.map { "\($0.phase.rawValue), \($0.participants.count) racing, \($0.finishers.count) finished" } ?? "over")")
            case let .error(text):
                print("Host says: \(text)")
            default: break
            }
        }
        guard let code = HouseCode.normalize(ProcessInfo.processInfo.environment["LAZYROOM_CODE"] ?? "") else {
            print("Set LAZYROOM_CODE to the house code shown in the host's toolbar.")
            exit(1)
        }
        c.connect(to: ep, profile: profile, code: code)
    }

    /// Checks that don't need a network: maze generation, pathfinding, emote rules.
    static func offlineChecks() -> Bool {
        var ok = true
        func expect(_ cond: Bool, _ what: String) {
            print(cond ? "✓ \(what)" : "✗ \(what)")
            if !cond { ok = false }
        }

        // Mazes: every generated maze must be solvable by an avatar (walls/pillars leave
        // walkable corridors), fit the item limit, and survive the trip through JSON.
        for size in MazeSize.allCases {
            var worst = 0, solved = 0, ratio: Float = 0, teleporters = 0
            let t0 = CACurrentMediaTime()
            let seeds = (1...12).map { UInt32($0) &* 2_654_435_761 }
            for seed in seeds {
                let room = MazeGenerator.makeRoom(name: "T", size: size, seed: seed)
                worst = max(worst, room.items.count)
                teleporters += room.items.filter { $0.kind == .teleporter }.count
                guard let st = room.mazeStart, let g = room.mazeGoal else { continue }
                let grid = NavGrid(room: room)
                if let p = grid.findPath(from: SIMD2(st.x, st.z), to: SIMD2(g.x, g.z), maxExpansions: 1_000_000), p.reached {
                    solved += 1
                    ratio += p.length / simd_distance(SIMD2(st.x, st.z), SIMD2(g.x, g.z))
                }
                if seed == seeds[0] {
                    let again = MazeGenerator.makeRoom(id: room.id, name: "T", size: size, seed: seed)
                    expect(again.items.map { $0.kind } == room.items.map { $0.kind }, "\(size) maze: same seed, same maze")
                    let data = try? JSONEncoder().encode(room)
                    let back = data.flatMap { try? JSONDecoder().decode(Room.self, from: $0) }
                    expect(back?.maze == room.maze && back?.items.count == room.items.count,
                           "\(size) maze: JSON round trip (\((data?.count ?? 0) / 1024) KB)")
                }
            }
            let ms = (CACurrentMediaTime() - t0) * 1000 / Double(seeds.count)
            print(String(format: "  %@: up to %d items, solution path %.1f× the straight-line distance on average, %.0f ms per maze incl. solving",
                         "\(size)", worst, ratio / Float(max(solved, 1)), ms))
            expect(solved == seeds.count, "\(size) mazes solvable (\(solved)/\(seeds.count))")
            expect(worst <= kMaxItemsPerRoom, "\(size) mazes within the item limit")
            expect(teleporters % 2 == 0 && teleporters > 0, "\(size) mazes have teleporter pairs")
        }

        // Pathfinding around furniture: from in front of the coffee table to behind the couch.
        let lr = Room.livingRoom()
        let grid = NavGrid(room: lr)
        let a = SIMD2<Float>(0, 0.6), b = SIMD2<Float>(0, -3.5)
        if let p = grid.findPath(from: a, to: b) {
            var prev = a
            var clear = true
            for q in p.points {
                if !grid.lineFree(prev, q) && prev != a { clear = false }
                prev = q
            }
            expect(p.reached && clear && p.length > simd_distance(a, b) + 1,
                   String(format: "path around the couch (%d waypoints, %.1f m vs %.1f m straight)", p.points.count, p.length, simd_distance(a, b)))
        } else {
            expect(false, "path around the couch")
        }
        // A goal inside furniture gets as close as possible instead of failing.
        let couch = lr.items.first { $0.kind == .couch }!
        let p2 = grid.findPath(from: a, to: SIMD2(couch.x, couch.z))
        expect(p2 != nil && !(p2!.points.isEmpty) && !grid.isBlocked(p2!.points.last!), "walking to a spot inside furniture stops next to it")

        // Click-to-walk through the real click path: project world points to the screen and click them.
        let w = GameState()
        w.loadDemo()
        w.aspect = 1.6
        w.drones.removeAll()   // the demo's drones would catch clicks (clicking a drone swats it)
        if let me = w.me {
            var t = 0.0
            func run(_ seconds: Double, until: () -> Bool = { false }) -> Int {
                var frames = 0
                while Double(frames) < seconds * 60 {
                    _ = w.update(dt: 1.0 / 60, now: t)
                    t += 1.0 / 60
                    frames += 1
                    if until() { break }
                }
                return frames
            }
            func clickAt(_ p: SIMD3<Float>) {
                let c = w.viewProj * SIMD4(p, 1)
                w.click(ndc: SIMD2(c.x / c.w, c.y / c.w))
            }
            me.emote = .none
            me.pos = SIMD3(0, 0, 0.6)
            _ = run(0.1)
            let goal = SIMD3<Float>(-2.0, 0, -3.3)   // beside and behind the couch, coffee table in the way
            clickAt(goal)
            let started = w.autoWalking
            let frames = run(10) { !w.autoWalking }
            let d = simd_distance(SIMD2(me.pos.x, me.pos.z), SIMD2(goal.x, goal.z))
            expect(started && d < 0.3, String(format: "click-to-walk routes around furniture and arrives (%.1f s, %.2f m off)", Double(frames) / 60, d))

            // Keys take over immediately and nothing keeps walking afterwards.
            clickAt(SIMD3(2.0, 0, -0.3))
            _ = run(0.2)
            w.keys.insert(Key.s)
            _ = run(0.2)
            w.keys.remove(Key.s)
            let p0 = me.pos
            _ = run(1.0)
            expect(!w.autoWalking && simd_distance(p0, me.pos) < 0.01, "WASD cancels click-to-walk; avatar stops when the key is released")

            // Clicking something else mid-walk (switching on an effect) stops the walk.
            // Looking straight down from a fixed spot, so no furniture hides the campfire.
            me.pos = SIMD3(0, 0, 1.2)
            w.camPitch = 1.4
            _ = run(1.0)
            clickAt(SIMD3(2.0, 0, 1.2))
            _ = run(0.15)
            if let fire = w.currentRoom?.items.first(where: { $0.kind == .campfire }) {
                let wasOn = fire.isOn
                clickAt(SIMD3(fire.x, 0.15, fire.z))
                let nowOn = w.currentRoom?.items.first { $0.id == fire.id }?.isOn
                let p1 = me.pos
                _ = run(0.5)
                expect(nowOn == !wasOn && !w.autoWalking && simd_distance(p1, me.pos) < 0.01, "clicking an effect mid-walk toggles it and stops walking")
            }

            // Click a couch seat from across the room: walk there, sit down.
            if let couch = w.currentRoom?.items.first(where: { $0.kind == .couch }), let seat = couch.seats.first {
                me.pos = SIMD3(1.5, 0, 1.5)
                _ = run(0.1)
                clickAt(SIMD3(seat.pos.x, 0.55, seat.pos.y))
                let f = run(10) { me.emote == .sit }
                expect(me.emote == .sit, String(format: "clicking a seat walks over and sits (%.1f s)", Double(f) / 60))
            }
        }

        // Maze mechanics, headless: teleporters, the solo timer, no autopilot over long distances.
        let mg = GameState()
        mg.loadMazeDemo(overview: false, size: .medium)
        if let me = mg.me, let room = mg.currentRoom, let st = room.mazeStart, let goal = room.mazeGoal {
            var t = 100.0
            func step(_ n: Int = 1) { for _ in 0..<n { _ = mg.update(dt: 1.0 / 60, now: t); t += 1.0 / 60 } }
            func put(_ x: Float, _ z: Float) { me.pos = SIMD3(x, 0, z); step(2) }
            let pads = room.items.filter { $0.kind == .teleporter }
            if let a = pads.first, let b = pads.first(where: { $0.id != a.id && simd_distance($0.color.v3, a.color.v3) < 0.04 }) {
                put(a.x, a.z)
                let arrived = simd_distance(SIMD2(me.pos.x, me.pos.z), SIMD2(b.x, b.z)) < 0.05
                step(30)
                let stayed = simd_distance(SIMD2(me.pos.x, me.pos.z), SIMD2(b.x, b.z)) < 0.05   // no ping-pong
                expect(arrived && stayed, "teleporter sends you to its twin, and you stay put until you step off")
            }
            put(st.x, st.z)
            let armed = mg.mazeTimer == .armed
            put(st.x + 0.9, st.z)
            var running = false
            if case .running = mg.mazeTimer { running = true }
            put(goal.x, goal.z)
            var finished = false
            if case .finished = mg.mazeTimer { finished = true }
            expect(armed && running && finished, "solo timer: armed on the pad, runs after stepping off, stops at the trophy")
            // Clicking far across the maze does nothing (no autopilot).
            put(st.x, st.z)
            mg.firstPerson = true
            let c = mg.viewProj * SIMD4(SIMD3(goal.x, 0, goal.z), 1)
            mg.click(ndc: SIMD2(c.x / c.w, c.y / c.w))
            expect(!mg.autoWalking, "no autopilot to the trophy in a maze")
        }

        // Emotes: a second jump while the first is in the air is ignored, and the sequence bit survives the wire.
        let g = GameState()
        g.loadDemo()
        if let me = g.me {
            me.emote = .none
            g.emote(.jump)
            let start = me.emoteStart, seq = me.emoteSeq
            g.emote(.jump)
            g.emote(.dance)
            expect(me.emote == .jump && me.emoteStart == start && me.emoteSeq == seq, "no new emote while one is playing")
            let payload = Wire.poseFrame(me.pose).payload!
            var o = payload.startIndex
            let wire = Wire.readPose(payload, at: &o)?.sanitized()
            expect(wire?.emoteSeq == seq && wire?.emote == .jump, "emote sequence bit survives the network")
        }

        // Click-to-walk must never stall halfway. The renderer stops calling update() the
        // moment it returns false (and nothing ambient is running), exactly as here.
        let s = GameState()
        s.loadDemo()
        s.aspect = 1.6
        s.drones.removeAll()
        s.bursts.removeAll()
        s.rooms[0].items.removeAll { $0.kind.spec.isEffect }
        s.rooms[0].props.removeAll()
        s.propStates.removeAll()
        for a in s.avatars.values where a.id != s.myID { a.walking = false; a.emote = .none }
        if let me = s.me {
            me.emote = .none
            var rng = SystemRandomNumberGenerator()
            var stalls = 0, walks = 0
            var t = CACurrentMediaTime()
            for _ in 0..<150 {
                let room = s.rooms[0]
                let goal = SIMD3<Float>(Float.random(in: -room.width / 2...room.width / 2, using: &rng), 0,
                                        Float.random(in: -room.depth / 2...room.depth / 2, using: &rng))
                if Bool.random(using: &rng) { s.firstPerson.toggle() }
                _ = s.update(dt: 1.0 / 60, now: t)   // camera up to date for the projection
                t += 1.0 / 60
                let c = s.viewProj * SIMD4(goal, 1)
                guard c.w > 0.01 else { continue }
                s.click(ndc: SIMD2(c.x / c.w, c.y / c.w))
                guard s.autoWalking else { continue }
                walks += 1
                var frames = 0
                while frames < 1200 {
                    let active = s.update(dt: 1.0 / 60, now: t)
                    t += 1.0 / 60
                    frames += 1
                    if !active && !s.hasAmbientEffects { break }   // the view goes to sleep here
                }
                if s.autoWalking { stalls += 1; s.cancelWalk() }
                t += 0.2   // let the 50 ms pose throttle and emote timers move on
            }
            expect(walks > 50 && stalls == 0, "click-to-walk never stalls when the view sleeps (\(stalls) stalls in \(walks) walks)")

            // Standing up (any emote, or E again) puts you beside the seat, not inside the couch.
            s.firstPerson = false
            let couch = s.rooms[0].items.first { $0.kind == .couch }!
            let seat = couch.seats[0]
            me.emote = .none
            me.pos = SIMD3(seat.pos.x + sin(seat.yaw) * 0.6, 0, seat.pos.y + cos(seat.yaw) * 0.6)
            s.toggleSit()
            let seated = me.emote == .sit
            s.emote(.wave)
            let inside = s.rooms[0].items.contains { $0.kind.spec.solid && $0.contains(SIMD2(me.pos.x, me.pos.z), margin: 0.05) }
            expect(seated && me.emote == .wave && !inside && me.pos.y == 0, "standing up steps off the seat, out of the furniture")

            // Someone whose pose updates stopped mid-walk (window hidden, Wi-Fi blip) stops walking
            // after a second, so it doesn't keep every other Mac drawing at full speed.
            if let other = s.avatars.values.first(where: { $0.id != s.myID }) {
                other.walking = true
                other.lastHeard = t
                _ = s.update(dt: 1.0 / 60, now: t + 0.5)
                let stillAfterHalf = other.walking
                _ = s.update(dt: 1.0 / 60, now: t + 1.5)
                expect(stillAfterHalf && !other.walking, "a silent peer's walk animation stops after a second")
            }
        }

        return ok
    }

    /// Starts a host and two clients in-process, checks welcome, chat, room edits and movement relay.
    static func selfTest() -> Never {
        print("— offline checks")
        let offlineOK = offlineChecks()
        print("— network checks")
        let code = HouseCode.normalize(HouseCode.generate())!
        let server = RoomServer(houseName: "SelfTest-\(Int.random(in: 1000...9999))", rooms: Room.defaultHouse(), code: code)
        var a: RoomClient?
        var b: RoomClient?
        var checks: [String: Bool] = ["welcomeA": false, "welcomeB": false, "peerJoin": false, "chat": false, "item": false, "snapshot": false,
                                      "toySpawn": false, "toyGrab": false, "toyFlight": false, "toyLanded": false,
                                      "droneFlying": false, "droneBump": false, "droneSwat": false, "raceInvite": false, "raceJoin": false]
        let ballID: UInt32 = 4242
        let launcherID: UInt32 = 4343
        var thrown = false
        var fired = false
        var aID: UInt32 = 0
        var swatSent = false
        var mazeID: UInt32 = 0
        var bID: UInt32 = 0
        var room: UInt32 = 0
        func check(_ k: String) {
            guard checks[k] == false else { return }
            checks[k] = true
            print("✓ \(k)")
            if checks.values.allSatisfy({ $0 }) {
                print(offlineOK ? "SELFTEST PASSED" : "SELFTEST FAILED (offline checks)")
                exit(offlineOK ? 0 : 1)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
            print("SELFTEST FAILED: \(checks.filter { !$0.value }.keys.sorted())"); exit(1)
        }
        server.onFailure = { print("server failed: \($0)"); exit(1) }
        server.onReady = { port in
            print("host listening on \(port)")
            let ep = NWEndpointHelper.local(port)
            let ca = RoomClient()
            a = ca
            ca.onMessage = { msg in
                switch msg {
                case let .welcome(id, _, rooms, _):
                    room = rooms[0].id
                    aID = id
                    ca.sendPose(Pose(x: 1.6, y: 0, z: 0.9, yaw: 0, flags: 0))   // stand somewhere clear, for the drone
                    check("welcomeA")
                    let cb = RoomClient()
                    b = cb
                    cb.onMessage = { m in
                        switch m {
                        case let .welcome(id, _, _, peers):
                            bID = id
                            if peers.count == 2 { check("welcomeB") }
                            cb.send(.chat("hello from B"))
                            var item = RoomItem(id: 777, kind: .plant, x: 1, z: 1, rot: 0, color: RGB(hex: 0x00FF00))
                            item.x = 1.5
                            cb.send(.upsertItem(room: room, item: item))
                            for i in 0..<5 { cb.sendPose(Pose(x: Float(i) * 0.1, y: 0, z: 0, yaw: 0, flags: 1)) }
                            // Toys: spawn a ball next to B, pick it up, throw it.
                            // (after the walking poses have been relayed; the host coalesces poses over 30 ms)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                cb.sendPose(Pose(x: 0, y: 0, z: 0, yaw: 0, flags: 0))
                                cb.send(.spawnProp(room: room, prop: Prop(id: ballID, kind: .beachBall, color: RGB(hex: 0xFF0000), pos: [0.5, 1, 0.5])))
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { cb.send(.grabProp(ballID)) }
                        case let .propUpserted(_, p) where p.id == ballID && p.holder == bID && !thrown:
                            thrown = true
                            cb.send(.throwProp(ballID, origin: [0, 1.3, 0.4], velocity: [0, 3, 5]))
                            // Then the drone launcher: spawn, grab, fire at A.
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                cb.send(.spawnProp(room: room, prop: Prop(id: launcherID, kind: .droneLauncher, color: RGB(hex: 0xF26B1D), pos: [-0.5, 1, 0.3])))
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { cb.send(.grabProp(launcherID)) }
                        case let .propUpserted(_, p) where p.id == launcherID && p.holder == bID && !fired:
                            fired = true
                            cb.send(.fireDrone(launcherID, origin: [0.3, 1.3, 0.2], dir: simd_normalize(SIMD3<Float>(1.3, 0, 0.7))))
                        case let .droneBump(_, target, _, _) where target == aID && !swatSent:
                            // B swats the drone (by id: the first drone is #1).
                            swatSent = true
                            cb.send(.swatDrone(1))
                        case let .droneRemoved(_, 1, popped) where popped:
                            check("droneSwat")
                            // Races: A builds a maze, walks in and starts a race; B should get the invite and join.
                            let maze = MazeGenerator.makeRoom(name: "Test maze", size: .small, seed: 7)
                            mazeID = maze.id
                            ca.send(.createRoom(maze))
                            ca.send(.joinRoom(maze.id))
                            ca.send(.raceStart(maze.id))
                        case let .mazeRace(rid, race) where rid == mazeID && race?.phase == .lobby:
                            if race?.organizer == aID {
                                check("raceInvite")
                                if race?.participants.contains(bID) == true { check("raceJoin") } else { cb.send(.raceJoin(rid)) }
                            }
                        default: break
                        }
                    }
                    cb.connect(to: ep, profile: AvatarProfile.random(), code: code)
                case .peerUpserted(let p) where p.id == bID || bID == 0:
                    check("peerJoin")
                case let .chat(from, _, text) where text == "hello from B" && from == bID:
                    check("chat")
                case let .itemUpserted(_, item) where item.id == 777 && item.x == 1.5:
                    check("item")
                case let .droneBump(_, target, from, _) where target == aID && from == bID:
                    check("droneBump")
                case let .propUpserted(_, p) where p.id == ballID:
                    if p.holder == 0 && !thrown { check("toySpawn") }
                    if p.holder == bID && bID != 0 { check("toyGrab") }
                    // Came to rest on the floor (radius 0.25) after the throw, ahead of where it was thrown from
                    // (it flies over the TV, bounces off the back wall and rolls back toward the thrower).
                    if thrown && p.holder == 0 && abs(p.pos.y - 0.25) < 0.01 && p.pos.z > 0.6 {
                        print(String(format: "  ball landed at (%.2f, %.2f, %.2f)", p.pos.x, p.pos.y, p.pos.z))
                        check("toyLanded")
                    }
                default: break
                }
            }
            ca.onDrones = { entries in
                if entries.contains(where: { $0.owner == bID }) { check("droneFlying") }
            }
            ca.onProps = { entries in
                if thrown, entries.contains(where: { $0.0 == ballID && $0.1.y > 1.3 }) { check("toyFlight") }
            }
            ca.onSnapshot = { entries in
                if entries.contains(where: { $0.0 == bID && $0.1.walking }) { check("snapshot") }
            }
            ca.connect(to: ep, profile: AvatarProfile.random(), code: code)
        }
        server.start(port: 0)
        _ = (a, b)
        dispatchMain()
    }
}

import Network
enum NWEndpointHelper {
    static func local(_ port: UInt16) -> NWEndpoint {
        .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
    }
}

/// SwiftUI's `@State` is now a compiler macro whose plugin ships only with full
/// Xcode. This alias names the underlying property wrapper so the app builds
/// with just the Command Line Tools.
typealias ViewState = SwiftUI.State
