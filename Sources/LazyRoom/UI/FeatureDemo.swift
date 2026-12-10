import AppKit
import SwiftUI
import UniformTypeIdentifiers
import simd

/// Developer: staged scenes for `--snapshot out.png --den|--pool|--kitchen|--arena|--cats`, and
/// `--panels dir`, which draws every game board and panel to PNGs.
enum FeatureDemo {
    private static func cat(_ pattern: CatPattern, _ acc: CatAccessory, fur: UInt32, accent: UInt32, name: String) -> CatProfile {
        var c = CatProfile()
        c.pattern = pattern; c.accessory = acc; c.fur = RGB(hex: fur); c.accent = RGB(hex: accent); c.name = name
        return c
    }

    private static func strollCat(_ g: GameState, owner: UInt32, _ c: CatProfile, at p: SIMD3<Float>, yaw: Float, mode: CatState.Mode = .idle) {
        g.avatars[owner]?.profile.cat = c
        let s = CatState(owner: owner, pos: p)
        s.yaw = yaw
        s.mode = mode
        s.modeUntil = 1e12
        g.cats[owner] = s
    }

    static func load(_ g: GameState, scene: String) {
        g.loadDemo()
        for r in g.rooms.indices { g.rooms[r].props = [] }
        g.propStates.removeAll()
        switch scene {
        case "--den", "--pool":
            let i = g.rooms.firstIndex { $0.name == "Gaming Den" }!
            g.currentRoomID = g.rooms[i].id
            let table = g.rooms[i].items.first { $0.kind == .poolTable }!
            for a in g.avatars.values where a.id != g.myID { g.avatars[a.id] = nil }
            g.me?.pos = SIMD3(table.x, 0, table.z + 1.6)
            if scene == "--pool" {
                let game = PoolGame(item: table.id, seed: 3)
                _ = game.join(g.myID, name: "Spencer"); _ = game.join(2, name: "Alex")
                if game.info.current != g.myID { _ = game.leave(game.info.current); _ = game.join(9, name: "Alex") }
                g.poolInfos[table.id] = game.info
                g.poolBalls[table.id] = game.info.balls.map(PoolBallState.init)
                g.poolAiming = table.id
                g.poolAim = PoolAim(item: table.id, angle: 0.15, elevation: 0.5, charging: true, chargeStart: 1e12)
                g.firstPerson = false
            } else {
                g.firstPerson = false
                g.camYaw = 0.5
            }
        case "--kitchen":
            let i = g.rooms.firstIndex { $0.name == "Kitchen" }!
            g.currentRoomID = g.rooms[i].id
            for a in g.avatars.values where a.id != g.myID { g.avatars[a.id] = nil }
            let stove = g.rooms[i].items.first { $0.kind == .stove }!
            g.stoveStates[stove.id] = StoveClientState(state: StoveState(contents: [.egg, .milk], cooking: .scrambledEggs, elapsed: 3, chef: "Spencer"), received: CACurrentMediaTime())
            g.me?.pos = SIMD3(stove.x, 0, stove.z + 1.2)
        case "--arena":
            let room = ArenaGenerator.makeRoom(id: g.rooms[0].id, name: "Arena", size: .medium, seed: 12345)
            g.rooms[0] = room
            for a in g.avatars.values where a.id != g.myID { g.avatars[a.id] = nil }
            g.me?.pos = SIMD3(0, 0, 2.5)
            g.firstPerson = !CommandLine.arguments.contains("--overview")
            g.camYaw = .pi * 0.05
            g.fpPitch = 0
            for f in 0..<kLurkerFaces {
                let l = LurkerState(id: UInt32(f + 1), face: f, pos: SIMD3(Float(f - 2) * 2.3, 0, -2.5 - abs(Float(f - 2)) * 0.6), now: 1e12)
                g.lurkers[l.id] = l
            }
        case "--parkour":
            let info = ParkourInfo(seed: 77, level: 5, ramp: true)
            g.rooms[0] = Room.parkourRoom(id: g.rooms[0].id, name: "Parkour", info: info)
            g.cats.removeAll()
            let course = ParkourCourse(info)
            let ids = g.avatars.keys.sorted()
            g.parkour = ParkourPlay(info, at: course.stage(1).spawn)
            g.parkour?.checkpoint = 8
            for (n, id) in ids.enumerated() { g.avatars[id]?.emote = .none; g.avatars[id]?.pos = course.stage(n + 1).spawn; g.avatars[id]?.yaw = .pi }
            g.avatars[g.myID]?.pos = course.stage(CommandLine.arguments.contains("--overview") ? 6 : 1).spawn
            g.parkour?.body = ParkourBody(pos: g.avatars[g.myID]!.pos)
            g.camTarget = g.avatars[g.myID]!.pos
            g.firstPerson = !CommandLine.arguments.contains("--overview")
            g.camYaw = 0.25
            g.camPitch = 0.45
            g.camDist = 12
            g.fpPitch = -0.12
        case "--laser":
            var c = LaserConfig()
            c.teams = CommandLine.arguments.contains("--solo") ? 0 : 2
            g.rooms[0] = LaserMapGenerator.makeRoom(id: g.rooms[0].id, name: "Laser", info: LaserInfo(seed: 5, size: 24, teams: c.teams))
            g.cats.removeAll()
            var m = LaserMatch(phase: .running, organizer: 1, organizerName: "Spencer", config: c, teamScores: [120, 85], remaining: 190)
            let spots: [SIMD2<Float>] = [[-5.5, -6.2], [-7, -8.6], [-8.4, -7.4], [-6.0, -8.9]]
            for (n, id) in g.avatars.keys.sorted().enumerated() {
                guard let a = g.avatars[id] else { continue }
                a.emote = .none
                a.pos = SIMD3(spots[n % 4].x, 0, spots[n % 4].y)
                a.yaw = 0.6 - Float(n) * 0.5
                m.players.append(LaserPlayer(id: id, name: a.profile.name, team: n % 2, score: 40 + n * 10, tags: n, tagged: 1, downFor: n == 2 ? 6 : 0))
            }
            m.bases = g.rooms[0].laserBases.enumerated().map { LaserBaseState(team: $0.offset, item: $0.element.id, downFor: 0, hitsBy: [0, 1]) }
            g.laserMatches[g.rooms[0].id] = LaserMatchInfo(match: m, received: raceClock())
            g.firstPerson = !CommandLine.arguments.contains("--overview")
            g.camYaw = 0.62
            g.camPitch = 0.9
            g.camDist = 26
            g.fpPitch = -0.08
            if g.firstPerson { g.laserBeams = [LaserBeam(from: SIMD3(-7, 1.1, -8.6), to: SIMD3(-10, 1.3, -10), color: LaserTeam.colors[1], start: CACurrentMediaTime() + 3)] }
        default:   // --cats
            let ids = Array(g.avatars.keys.sorted())
            let cats = [cat(.tabby, .bell, fur: 0xE8A25C, accent: 0x9C5A28, name: "Mochi"),
                        cat(.tuxedo, .bow, fur: 0x24242A, accent: 0x111114, name: "Sir Reginald"),
                        cat(.calico, .partyHat, fur: 0xF2E6D0, accent: 0xC96A2A, name: "Pickle"),
                        cat(.siamese, .crown, fur: 0xE9DCC6, accent: 0x4A3628, name: "Duchess")]
            for (n, id) in ids.prefix(4).enumerated() {
                let x = Float(n) * 1.0 - 1.5
                strollCat(g, owner: id, cats[n], at: SIMD3(x, 0, 1.5), yaw: 0.5 - Float(n) * 0.3, mode: n == 3 ? .nap : .idle)
                g.avatars[id]?.pos = SIMD3(x, 0, 0.6)
            }
            g.firstPerson = false
            g.camYaw = 0.1
        }
    }

    @MainActor static func panels(to dir: String) -> Bool {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var ok = true
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        // A real, off-screen window: ImageRenderer can't draw buttons, lists or scroll views.
        func write<V: View>(_ name: String, _ w: CGFloat, _ h: CGFloat, _ view: V) {
            let host = NSHostingView(rootView: view.frame(width: w, height: h).background(Color(white: 0.15)))
            let win = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: w, height: h), styleMask: .borderless, backing: .buffered, defer: false)
            win.contentView = host
            win.orderBack(nil)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.25))
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { ok = false; return }
            host.cacheDisplay(in: host.bounds, to: rep)
            win.orderOut(nil)
            guard let data = rep.representation(using: .png, properties: [:]) else { ok = false; return }
            ok = ((try? data.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))) != nil) && ok
        }
        for kind in ArcadeKind.allCases {
            let g = GameState()
            g.loadDemo()
            var s = ArcadeRules.new(kind, seed: 42)
            var rng = SplitMix64(seed: 5)
            let n: Int
            switch kind {
            case .ticTacToe: n = 4
            case .chess, .checkers, .reversi: n = 18
            case .battleship: n = 40
            case .go, .gomoku, .hex: n = 30
            case .memory: n = 22
            case .dotsAndBoxes: n = 34
            case .morris: n = 21
            default: n = 7
            }
            for _ in 0..<n where s.result == -1 {
                if let m = ArcadeRules.legalMoves(s).randomElement(using: &rng) { ArcadeRules.apply(&s, m) }
            }
            let table = ArcadeTable(id: 1, kind: kind, seats: [g.myID, kArcadeCPU], names: ["Spencer", "Computer"])
            g.arcadeTables[1] = table
            g.arcadeViews[1] = ArcadeSeatView(state: ArcadeRules.view(s, seat: 0), seat: 0)
            g.openTable = 1
            write("game-\(kind.rawValue)", 800, 620, ComputerPanel().environmentObject(g))
        }
        do {
            let g = GameState()
            g.loadDemo()
            write("desktop", 800, 620, ComputerPanel().environmentObject(g))
        }
        do {
            let g = GameState()
            g.loadDemo()
            let i = g.rooms.firstIndex { $0.name == "Kitchen" }!
            g.currentRoomID = g.rooms[i].id
            let stove = g.rooms[i].items.first { $0.kind == .stove }!
            let fridge = g.rooms[i].items.first { $0.kind == .fridge }!
            g.me?.pos = SIMD3((stove.x + fridge.x) / 2, 0, (stove.z + fridge.z) / 2 + 0.8)
            g.basket = [.egg, .tomato, .choppedOnion]
            g.stoveStates[stove.id] = StoveClientState(state: StoveState(contents: [.egg, .milk], cooking: .scrambledEggs, elapsed: 3, chef: "Spencer"), received: CACurrentMediaTime())
            write("kitchen", 720, 590, KitchenPanel().environmentObject(g))
        }
        do {
            var p = AvatarProfile.random()
            for (n, pat) in CatPattern.allCases.enumerated() {
                p.cat = CatProfile()
                p.cat?.pattern = pat
                p.cat?.accessory = CatAccessory.allCases[n % CatAccessory.allCases.count]
                write("cat-\(pat.rawValue)", 150, 170, CatPreview(cat: p.cat!).background(Color.gray))
            }
        }
        // The in-room overlays, over an empty 3D view.
        do {
            let g = GameState()
            g.loadDemo()
            let i = g.rooms.firstIndex { $0.name == "Gaming Den" }!
            g.currentRoomID = g.rooms[i].id
            let table = g.rooms[i].items.first { $0.kind == .poolTable }!
            let game = PoolGame(item: table.id, seed: 3)
            _ = game.join(g.myID, name: "Spencer"); _ = game.join(9, name: "Alex")
            if game.info.current != g.myID { game.leave(9); game.leave(g.myID); _ = game.join(g.myID, name: "Spencer"); _ = game.join(9, name: "Alex") }
            var info = game.info
            info.cueGag = 2
            info.turn = info.players.firstIndex(of: g.myID) ?? 0
            info.message = "FOUL: BALL LEFT THE TABLE"
            g.poolInfos[table.id] = info
            g.poolBalls[table.id] = info.balls.map(PoolBallState.init)
            g.poolAiming = table.id
            g.poolAim = PoolAim(item: table.id, angle: 0, elevation: 0.9, charging: true, chargeStart: CACurrentMediaTime() - 0.5)
            g.poolBanner = PoolBanner(text: "FOUL: BALL LEFT THE TABLE", big: true)
            write("room-pool", 1180, 760, RoomScreen().environmentObject(g))
        }
        do {
            let g = GameState()
            g.loadDemo()
            g.rooms[0] = ArenaGenerator.makeRoom(id: g.rooms[0].id, name: "Arena", size: .medium, seed: 9)
            let rid = g.rooms[0].id
            g.currentRoomID = rid
            g.rooms[0].records = [MazeRecord(name: "Sam", seconds: 92.4, race: true), MazeRecord(name: "Spencer", seconds: 41.0, race: true)]
            g.staminaShown = 0.65
            g.nearbyHint = "E: use the computer"
            g.dangerLevel = 0.7
            write("room-arena-idle", 1180, 760, RoomScreen().environmentObject(g))
            g.races[rid] = RaceInfo(race: MazeRace(phase: .running, organizer: g.myID, organizerName: "Spencer", participants: [g.myID, 2], finishers: [], remaining: 0, elapsed: 37), received: raceClock())
            write("room-arena-chase", 1180, 760, RoomScreen().environmentObject(g))
        }
        RenderSettings.persist = false
        do {
            let g = GameState()
            load(g, scene: "--laser")
            g.phase = .inRoom
            let rid = g.currentRoomID
            let running = g.laserMatches[rid]!
            write("room-laser-running", 1180, 760, RoomScreen().environmentObject(g))
            var m = running.match
            m.phase = .lobby; m.remaining = 14
            g.laserMatches[rid] = LaserMatchInfo(match: m, received: raceClock())
            write("laser-lobby", 420, 260, LaserHUD(room: g.rooms[0]).environmentObject(g))
            m.phase = .done; m.winners = [0]; m.verdict = "Red hit Blue's home base 3 times!"
            m.bases[1].hitsBy = [3, 0]
            g.laserMatches[rid] = LaserMatchInfo(match: m, received: raceClock())
            write("laser-done", 420, 320, LaserHUD(room: g.rooms[0]).environmentObject(g))
            g.laserMatches[rid] = nil
            write("laser-setup", 420, 260, LaserHUD(room: g.rooms[0]).environmentObject(g))
            load(g, scene: "--parkour")
            g.phase = .inRoom
            let room = g.rooms[0]
            write("parkour-idle", 420, 220, ParkourHUD(room: room, info: room.parkour!).environmentObject(g))
            g.parkourHUD = ParkourHUDState(meters: 214, lives: 2, running: true, stage: 40, difficulty: 54)
            write("parkour-running", 420, 220, ParkourHUD(room: room, info: room.parkour!).environmentObject(g))
            g.settings.dofAmount = 0.4
            write("settings", 520, 720, SettingsSheet().environmentObject(g))
            write("new-room", 360, 520, NewRoomSheet().environmentObject(g))
        }
        write("crack", 1000, 640, ZStack { Color.gray; ScreenCrackOverlay(start: CACurrentMediaTime()) })
        for f in 0..<kLurkerFaces { write("lurker-\(f)", 512, 512, JumpScareOverlay(scare: JumpScare(face: f))) }
        return ok
    }
}
