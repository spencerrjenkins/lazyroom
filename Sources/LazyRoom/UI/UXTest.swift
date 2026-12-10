import AppKit
import Foundation
import Network
import simd

/// `LazyRoom --uxtest [seed] [seconds]`: a real host plus simulated housemates, each driving
/// the actual game code with a mix of normal and odd behavior (key mashing, clicks everywhere,
/// editing mid-race, leaving mid-throw, absurd text...). Checks every game's invariants each
/// frame, and in quiet moments checks that every Mac agrees on the state of the world.
/// Writes only to LAZYROOM_WORLD.
enum UXTest {
    struct RNG: RandomNumberGenerator {
        var s: UInt64
        mutating func next() -> UInt64 {   // splitmix64: reproducible from the seed
            s &+= 0x9E3779B97F4A7C15
            var z = s
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }

    final class Player {
        let name: String
        let game = GameState()
        var log: [String] = []          // recent actions, printed when something breaks
        var stuckFrames = 0
        var lastPos = SIMD3<Float>(0, 0, 0)
        var leftAt: Double?
        var toyOverlap: [String: Double] = [:]
        var connectingSince: Double?
        var toySeen = Set<String>()
        init(_ name: String) { self.name = name }
        func did(_ s: String) {
            log.append(s)
            if log.count > 25 { log.removeFirst() }
        }
    }

    static var rng = RNG(s: 1)
    static var players: [Player] = []
    static var problems: [String: Int] = [:]    // distinct problem → times seen
    static var firstSeen: [String: [String]] = [:]
    static var actionsDone = 0
    static var code = ""
    static var port: UInt16 = 0
    static var savedPrefs: (String, [String: Any])?

    static func problemKey(_ what: String) -> String {
        what.replacingOccurrences(of: #"[-0-9.]+"#, with: "#", options: .regularExpression)
    }

    static func problem(_ p: Player, _ what: String) {
        let key = problemKey(what)
        problems[key, default: 0] += 1
        if firstSeen[key] == nil {
            firstSeen[key] = ["\(p.name): \(what)"] + p.log.suffix(12).map { "    … \($0)" }
            print("✗ \(p.name): \(what)")
        }
    }

    static func run(seed: UInt64, seconds: Double) -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        guard let w = ProcessInfo.processInfo.environment["LAZYROOM_WORLD"], !w.isEmpty else {
            print("Set LAZYROOM_WORLD to a scratch file first (this test saves rooms).")
            exit(2)
        }
        _ = w
        Sfx.muted = true
        // The simulated players save absurd profiles; put this binary's settings back afterwards.
        let domain = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
        savedPrefs = (domain, UserDefaults.standard.persistentDomain(forName: domain) ?? [:])
        rng = RNG(s: seed)
        print("uxtest seed \(seed), \(Int(seconds)) s")
        code = HouseCode.format(HouseCode.normalize(HouseCode.generate())!)

        let host = Player("Host")
        host.game.profile = .random()
        host.game.profile.name = "Host"
        host.game.houseCode = code
        players = [host]
        host.game.host(name: "UX Test House")

        var tick = 0
        var phaseEnd = CACurrentMediaTime() + 2.5
        var chaos = false
        let start = CACurrentMediaTime()
        var lastFrame = start
        var quietChecks = 0
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { _ in
            let now = CACurrentMediaTime()
            var dt = now - lastFrame
            lastFrame = now
            tick += 1

            if port == 0, let h = host.game.hosting {
                port = h.port
                for n in ["Ava", "Bo", "Cy"] {
                    let p = Player(n)
                    p.game.profile = .random()
                    p.game.profile.name = n
                    p.game.houseCode = code
                    p.game.join(.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!), label: "test")
                    players.append(p)
                }
            }

            for p in players {
                // Rejoin a while after leaving.
                if let t = p.leftAt, now - t > 1.5, p.game.phase == .lobby {
                    p.leftAt = nil
                    p.did("rejoin")
                    p.game.join(.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!), label: "test")
                }
                if chaos, p.game.phase == .inRoom, Double.random(in: 0..<1, using: &rng) < 0.22 {
                    act(p)
                    actionsDone += 1
                }
                // Occasionally a weird frame time: laptop lid closed (big), duplicate timestamps (zero).
                var frameDt = dt
                if chaos, Double.random(in: 0..<1, using: &rng) < 0.01 { frameDt = [0, 0, 7.5, 600, -1].randomElement(using: &rng)! }
                _ = p.game.update(dt: frameDt, now: now)
                if p.game.phase == .inRoom {
                    for v in p.game.invariantViolations() {
                        // Toys may sit inside furniture for a moment (it was just placed on them and
                        // the host's correction is on its way); only a lasting overlap is a bug.
                        if v.hasPrefix("toy "), v.contains(" is inside a ") {
                            let key = String(v.prefix(while: { $0 != ":" }))
                            let since = p.toyOverlap[key] ?? now
                            p.toyOverlap[key] = since
                            if now - since > 1.0, let srv = host.game.debugServer {
                                // Our copy of a toy's position only updates when it comes to rest, so ask
                                // the host: a bug only if it says the toy is at rest, inside the furniture.
                                p.toyOverlap[key] = now   // ask again in a second if it persists
                                let nums = v.split(separator: "#").dropFirst().map { UInt32($0.prefix(while: { $0.isNumber })) ?? 0 }
                                if nums.count >= 2 {
                                    srv.debugDescribe(prop: nums[0], item: nums[1]) { hostView in
                                        if hostView.contains("moving=no"), hostView.contains("inside=yes") { problem(p, v + "\n      " + hostView) }
                                    }
                                }
                            }
                            p.toySeen.insert(key)
                        } else {
                            problem(p, v)
                        }
                    }
                    p.toyOverlap = p.toyOverlap.filter { p.toySeen.contains($0.key) }
                    p.toySeen.removeAll()
                    stuckCheck(p)
                }
                if case let .connecting(msg) = p.game.phase {
                    let since = p.connectingSince ?? now
                    p.connectingSince = since
                    if now - since > 5 { problem(p, "still connecting after 5 s: \(msg)"); p.connectingSince = now }
                } else {
                    p.connectingSince = nil
                }
                if p.game.phase == .lobby, p.leftAt == nil, let m = p.game.lobbyMessage {
                    problem(p, "kicked to the lobby: \(m)")
                    p.leftAt = now
                }
            }
            dt = 0

            if now > phaseEnd {
                if chaos {
                    // Quiet: everyone lets go of everything, then we compare worlds.
                    chaos = false
                    for p in players { p.game.keys.removeAll(); p.game.cancelThrowCharge() }
                    phaseEnd = now + 3.0
                } else {
                    if port != 0 { consistencyCheck(); quietChecks += 1 }
                    if now - start > seconds { finish(quietChecks) }
                    chaos = true
                    phaseEnd = now + Double.random(in: 4...9, using: &rng)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.run()
        exit(0)
    }

    static func finish(_ checks: Int) -> Never {
        print("— \(actionsDone) actions, \(checks) consistency checks, \(problems.count) distinct problems")
        for (k, n) in problems.sorted(by: { $0.value > $1.value }) {
            print("\n[\(n)×] \(k)")
            for line in firstSeen[k] ?? [] { print("  \(line)") }
        }
        print(problems.isEmpty ? "UXTEST PASSED" : "UXTEST FOUND PROBLEMS")
        if let (domain, prefs) = savedPrefs { UserDefaults.standard.setPersistentDomain(prefs, forName: domain) }
        exit(problems.isEmpty ? 0 : 1)
    }

    /// Pressing a movement key but not moving at all for 3 s while not blocked by anything
    /// legitimate means we're stuck (e.g. inside furniture).
    static func stuckCheck(_ p: Player) {
        let g = p.game
        guard let me = g.me, let room = g.currentRoom else { return }
        let moving = !g.keys.isDisjoint(with: [Key.w, Key.a, Key.s, Key.d, Key.up, Key.down]) && !g.raceFrozen && me.emote != .sit
        let inside = room.items.contains { $0.kind.spec.solid && $0.contains(SIMD2(me.pos.x, me.pos.z), margin: 0.1) }
        if moving && inside && simd_distance(me.pos, p.lastPos) < 0.0001 {
            p.stuckFrames += 1
            if p.stuckFrames == 180 { problem(p, "stuck inside furniture while trying to walk") }
        } else {
            p.stuckFrames = 0
        }
        p.lastPos = me.pos
    }

    /// After a quiet spell every connected Mac must agree on rooms, toys and who is where.
    static func consistencyCheck() {
        let live = players.filter { $0.game.phase == .inRoom }
        guard let ref = live.first(where: { $0.name == "Host" }) ?? live.first else { return }
        let refPrint = ref.game.worldFingerprint()
        for p in live where p !== ref {
            let fp = p.game.worldFingerprint()
            if fp != refPrint {
                let diff = zip(fp, refPrint).first { $0 != $1 }
                var detail = "-"
                if let (a, b) = diff {
                    let ta = a.split(separator: " ").map(String.init), tb = b.split(separator: " ").map(String.init)
                    let sa = Set(ta), sb = Set(tb)
                    detail = "room \(ta.first ?? "?") \(ta.prefix(5).dropFirst().joined(separator: " ")) | theirs \(tb.prefix(5).dropFirst().joined(separator: " "))\n      only mine: \(ta.filter { !sb.contains($0) }.prefix(6))\n      only theirs: \(tb.filter { !sa.contains($0) }.prefix(6))"
                }
                problem(p, "world differs from \(ref.name)'s: \(fp.count) vs \(refPrint.count) rooms; \(detail)")
            }
        }
        // Everyone sees everyone else where they really are.
        let settled = !players.contains { if case .connecting = $0.game.phase { return true } else { return false } }
        let liveIDs = Set(live.map { $0.game.myID })
        for a in live {
            if settled && Set(a.game.peers.values.filter { !$0.isBot }.map(\.id)) != liveIDs {
                let names = a.game.peers.values.filter { !$0.isBot }.map(\.profile.name).sorted()
                problem(a, "sees \(names.count) people online, \(live.count) are: \(names)")
            }
            for b in live where a !== b {
                guard let seen = a.game.peers[b.game.myID] else { continue }
                if seen.roomID != b.game.currentRoomID { problem(a, "thinks \(b.name) is in another room") }
                if b.game.currentRoomID == a.game.currentRoomID, let av = a.game.avatars[b.game.myID], let real = b.game.me {
                    let d = simd_distance(SIMD2(av.pos.x, av.pos.z), SIMD2(real.pos.x, real.pos.z))
                    if d > 0.1 && !b.game.isMoving {
                        problem(a, String(format: "sees %@ %.2f m from where they are", b.name, d))
                        let pp = a.game.peers[b.game.myID]?.pose
                        print(String(format: "      real (%.2f, %.2f), drawn (%.2f, %.2f), target (%.2f, %.2f), peers entry (%.2f, %.2f), host has (%.2f, %.2f)",
                                     real.pos.x, real.pos.z, av.pos.x, av.pos.z, av.targetPos.x, av.targetPos.z,
                                     pp?.x ?? .nan, pp?.z ?? .nan,
                                     ref.game.peers[b.game.myID]?.pose.x ?? .nan, ref.game.peers[b.game.myID]?.pose.z ?? .nan))
                        print("      \(b.name) last sent \(b.game.debugLastSentPose); \(ref.game.debugServer?.debugPose(of: b.game.myID) ?? "?"); their log:")
                        for l in b.log.suffix(10) { print("        … \(l)") }
                    }
                    if av.emote == .sit && real.emote != .sit && real.emote.duration == nil { problem(a, "sees \(b.name) sitting but they're not") }
                }
            }
        }
    }

    // MARK: Behavior

    static func pick<T>(_ xs: [T]) -> T { xs.randomElement(using: &rng)! }
    static func chance(_ p: Double) -> Bool { Double.random(in: 0..<1, using: &rng) < p }
    static func ndc() -> SIMD2<Float> {
        chance(0.1) ? SIMD2(pick([-3, -1, 1, 3, 0]), pick([-3, -1, 1, 3, 0]))       // edges and off-view
                    : SIMD2(Float.random(in: -1...1, using: &rng), Float.random(in: -1...1, using: &rng))
    }

    static let weirdText = [
        "hi", "", "   ", "\n\n\n", String(repeating: "A", count: 5000), "👨‍👩‍👧‍👦🏳️‍🌈🇯🇵", "\u{202E}olleh", "Z̴̡̛̩̼a̷̧̺l̴̻g̷o", "<script>alert(1)</script>",
        "%@ %d %s %n", "\0null\0", "\u{FEFF}bom", "ﷺ﷽", "line1\nline2", "café", "😀", String(repeating: "😀", count: 400), "\\(x)", "🧔🏽‍♂️",
    ]

    static func act(_ p: Player) {
        let g = p.game
        let roll = Int.random(in: 0..<100, using: &rng)
        switch roll {
        case 0..<16:   // movement keys, including opposite pairs and keys that never get released
            let k = pick([Key.w, Key.a, Key.s, Key.d, Key.up, Key.down, Key.left, Key.right])
            if g.keys.contains(k) && chance(0.7) { g.keyReleased(k); p.did("release \(k)") } else { g.keys.insert(k); g.wake(); p.did("press \(k)") }
        case 16..<18:
            g.keys.removeAll(); p.did("release all keys")
        case 18..<28:
            let n = ndc(); g.click(ndc: n); p.did("click \(n)")
        case 28..<32:
            let dx = Float.random(in: -800...800, using: &rng), dy = Float.random(in: -800...800, using: &rng)
            if chance(0.5) { g.orbit(dx: dx, dy: dy); p.did("orbit") } else { g.look(dx: dx, dy: dy); p.did("look") }
        case 32..<34:
            let z = pick([Float(-50), -1, -0.3, 0.3, 1, 50, 0.05, -0.05]); g.zoom(z); p.did("zoom \(z)")
        case 34..<38:
            let e = pick(Emote.allCases); g.emote(e); p.did("emote \(e)")
        case 38..<40:
            g.toggleSit(); p.did("toggleSit")
        case 40..<42:
            g.editMode.toggle(); p.did("editMode → \(g.editMode)")
        case 42..<44:
            g.firstPerson.toggle(); p.did("firstPerson → \(g.firstPerson)")
        case 44..<52:
            editAction(p)
        case 52..<62:
            toyAction(p)
        case 62..<66:
            raceAction(p)
        case 66..<70 where chance(0.8):
            if chance(0.5) { challengeAction(p) } else { featureAction(p) }
        case 66..<69:
            let t = pick(weirdText); g.sendChat(t); p.did("chat \(t.prefix(20).debugDescription)")
        case 69..<71:
            let e = pick(weirdText), t = pick(weirdText)
            g.setStatus(emoji: String(e.prefix(Int.random(in: 0...40, using: &rng))), text: t); p.did("status")
        case 71..<72:
            var prof = AvatarProfile.random()
            prof.name = pick(weirdText)
            prof.bodyColor = RGB(pick([Float.nan, -5, 0.5, 99]), 0.2, 0.3)
            g.saveProfile(prof); p.did("profile name \(prof.name.prefix(10).debugDescription)")
        case 72..<74:
            if let other = g.peers.keys.filter({ $0 != g.myID }).randomElement(using: &rng) { g.poke(other); p.did("poke") }
        case 74..<79:
            if let r = g.rooms.randomElement(using: &rng) { g.switchRoom(r.id); p.did("switchRoom \(r.name)") }
        case 79..<81:
            if g.rooms.count < kMaxRooms - 2 {
                let t = pick(GameState.RoomTemplate.allCases)
                g.createRoom(name: pick(weirdText), template: t, mazeSize: pick(MazeSize.allCases)); p.did("createRoom \(t)")
            }
        case 81..<82:
            if g.rooms.count > 2, chance(0.5) { g.deleteCurrentRoom(); p.did("deleteCurrentRoom") }
        case 82..<84:
            g.aspect = pick([0, 0.001, 0.3, 1, 1.5, 3, 40, 1e6]); p.did("aspect \(g.aspect)")
        case 84..<85:
            if p.name != "Host", chance(0.4) { g.leave(); p.leftAt = CACurrentMediaTime(); p.did("leave") }
        case 85..<88:
            g.cancelWalk(); if g.selectedItemID != nil { g.selectedItemID = nil } else if g.editMode { g.editMode = false }; p.did("esc")
        case 88..<92:
            // Several inputs in the same frame.
            for _ in 0..<Int.random(in: 2...6, using: &rng) { act(p) }
        default:
            g.updateRoomSettings { s in
                switch Int.random(in: 0..<5, using: &rng) {
                case 0: s.width = pick([Float.nan, -3, 0, 3, 8, 14, 1e9])
                case 1: s.depth = pick([Float.nan, .infinity, 2.5, 9, 30])
                case 2: s.name = pick(weirdText)
                case 3: s.wallColor = RGB(pick([Float.nan, 2, 0.4]), 0, 1)
                default: s.floorColor = RGB(0.1, 0.9, 0.3)
                }
            }
            p.did("room settings")
        }
    }

    static func editAction(_ p: Player) {
        let g = p.game
        if !g.editMode { g.editMode = true; p.did("editMode on") }   // the edit panel only exists in edit mode
        switch Int.random(in: 0..<9, using: &rng) {
        case 0, 1:
            let k = pick(FurnitureKind.allCases); g.addItem(k); p.did("addItem \(k)")
        case 2:
            if let it = g.currentRoom?.items.randomElement(using: &rng) { g.selectedItemID = it.id; p.did("select item") }
        case 3: g.rotateSelected(); p.did("rotate")
        case 4: g.duplicateSelected(); p.did("duplicate")
        case 5: g.deleteSelected(); p.did("deleteSelected")
        case 6:
            // A whole drag: grab, wiggle (sometimes far outside), drop.
            let start = ndc()
            if let (id, off) = g.beginItemDrag(ndc: start) {
                for _ in 0..<Int.random(in: 1...8, using: &rng) { g.dragItem(id, offset: off, ndc: ndc(), snap: chance(0.5)) }
                if chance(0.85) { g.endItemDrag() }   // sometimes the mouse-up never comes
                p.did("drag item")
            }
        case 7:
            g.updateSelected { it in
                it.color = RGB(pick([Float.nan, 1.5, 0.3]), 0.5, 0.5)
                it.x = pick([Float.nan, 1e9, -1e9, 0, 1.3])
            }
            p.did("update selected with odd values")
        default:
            let n = ndc(); g.click(ndc: n); p.did("edit click \(n)")
        }
    }

    static func toyAction(_ p: Player) {
        let g = p.game
        switch Int.random(in: 0..<11, using: &rng) {
        case 0, 1: let k = pick(PropKind.allCases); g.spawnProp(k); p.did("spawn \(k)")
        case 2, 3: g.grabOrDrop(); p.did("grabOrDrop")
        case 4: g.useHeld(); p.did("useHeld")
        case 5: g.dropHeld(); p.did("dropHeld")
        case 6: g.beginThrowCharge(); p.did("beginThrow")
        case 7: g.releaseThrow(); p.did("releaseThrow")
        case 8: g.fireDrone(); p.did("fireDrone")
        case 9:
            if let d = g.drones.values.randomElement(using: &rng) { _ = d; g.swat(ndc: .zero); p.did("swat") }
            else if let prop = g.currentRoom?.props.randomElement(using: &rng) { g.selectedPropID = prop.id; g.removeSelectedProp(); p.did("remove toy") }
        default:
            if chance(0.15) { g.removeAllProps(); p.did("removeAllProps") }
        }
    }

    /// Everything new, at the worst possible moments.
    static func featureAction(_ p: Player) {
        let g = p.game
        switch Int.random(in: 0..<30, using: &rng) {
        case 0: g.jump(); p.did("jump")
        case 1: g.ctrlHeld.toggle(); p.did("ctrl → \(g.ctrlHeld)")
        case 2: g.shiftHeld.toggle(); p.did("shift → \(g.shiftHeld)")
        case 3: g.keyPressed(Key.w); g.keyReleased(Key.w); g.keyPressed(Key.w); p.did("double-tap W")
        case 4: g.forgetHeldKeys(); p.did("interruption")
        case 5: g.useKey(); p.did("E")
        case 6: g.panel = pick([GamePanel.computer, .kitchen]); p.did("open panel")
        case 7: g.panel = nil; p.did("close panel")
        case 8: g.arcadeStart(pick(ArcadeKind.allCases), cpu: chance(0.5), invite: g.peers.keys.randomElement(using: &rng)); p.did("arcade start")
        case 9:
            if let t = g.arcadeTables.keys.randomElement(using: &rng) {
                if chance(0.6) { g.arcadeJoin(t); p.did("arcade join") } else { g.arcadeWatch(t); p.did("arcade watch") }
            }
        case 10, 11:
            if let t = g.arcadeViews.keys.randomElement(using: &rng), let s = g.arcadeViews[t]?.state {
                let m = ArcadeRules.legalMoves(s).randomElement(using: &rng) ?? ArcadeMove(a: Int.random(in: -5...200, using: &rng))
                g.client?.send(.arcadeMove(t, m)); p.did("arcade move")
            }
        case 12: if let t = g.arcadeViews.keys.randomElement(using: &rng) { g.client?.send(.arcadeResign(t)); p.did("resign") }
        case 13: if let t = g.arcadeViews.keys.randomElement(using: &rng) { g.client?.send(.arcadeRematch(t)); p.did("rematch") }
        case 14: if let t = g.arcadeTables.keys.randomElement(using: &rng) { g.client?.send(.arcadeLeave(t)); p.did("arcade leave") }
        case 15, 16:
            if let t = g.currentRoom.flatMap({ g.poolTables($0).randomElement(using: &rng) }) { g.openPool(t.id); p.did("open pool") }
            else if let den = g.rooms.first(where: { $0.items.contains { $0.kind == .poolTable } }) { g.switchRoom(den.id); p.did("to pool room") }
        case 17: g.closePool(); p.did("close pool")
        case 18, 19:
            if g.poolAiming != nil {
                g.poolLook(dx: Float.random(in: -400...400, using: &rng), dy: Float.random(in: -200...200, using: &rng))
                g.poolChargeBegin(viaMouse: chance(0.5))
                g.poolAim.elevation = chance(0.2) ? PoolTable.maxElevation : 0
                g.poolAim.chargeStart -= Double.random(in: 0...1.5, using: &rng)
                if chance(0.8) { g.poolChargeEnd() } else { g.poolChargeCancel() }
                p.did("pool shot")
            }
        case 20:
            if let i = g.poolAiming { g.poolRerack(); _ = i; p.did("rerack") }
        case 21:
            let ing = pick(Ingredient.allCases)
            switch Int.random(in: 0..<4, using: &rng) {
            case 0: g.client?.send(.cookTake(ing))
            case 1: g.client?.send(.cookChop(ing))
            case 2: g.client?.send(.cookDiscard(ing))
            default: if let st = g.currentRoom?.items.first(where: { $0.kind == .stove }) { g.client?.send(.cookAdd(stove: st.id, ing)) }
            }
            p.did("cook \(ing)")
        case 22:
            if let st = g.currentRoom?.items.first(where: { $0.kind == .stove }) {
                g.client?.send(pick([ClientMsg.cookStart(stove: st.id), .cookServe(stove: st.id), .cookEmpty(stove: st.id)])); p.did("stove")
            } else if let k = g.rooms.first(where: { $0.items.contains { $0.kind == .stove } }) { g.switchRoom(k.id); p.did("to kitchen") }
        case 23:
            var prof = g.profile
            if prof.cat == nil {
                prof.cat = CatProfile()
                prof.cat?.name = pick(weirdText)
                prof.cat?.pattern = pick(CatPattern.allCases)
                prof.cat?.accessory = pick(CatAccessory.allCases)
                prof.cat?.personality = pick(CatPersonality.allCases)
                prof.cat?.size = pick([Float.nan, 0, 1, 9e9])
            } else if chance(0.3) { prof.cat = nil }
            g.saveProfile(prof); p.did("cat profile")
        case 24: g.meow(); p.did("meow")
        case 25: if let o = g.cats.keys.randomElement(using: &rng) { g.client?.send(.catAction(owner: o, action: "pet")); p.did("pet cat") }
        case 26:
            if let a = g.rooms.first(where: { $0.arena != nil }) {
                if g.currentRoomID != a.id { g.switchRoom(a.id); p.did("to arena") } else { g.startRace(); p.did("start chase") }
            } else if g.rooms.count < kMaxRooms - 2 {
                g.createRoom(name: "Arena", template: .arena, mazeSize: .small, arenaSize: pick(ArenaSize.allCases)); p.did("create arena")
            }
        case 27:
            var o = g.houseOptions
            o.unlimitedDrones.toggle()
            g.setHouseOptions(o); p.did("unlimited drones → \(o.unlimitedDrones)")
        case 28: g.recallAllDrones(); p.did("recall drones")
        default:
            if g.currentRoom?.arena != nil, chance(0.3) { g.newArena(pick(ArenaSize.allCases)); p.did("new arena") }
        }
    }

    /// Laser tag, parkour and the graphics settings, in no sensible order.
    static func challengeAction(_ p: Player) {
        let g = p.game
        func wild() -> SIMD3<Float> { SIMD3(pick([Float.nan, 1e30, 0, 1, -1]), pick([0, 1.2, .infinity, -4]), pick([0, 1, -1, 1e-20])) }
        if g.currentRoom?.laser == nil, g.currentRoom?.parkour == nil || chance(0.3) {
            let want = chance(0.6)
            if let r = g.rooms.first(where: { want ? $0.laser != nil : $0.parkour != nil }) { g.switchRoom(r.id); p.did("to \(r.name)") }
            else if g.rooms.count < kMaxRooms - 2 {
                g.createRoom(name: want ? "Lasers" : "Sky", template: want ? .laser : .parkour, parkour: ParkourInfo(seed: 0, level: pick([-5, 1, 5, 10, 999]), ramp: chance(0.5)))
                p.did("create \(want ? "laser" : "parkour") room")
            }
            return
        }
        let rid = g.currentRoomID
        switch Int.random(in: 0..<19, using: &rng) {
        case 16: if chance(0.5) { g.endLaser(); p.did("laser end") }
        case 17: if chance(0.5) { g.restartLaser(); p.did("laser restart") }
        case 18: g.skipResults(); g.client?.send(.skipResults(rid)); p.did("skip results")
        case 0, 1:
            var c = LaserConfig()
            c.teams = pick([0, 1, 2, 3, 4, 9, -1]); c.perTeam = pick([1, 2, 5, 10, 999, -3]); c.solo = pick([0, 2, 8, 20, 10_000]); c.fill = chance(0.8); c.skill = pick([0, 1, 2, 77])
            g.startLaser(c); p.did("laser start \(c)")
        case 2, 3: g.joinLaser(g.laserMatches.keys.randomElement(using: &rng) ?? rid, team: pick([nil, 0, 1, 2, 3, 40, -2])); p.did("laser join")
        case 4, 5: g.laserGo(); p.did("laser go")
        case 6, 7, 8: for _ in 0..<Int.random(in: 1...5, using: &rng) { g.fireLaser() }; p.did("laser fire")
        case 9: g.client?.send(.laserFire(rid, origin: wild(), dir: wild())); p.did("laser fire nonsense")
        case 10: if chance(0.4) { g.leaveLaser(); p.did("laser leave") }
        case 11: if chance(0.4) { g.newLaserMap(); p.did("new laser map") }
        case 12: g.client?.send(.parkourEnd(rid, meters: pick([Float.nan, -1, 1e30, 40]))); g.client?.send(.parkourStart(rid)); p.did("parkour nonsense")
        case 13:
            if chance(0.5) { g.restartParkour(); p.did("parkour restart") }
            else { g.setParkour(level: pick([1, 4, 10, -9, 99]), ramp: chance(0.5), newCourse: chance(0.5)); p.did("parkour settings") }
        case 14:
            if let pk = g.parkour, let me = g.me { g.putOnCourse(me, at: pk.course.stage(Int.random(in: 0...60, using: &rng)).spawn); p.did("teleport along the course (cheat)") }
        default:
            g.settings.effects = pick([-1, 0, 1, 2, 9]); g.settings.dofAmount = pick([0, 0.3, 1]); g.settings.dofAuto = chance(0.5)
            g.settings.dofDistance = pick([0, 0.5, 5, 1e9]); g.settings.renderScale = pick([0, 0.5, 1, 2])
            p.did("graphics settings")
        }
    }

    static func raceAction(_ p: Player) {
        let g = p.game
        switch Int.random(in: 0..<5, using: &rng) {
        case 0:
            if let maze = g.rooms.first(where: { $0.maze != nil }), g.currentRoomID != maze.id { g.switchRoom(maze.id); p.did("go to maze") }
            else if g.rooms.count < kMaxRooms - 2 { g.createRoom(name: "Maze", template: .maze, mazeSize: .small); p.did("create maze") }
        case 1: g.startRace(); p.did("startRace")
        case 2: if let rid = g.races.keys.randomElement(using: &rng) { g.joinRace(rid); p.did("joinRace") }
        case 3: if chance(0.3) { g.newMaze(pick(MazeSize.allCases)); p.did("newMaze") }
        default:
            // Head for the trophy directly (as if we knew the way).
            if let goal = g.currentRoom?.mazeGoal, let me = g.me {
                me.pos.x = goal.x; me.pos.z = goal.z
                p.did("teleport onto trophy (cheat)")
            }
        }
    }
}
