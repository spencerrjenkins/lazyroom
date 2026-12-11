import AppKit
import Foundation
import Network
import simd

/// `LazyRoom --featuretest`: rules, physics and input checks without a network, then a real host
/// and two real game clients playing each feature through. Writes only to LAZYROOM_WORLD.
enum FeatureTest {
    static var failed = 0

    static func expect(_ cond: Bool, _ what: String) {
        print(cond ? "✓ \(what)" : "✗ \(what)")
        if !cond { failed += 1 }
    }

    static func run() -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        guard let w = ProcessInfo.processInfo.environment["LAZYROOM_WORLD"], !w.isEmpty else {
            print("Set LAZYROOM_WORLD to a scratch file first (this test saves rooms).")
            exit(2)
        }
        Sfx.muted = true
        // The simulated players save profiles and options; put this binary's settings back afterwards.
        let domain = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
        let savedPrefs = UserDefaults.standard.persistentDomain(forName: domain) ?? [:]
        print("— the engine"); engine()
        print("— parkour"); parkour()
        print("— laser tag"); laser()
        print("— computer opponents"); tactics()
        print("— made-up data"); madeUp(); backups()
        if CommandLine.arguments.contains("--offline") { print(failed == 0 ? "PASSED" : "FAILED (\(failed))"); exit(failed == 0 ? 0 : 1) }
        print("— board game rules"); rules()
        print("— pool table"); pool()
        print("— cooking"); cooking()
        print("— chase arenas"); arenas()
        print("— feet"); feet()
        print("— held keys"); heldKeys()
        print("— over the network"); network()
        UserDefaults.standard.setPersistentDomain(savedPrefs, forName: domain)
        UserDefaults.standard.synchronize()
        print(failed == 0 ? "FEATURETEST PASSED" : "FEATURETEST FAILED (\(failed))")
        exit(failed == 0 ? 0 : 1)
    }

    // MARK: Rules

    static func rules() {
        // Published perft counts: if these match, the chess move generator is right.
        let suites: [(String, String?, [Int])] = [
            ("start position", nil, [20, 400, 8902, 197281]),
            ("Kiwipete", "r3k2r/p1ppqpb1/bn2pnp1/3PN3/1p2P3/2N2Q1p/PPPBBPPP/R3K2R w KQkq -", [48, 2039, 97862]),
            ("position 3", "8/2p5/3p4/KP5r/1R3p1k/8/4P1P1/8 w - -", [14, 191, 2812, 43238]),
            ("position 4", "r3k2r/Pppp1ppp/1b3nbN/nP6/BBP1P3/q4N2/Pp1P2PP/R2Q1RK1 w kq -", [6, 264, 9467]),
            ("position 5", "rnbq1k1r/pp1Pbppp/2p5/8/2B5/8/PPP1NnPP/RNBQK2R w KQ -", [44, 1486, 62379]),
        ]
        for (name, fen, want) in suites {
            let s = fen.map(ArcadeRules.chessFromFEN) ?? ArcadeRules.new(.chess, seed: 1)
            let got = want.indices.map { ArcadeRules.chessPerft(s, $0 + 1) }
            expect(got == want, "chess perft, \(name): \(got)")
        }

        for kind in ArcadeKind.allCases {
            var finished = 0, bad: String?, wins = [0, 0, 0], longest = 0
            var rng = SplitMix64(seed: 99)
            for game in 0..<12 {
                var s = ArcadeRules.new(kind, seed: UInt64(game) &+ 1)
                var moves = 0
                while s.result == -1 && moves < 6000 {
                    let legal = ArcadeRules.legalMoves(s)
                    guard let m = legal.randomElement(using: &rng) else { bad = "no legal move but the game isn't over"; break }
                    ArcadeRules.apply(&s, m)
                    moves += 1
                    if moves % 25 == 0 {
                        guard let back = try? JSONDecoder().decode(ArcadeState.self, from: JSONEncoder().encode(s)), back == s, back.sanitized() != nil else {
                            bad = "a real position didn't survive the network"; break
                        }
                    }
                }
                if s.result != -1 { finished += 1; wins[min(max(s.result, 0), 2)] += 1 }
                longest = max(longest, moves)
                if bad != nil { break }
            }
            expect(bad == nil && finished == 12, "\(kind.label): 12 random games all end (longest \(longest) moves, results \(wins))\(bad.map { ": " + $0 } ?? "")")
        }

        // The computer, seeing only what a player could see, plays legally and beats random play.
        for kind in ArcadeKind.allCases {
            var illegal = 0, cpuWins = 0, cpuLosses = 0
            var rng = SplitMix64(seed: 7)
            let games = kind == .chess || kind == .go || kind == .hex ? 2 : 6
            for game in 0..<games {
                var s = ArcadeRules.new(kind, seed: UInt64(game) &+ 500)
                let cpuSeat = game % 2
                var n = 0
                while s.result == -1 && n < 400 {
                    let legal = ArcadeRules.legalMoves(s)
                    let m: ArcadeMove?
                    if s.turn == cpuSeat {
                        m = ArcadeRules.cpuMove(ArcadeRules.view(s, seat: cpuSeat), rng: &rng)
                        if let m, !legal.contains(m) { illegal += 1 }
                    } else {
                        m = legal.randomElement(using: &rng)
                    }
                    guard let m, legal.contains(m) else { break }
                    ArcadeRules.apply(&s, m)
                    n += 1
                }
                if s.result == cpuSeat { cpuWins += 1 } else if s.result == 1 - cpuSeat { cpuLosses += 1 }
            }
            expect(illegal == 0 && cpuLosses <= cpuWins, "\(kind.label): computer legal, \(cpuWins)–\(cpuLosses) against random")
        }

        // Every legal move, from both seats, can actually be made by clicking on the board.
        for kind in ArcadeKind.allCases {
            var rng = SplitMix64(seed: 21)
            var problems: [String] = [], tried = 0
            let size = CGSize(width: 776, height: 470)
            let layout = ArcadeBoards.layout(kind, in: size)
            for flip in [false, true] {
                // Where does each cell live on screen? Sweep the board like a mouse would.
                var spots: [Int: CGPoint] = [:]
                var y: CGFloat = 0
                while y < size.height {
                    var x: CGFloat = 0
                    while x < size.width {
                        if let c = ArcadeBoards.hit(kind, at: CGPoint(x: x, y: y), layout: layout, flip: flip), spots[c] == nil { spots[c] = CGPoint(x: x, y: y) }
                        x += 3
                    }
                    y += 3
                }
                let seat = flip ? 1 : 0
                for game in 0..<3 {
                    var s = ArcadeRules.new(kind, seed: UInt64(game) &+ 77)
                    var n = 0
                    while s.result == -1 && n < 140 {
                        n += 1
                        let legal = ArcadeRules.legalMoves(s)
                        if s.turn == seat {
                            let v = ArcadeRules.view(s, seat: seat)
                            for m in legal.shuffled(using: &rng).prefix(kind == .nim ? 40 : 12) {
                                tried += 1
                                if let why = clickThrough(v, m, kind: kind, spots: spots) {
                                    if problems.count < 3 { problems.append("\(m): \(why)") }
                                }
                            }
                        }
                        guard let m = legal.randomElement(using: &rng) else { break }
                        ArcadeRules.apply(&s, m)
                    }
                }
            }
            expect(problems.isEmpty && tried > 0, "\(kind.label): every move is reachable by clicking (\(tried) tried) \(problems)")
        }

        // Secrets stay with the host.
        let sea = ArcadeRules.new(.battleship, seed: 3)
        let v0 = ArcadeRules.view(sea, seat: 0)
        expect(sea.cells[100..<200].contains(1) && !v0.cells[100..<200].contains(1) && v0.cells[0..<100].contains(1),
               "battleship: you see your fleet and not theirs")
        let cards = ArcadeRules.new(.memory, seed: 3)
        expect(ArcadeRules.view(cards, seat: 0).cells.allSatisfy { $0 == 0 } && cards.cells.contains { $0 != 0 }, "memory: face-down cards are not sent")
    }

    /// Clicks the way a player would to make move `m`. nil if it worked, otherwise what went wrong.
    static func clickThrough(_ v: ArcadeState, _ m: ArcadeMove, kind: ArcadeKind, spots: [Int: CGPoint]) -> String? {
        // The go pass has its own button; so does nothing else.
        if kind == .go && m.a == 81 { return nil }
        func cellClicked(_ model: Int) -> Int? { spots[model] != nil ? model : nil }
        let first: Int
        switch kind {
        case .connectFour: first = m.a
        case .battleship: first = m.a + (1 - v.turn) * 100
        default: first = m.a
        }
        guard let c1 = cellClicked(first) else { return "cell \(first) can't be clicked on the board" }
        var result = ArcadeBoards.tap(v, cell: c1, selected: nil, nimTake: kind == .nim ? m.b : 1)
        if case .select(let sel) = result, kind == .chess || kind == .checkers || kind == .morris {
            guard sel == m.a else { return "clicking the piece didn't select it" }
            guard let c2 = cellClicked(m.b) else { return "cell \(m.b) can't be clicked on the board" }
            result = ArcadeBoards.tap(v, cell: c2, selected: sel, nimTake: 1)
        }
        switch result {
        case .play(let got): return got == m ? nil : "played \(got) instead"
        case .promote(let got):
            // The picker fills in c.
            return got.a == m.a && got.b == m.b ? nil : "offered a promotion for the wrong squares"
        case .select: return "the click didn't make the move"
        }
    }

    // MARK: Pool

    static func poolWorld() -> PoolWorld {
        let t = RoomItem(id: 1, kind: .poolTable, x: 0, z: 0, rot: 0, color: FurnitureKind.poolTable.spec.defaultColor)
        return PoolWorld(item: t, roomHalf: [4, 4], boxes: [], people: [(1, [0, 0, 2.2], "A"), (2, [0, 0, -2.2], "B")], catOwners: [1])
    }

    /// Runs one shot to rest. nil if it never came to rest.
    static func settle(_ g: PoolGame, _ w: PoolWorld, shooter: UInt32, angle: Float, power: Float, elevation: Float) -> [PoolEvent]? {
        var events = g.shoot(by: shooter, angle: angle, power: power, elevation: elevation)
        var frames = 0
        while g.rolling {
            events += g.step(1.0 / 60, world: w)
            frames += 1
            if frames > 60 * 90 { return nil }
        }
        return events
    }

    static func pool() {
        let w = poolWorld()
        var overs = 0, stuck = 0, outside = 0, nan = 0, shots = 0
        var rng = SplitMix64(seed: 11)
        for seed in 0..<8 {
            let g = PoolGame(item: 1, seed: UInt64(seed) &+ 10)
            _ = g.join(1, name: "A"); _ = g.join(2, name: "B")
            var n = 0
            while g.info.phase != .over && n < 900 {
                // Aim at a legal-looking ball: games actually progress.
                let cur = g.info.current
                guard let cue = g.info.balls.first(where: { $0.id == 0 }) else { break }
                let seat = g.info.players.firstIndex(of: cur) ?? 0
                let group = g.info.groups.indices.contains(seat) ? g.info.groups[seat] : 0
                let aims = g.info.balls.filter { $0.id != 0 && $0.onTable && (group == 0 ? $0.id != 8 : PoolTable.group($0.id) == group) }
                let aim = aims.randomElement(using: &rng) ?? g.info.balls.first { $0.id == 8 }
                let d = (aim?.pos ?? .zero) - cue.pos
                let elev: Float = Int.random(in: 0..<25, using: &rng) == 0 ? 1.1 : 0
                guard settle(g, w, shooter: cur, angle: atan2(d.z, d.x), power: Float.random(in: 0.3...1, using: &rng), elevation: elev) != nil else { stuck += 1; break }
                shots += 1
                n += 1
                for b in g.info.balls {
                    if !(b.pos.x.isFinite && b.pos.y.isFinite && b.pos.z.isFinite) { nan += 1 }
                    if b.onTable && !b.escaped && (abs(b.pos.x) > PoolTable.halfX + 0.2 || abs(b.pos.z) > PoolTable.halfZ + 0.2) { outside += 1 }
                }
                if g.info.sanitized() == nil { nan += 1 }
            }
            if g.info.phase == .over { overs += 1 }
        }
        expect(stuck == 0, "every pool shot comes to rest (\(shots) shots)")
        expect(nan == 0 && outside == 0, "balls stay finite, and back on the table after every shot")
        expect(overs >= 6, "8-ball games reach a winner (\(overs) of 8)")

        // The headline gag: strike the very top of the ball and it leaves.
        var offTable = 0, flatEscapes = 0, cracks = 0
        for seed in 0..<40 {
            let g = PoolGame(item: 1, seed: UInt64(seed) &+ 100)
            _ = g.join(1, name: "A"); _ = g.join(2, name: "B")
            let ev = settle(g, w, shooter: g.info.current, angle: 0.3, power: 1, elevation: PoolTable.maxElevation) ?? []
            if ev.contains(where: { $0.kind == .foul && $0.text.contains("LEFT THE TABLE") }) { offTable += 1 }
            if ev.contains(where: { $0.kind == .crack }) { cracks += 1 }
            let flat = PoolGame(item: 1, seed: UInt64(seed) &+ 100)
            _ = flat.join(1, name: "A"); _ = flat.join(2, name: "B")
            let ev2 = settle(flat, w, shooter: flat.info.current, angle: 0.3, power: 1, elevation: 0) ?? []
            if ev2.contains(where: { $0.kind == .foul && $0.text.contains("LEFT THE TABLE") }) { flatEscapes += 1 }
        }
        expect(offTable >= 30, "a full-power strike on top of the ball leaves the table (\(offTable) of 40)")
        expect(flatEscapes == 0, "a normal shot never does")
        expect(cracks >= 1, "…and sometimes comes for your screen (\(cracks) of 40)")

        // Not your turn, not your shot; junk numbers don't move anything.
        let g = PoolGame(item: 1, seed: 5)
        _ = g.join(1, name: "A"); _ = g.join(2, name: "B")
        let other: UInt32 = g.info.current == 1 ? 2 : 1
        _ = g.shoot(by: other, angle: 0, power: 1, elevation: 0)
        let a = g.rolling
        _ = g.shoot(by: g.info.current, angle: .nan, power: 1, elevation: 0)
        expect(!a && !g.rolling, "out-of-turn and NaN shots are ignored")
    }

    // MARK: Cooking

    static func cooking() {
        var sigs = Set<String>(), bad: [String] = []
        for d in DishKind.allCases where d != .mysteryStew {
            let sig = d.ingredients.map(\.rawValue).sorted().joined(separator: "+")
            if !sigs.insert(sig).inserted { bad.append("\(d) duplicates a recipe") }
            if DishKind.match(d.ingredients.reversed()) != d { bad.append("\(d) isn't matched") }
            if d.ingredients.count > kPotSize || d.ingredients.count > kBasketSize { bad.append("\(d) can't fit in the pot") }
            for i in d.ingredients where !i.inFridge && !Ingredient.allCases.contains(where: { $0.chopped == i && $0.inFridge }) { bad.append("\(d) needs \(i), which nobody can get") }
        }
        expect(bad.isEmpty, "\(DishKind.allCases.count - 1) recipes are all distinct and all makeable \(bad)")
        expect(DishKind.match([.chocolate, .fish, .egg]) == .mysteryStew, "anything else is mystery stew")
        var st = StoveState(contents: [.egg], cooking: .scrambledEggs)
        st.elapsed = 0
        expect(st.quality(at: 1) == .undercooked && st.quality(at: 8) == .perfect && st.quality(at: 16.1) == .burnt, "dishes go undercooked, perfect, burnt")
    }

    // MARK: Arenas

    static func arenas() {
        for size in ArenaSize.allCases {
            var unreachable = 0, drinks = 0, over = 0, noSpawns = 0
            for seed in 1...20 {
                let room = ArenaGenerator.makeRoom(name: "A", size: size, seed: UInt32(seed) &* 2_654_435_761)
                if room.items.count > kMaxItemsPerRoom { over += 1 }
                let grid = NavGrid(room: room, clearance: 0.32, cell: 0.3)
                let spawns = ArenaGenerator.spawnPoints(room, grid: grid)
                if spawns.count < 4 { noSpawns += 1 }
                // Lurkers must be able to get to where the players start, from every corner.
                for s in spawns where grid.findPath(from: s, to: .zero, maxExpansions: 60_000) == nil { unreachable += 1 }
                for it in room.items where it.kind == .energyDrink {
                    drinks += 1
                    if grid.findPath(from: .zero, to: SIMD2(it.x, it.z), maxExpansions: 60_000) == nil { unreachable += 1 }
                }
                if try! JSONDecoder().decode(Room.self, from: JSONEncoder().encode(room)).arena != room.arena { over += 1 }
            }
            expect(unreachable == 0 && over == 0 && noSpawns == 0 && drinks > 20, "\(size.rawValue) m arenas: every lurker spawn and drink reachable, 20 seeds, \(drinks) drinks")
        }
        let room = Room(id: 1, name: "x", width: 10, depth: 10, wallColor: RGB(hex: 0), floorColor: RGB(hex: 0),
                        items: [RoomItem(id: 2, kind: .lowWall, x: 0, z: 0, rot: 0, color: RGB(hex: 0)),
                                RoomItem(id: 3, kind: .crawlWall, x: 0, z: 2, rot: 0, color: RGB(hex: 0))])
        let g = NavGrid(room: room, clearance: 0.32, cell: 0.3)
        expect(!g.lineFree([0, -1], [0, 1]) && !g.lineFree([0, 1.5], [0, 2.5]), "lurkers can't walk through low walls or crawl gaps")
    }

    // MARK: Feet

    /// A demo game in an otherwise empty room, in first person, that we can drive frame by frame.
    static func stage(_ items: [RoomItem]) -> (GameState, AvatarState, () -> Void) {
        let s = GameState()
        s.loadDemo()
        s.aspect = 1.6
        s.drones.removeAll(); s.bursts.removeAll()
        s.rooms[0].width = 20; s.rooms[0].depth = 20
        s.rooms[0].items = items
        s.rooms[0].props = []
        s.propStates.removeAll()
        s.firstPerson = true
        s.camYaw = 0     // square onto the obstacles
        let me = s.me!
        me.emote = .none
        me.pos = .zero
        _ = s.update(dt: 1.0 / 60, now: CACurrentMediaTime())
        return (s, me, {})
    }

    final class Clock { var t = CACurrentMediaTime() }

    @discardableResult
    static func frames(_ s: GameState, _ c: Clock, _ n: Int, each: ((Int) -> Void)? = nil) -> Bool {
        var active = false
        for i in 0..<n {
            each?(i)
            active = s.update(dt: 1.0 / 60, now: c.t)
            c.t += 1.0 / 60
        }
        return active
    }

    static func feet() {
        // Which way is forward? Ask the game rather than assume.
        let (s0, m0, _) = stage([])
        let c0 = Clock()
        s0.keyPressed(Key.w, now: c0.t)
        frames(s0, c0, 30)
        let walked = simd_length(SIMD2(m0.pos.x, m0.pos.z))
        let f = simd_normalize(SIMD2(m0.pos.x, m0.pos.z))
        let alongZ = abs(f.y) > abs(f.x)
        print("  forward is \(f)")
        expect(abs(walked - kWalkSpeed * 0.5) < 0.4, "walks at walking speed (\(walked / 0.5) m/s)")

        func wall(_ k: FurnitureKind, at d: Float) -> RoomItem {
            RoomItem(id: 50, kind: k, x: f.x * d, z: f.y * d, rot: alongZ ? 0 : 1, color: k.spec.defaultColor)
        }
        func progress(_ m: AvatarState) -> Float { simd_dot(SIMD2(m.pos.x, m.pos.z), f) }

        /// Runs at a 2 m distant obstacle for 3 s, jumping (or crouching) if asked. How far did we get?
        func attempt(_ k: FurnitureKind, jump: Bool = false, crouch: Bool = false) -> (Float, Float) {
            let (s, m, _) = stage([wall(k, at: 2)])
            let c = Clock()
            s.ctrlHeld = crouch
            s.keyPressed(Key.w, now: c.t)
            var top: Float = 0
            frames(s, c, 180) { _ in
                if jump, simd_dot(SIMD2(m.pos.x, m.pos.z), f) > 1.25, !s.isAirborne { s.jump() }
                top = max(top, m.pos.y)
            }
            return (progress(m), top)
        }
        let low = attempt(.lowWall)
        expect(low.0 < 1.8, "a low wall stops a walker (\(low.0) m of 2)")
        let hop = attempt(.lowWall, jump: true)
        expect(hop.0 > 2.5 && hop.1 > FurnitureKind.lowWall.walkTop, "a jump clears it (reached \(hop.0) m, feet at \(hop.1) m)")
        let tall = attempt(.hedge, jump: true)
        expect(tall.0 < 1.8 && tall.1 <= kMaxFeetHeight, "no jump clears a maze wall (\(tall.0) m, feet at \(tall.1) m)")
        let tall2 = attempt(.arcadeWall, jump: true)
        expect(tall2.0 < 1.8, "or an arena wall (\(tall2.0) m)")
        let gapStand = attempt(.crawlWall)
        let gapHop = attempt(.crawlWall, jump: true)
        expect(gapStand.0 < 1.8 && gapHop.0 < 1.8, "a crawl gap stops anyone standing or jumping")
        let gap = attempt(.crawlWall, crouch: true)
        expect(gap.0 > 2.5, "crouching gets through it (\(gap.0) m)")

        // Land on top of what you jump onto.
        do {
            let (s, m, _) = stage([wall(.lowWall, at: 2)])
            let c = Clock()
            s.keyPressed(Key.w, now: c.t)
            var onTop = false
            frames(s, c, 200) { _ in
                let p = simd_dot(SIMD2(m.pos.x, m.pos.z), f)
                if p > 1.25, p < 1.6, !s.isAirborne { s.jump() }
                if p > 1.95, p < 2.05, m.pos.y >= FurnitureKind.lowWall.walkTop - 0.01 { onTop = true }
            }
            frames(s, c, 120)
            expect(m.pos.y == 0 || onTop, "you come back down afterwards")
        }
        // Jumping is a real arc, and a flat floor brings you back to exactly zero.
        do {
            let (s, m, _) = stage([])
            let c = Clock()
            s.jump()
            var top: Float = 0
            frames(s, c, 120) { _ in top = max(top, m.pos.y) }
            expect(top > 0.9 && top < 1.15 && m.pos.y == 0 && s.vertVel == 0, "a jump goes up about a meter and lands (\(top) m)")
            expect(!frames(s, c, 30), "standing still again lets the view sleep")
        }

        // Speeds.
        func speed(_ setup: (GameState, Clock) -> Void) -> Float {
            let (s, m, _) = stage([])
            let c = Clock()
            setup(s, c)
            let a = m.pos
            frames(s, c, 60)
            return simd_distance(SIMD2(a.x, a.z), SIMD2(m.pos.x, m.pos.z))
        }
        let sprint = speed { s, c in s.keyPressed(Key.w, now: c.t); s.keyReleased(Key.w); c.t += 0.1; s.keyPressed(Key.w, now: c.t) }
        expect(abs(sprint - kSprintSpeed) < 0.5, "double-tap W sprints (\(sprint) m/s)")
        let lateTap = speed { s, c in s.keyPressed(Key.w, now: c.t); s.keyReleased(Key.w); c.t += 0.6; s.keyPressed(Key.w, now: c.t) }
        expect(abs(lateTap - kWalkSpeed) < 0.5, "two slow taps don't (\(lateTap) m/s)")
        let slow = speed { s, c in s.shiftHeld = true; s.keyPressed(Key.w, now: c.t) }
        expect(abs(slow - kSlowSpeed) < 0.3, "Shift walks slowly (\(slow) m/s)")
        let crouch = speed { s, c in s.ctrlHeld = true; s.keyPressed(Key.w, now: c.t) }
        expect(abs(crouch - kCrouchSpeed) < 0.3, "Control crouch-walks (\(crouch) m/s)")

        // A cat on the wrong side of a long wall doesn't stay there.
        do {
            let row = (-3...3).map { RoomItem(id: UInt32(60 + $0 + 3), kind: .hedge, x: Float($0) * 1.24, z: 0, rot: 0, color: RGB(hex: 0)) }
            let (s, m, _) = stage(row)
            m.pos = [0, 0, -2]
            m.profile.cat = CatProfile()
            m.profile.cat?.personality = .clingy
            let c = Clock()
            frames(s, c, 1)
            let cat = s.cats[s.myID]
            cat?.pos = [0, 0, 2]
            cat?.mode = .follow
            frames(s, c, 240)
            expect(cat?.pos.z ?? 1 < 0, "a cat walled off from its person gets back to them (z = \(cat?.pos.z ?? 99))")
        }

        // Stance flags survive the wire, for other people's screens.
        let p = Pose(x: 0, y: 0, z: 0, yaw: 0, flags: Pose.flags(walking: true, emote: .none, seq: false, crouching: true, sprinting: true))
        var o = 0
        let f2 = Wire.poseFrame(p).payload!
        o = f2.startIndex
        let back = Wire.readPose(f2, at: &o)?.sanitized()
        expect(back?.crouching == true && back?.sprinting == true && back?.walking == true, "crouching and sprinting reach other players")
    }

    // MARK: Held keys

    static func heldKeys() {
        let (s, m, _) = stage([])
        let c = Clock()
        var physicallyDown = true
        s.keyIsDown = { _ in physicallyDown }
        s.keyPressed(Key.w, now: c.t)
        frames(s, c, 30)
        let p1 = m.pos
        expect(simd_distance(p1, .zero) > 0.5 && s.keys.contains(Key.w), "a held key walks")
        // The key-up goes to someone else (pause, a menu, Spotlight…): no keyReleased() is ever called.
        physicallyDown = false
        frames(s, c, 6)
        expect(s.keys.isEmpty, "the key is noticed up, with no key-up event")
        let p2 = m.pos
        frames(s, c, 60)
        expect(simd_distance(p2, m.pos) < 0.01 && !m.walking, "and the avatar stops")

        // Keys the system can't see (screen sharing, synthesized input) still work the old way.
        s.keyIsDown = { _ in false }
        s.keyPressed(Key.a, now: c.t)
        frames(s, c, 20)
        expect(s.keys.contains(Key.a), "input the system never reported down isn't released by the poll")
        s.keyReleased(Key.a)

        // Any interruption forgets everything, sprint included.
        s.keyIsDown = { _ in true }
        s.keyPressed(Key.w, now: c.t); s.keyReleased(Key.w); c.t += 0.1; s.keyPressed(Key.w, now: c.t)
        expect(s.sprintLatched, "(sprint latched)")
        s.forgetHeldKeys()
        frames(s, c, 3)
        expect(s.keys.isEmpty && !s.sprintLatched, "forgetting held keys drops the sprint too")
        // Letting go of W ends the sprint; pressing W again is a walk unless double-tapped.
        s.keyPressed(Key.w, now: c.t); s.keyReleased(Key.w); c.t += 0.1; s.keyPressed(Key.w, now: c.t)
        frames(s, c, 3)
        s.keyReleased(Key.w)
        frames(s, c, 3)
        c.t += 1
        s.keyPressed(Key.w, now: c.t)
        frames(s, c, 3)
        expect(!s.sprintLatched, "releasing W ends the sprint")
    }

    // MARK: Network

    /// Runs the run loop (and both games) until `cond` or the timeout.
    @discardableResult
    static func wait(_ games: [GameState], _ secs: Double, until cond: () -> Bool) -> Bool {
        let end = CACurrentMediaTime() + secs
        var last = CACurrentMediaTime()
        while CACurrentMediaTime() < end {
            if cond() { return true }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.0 / 90))
            let now = CACurrentMediaTime()
            for g in games { _ = g.update(dt: now - last, now: now) }
            last = now
        }
        return cond()
    }

    static func network() {
        let code = HouseCode.format(HouseCode.normalize(HouseCode.generate())!)
        func player(_ n: String) -> GameState {
            let g = GameState()
            g.profile = .random()
            g.profile.name = n
            g.profile.cat = nil
            g.houseCode = code
            return g
        }
        let A = player("Ann"), B = player("Ben")
        A.host(name: "Feature Test")
        let both = [A, B]
        guard wait([A], 8, until: { A.hosting != nil }), let port = A.hosting?.port else {
            expect(false, "host starts"); return
        }
        B.join(.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!), label: "test")
        guard wait(both, 8, until: { A.phase == .inRoom && B.phase == .inRoom && A.peers.count == 2 && B.peers.count == 2 }) else {
            expect(false, "players connect"); return
        }
        print("  connected")

        // — A real game with a real person.
        A.arcadeStart(.ticTacToe, cpu: false, invite: B.myID)
        expect(wait(both, 3, until: { B.pendingInvite != nil }), "an invitation reaches the other player")
        B.acceptInvite()
        B.panel = .computer
        guard wait(both, 3, until: { (A.myTable?.seats.contains(B.myID) ?? false) && A.arcadeViews[A.myTable!.id] != nil && B.myTable != nil && B.arcadeViews[B.myTable!.id] != nil }),
              let tid = A.myTable?.id else { expect(false, "both sit down"); return }
        expect(true, "they sit at the same table")
        func view(_ g: GameState) -> ArcadeState? { g.arcadeViews[tid]?.state }
        let first = A.arcadeViews[tid]!.seat == 0 ? A : B
        let second = first === A ? B : A
        // Out of turn: ignored.
        second.client?.send(.arcadeMove(tid, ArcadeMove(a: 4)))
        wait(both, 0.3) { false }
        expect(view(A)?.cells[4] == 0, "playing out of turn does nothing")
        var mover = first
        for cell in [0, 3, 1, 4, 2] {
            let before = view(A)?.moves ?? 0
            mover.client?.send(.arcadeMove(tid, ArcadeMove(a: cell)))
            _ = wait(both, 2) { (view(A)?.moves ?? 0) > before && (view(B)?.moves ?? 0) > before }
            mover = mover === first ? second : first
        }
        expect(view(A)?.result == A.arcadeViews[tid]?.state.turn || view(A)?.result == (first === A ? A.arcadeViews[tid]!.seat : 1 - A.arcadeViews[tid]!.seat),
               "the top row wins")
        expect(view(A)?.result == view(B)?.result && view(A)?.cells == view(B)?.cells, "both Macs agree on the result")
        A.client?.send(.arcadeLeave(tid)); B.client?.send(.arcadeLeave(tid))
        wait(both, 1) { A.myTable == nil && B.myTable == nil }

        // — Battleship: nothing to see in the packets.
        A.arcadeStart(.battleship, cpu: false)
        wait(both, 2) { A.myTable != nil && !(A.myTable?.open ?? true) || (B.arcadeTables.values.contains { $0.kind == .battleship }) }
        if let t = B.arcadeTables.values.first(where: { $0.kind == .battleship }) {
            B.arcadeJoin(t.id)
            wait(both, 2) { B.arcadeViews[t.id] != nil }
            let seatB = B.arcadeViews[t.id]?.seat ?? 0
            let cells = B.arcadeViews[t.id]?.state.cells ?? []
            let theirs = (1 - seatB) * 100
            expect(!cells.isEmpty && !cells[theirs..<(theirs + 100)].contains(1), "battleship over the network: the other fleet isn't sent")
            B.client?.send(.arcadeLeave(t.id)); A.client?.send(.arcadeLeave(t.id))
            wait(both, 1) { A.myTable == nil }
        } else { expect(false, "battleship table appears") }

        // — The computer answers.
        B.arcadeStart(.connectFour, cpu: true)
        if wait(both, 2, until: { B.myTable != nil && B.arcadeViews[B.myTable!.id] != nil }), let t = B.myTable {
            let turn0 = B.arcadeViews[t.id]!.state.moves
            if B.arcadeViews[t.id]!.seat == B.arcadeViews[t.id]!.state.turn { B.client?.send(.arcadeMove(t.id, ArcadeMove(a: 3))) }
            expect(wait(both, 4) { (B.arcadeViews[t.id]?.state.moves ?? 0) >= turn0 + 2 || (B.arcadeViews[t.id]?.state.moves ?? 0) >= 1 && B.arcadeViews[t.id]?.seat == B.arcadeViews[t.id]?.state.turn }, "the computer plays back")
            B.client?.send(.arcadeLeave(t.id))
            wait(both, 1) { B.myTable == nil }
        }

        // — Pool, for real, on the table in the Den.
        guard let den = A.rooms.first(where: { $0.name == "Gaming Den" }), let table = den.items.first(where: { $0.kind == .poolTable }) else {
            expect(false, "the Gaming Den has a pool table"); return
        }
        A.switchRoom(den.id); B.switchRoom(den.id)
        wait(both, 2) { A.currentRoomID == den.id && B.currentRoomID == den.id && A.peers[B.myID]?.roomID == den.id }
        A.openPool(table.id); B.openPool(table.id)
        expect(wait(both, 3) { A.poolInfos[table.id]?.players.count == 2 && B.poolInfos[table.id]?.players.count == 2 }, "two players sit down at the pool table")
        expect(A.wantsMouseCapture && A.poolAiming == table.id, "the mouse aims the cue")
        if let info = A.poolInfos[table.id] {
            let shooter = info.current == A.myID ? A : B, waiter = shooter === A ? B : A
            waiter.client?.send(.poolShoot(item: table.id, angle: 0, power: 1, elevation: 0))
            wait(both, 0.4) { false }
            expect(A.poolInfos[table.id]?.phase == .aiming, "the host ignores a shot out of turn")
            shooter.poolAim.angle = .pi
            shooter.poolAim.chargeStart = CACurrentMediaTime() - 0.7
            shooter.poolAim.charging = true
            shooter.poolChargeEnd()
            let start = waiter.poolBalls[table.id]?.map(\.pos) ?? []
            expect(wait(both, 2) { waiter.poolInfos[table.id]?.phase == .rolling }, "a shot goes out")
            var moved = false
            let settled = wait(both, 30) {
                if let now = waiter.poolBalls[table.id]?.map(\.pos), zip(now, start).contains(where: { simd_distance($0, $1) > 0.05 }) { moved = true }
                return waiter.poolInfos[table.id]?.phase != .rolling
            }
            expect(moved && settled, "the other player watches the balls roll, and it comes to rest")
            let pa = A.poolInfos[table.id]?.balls.map(\.pos) ?? [], pb = B.poolInfos[table.id]?.balls.map(\.pos) ?? []
            expect(pa == pb && !pa.isEmpty, "both Macs agree where the balls ended up")
        }
        A.closePool(); B.closePool()
        expect(wait(both, 2) { A.poolAiming == nil && B.poolAiming == nil }, "leaving the table frees the mouse")

        // — Dinner.
        guard let kitchen = A.rooms.first(where: { $0.name == "Kitchen" }),
              let stove = kitchen.items.first(where: { $0.kind == .stove }),
              let fridge = kitchen.items.first(where: { $0.kind == .fridge }),
              let counter = kitchen.items.first(where: { $0.kind == .kitchenCounter }) else {
            expect(false, "the kitchen has a stove, fridge and counter"); return
        }
        B.switchRoom(kitchen.id)
        wait(both, 2) { B.currentRoomID == kitchen.id }
        let farCorner = SIMD3<Float>(kitchen.width / 2 - 0.5, 0, kitchen.depth / 2 - 0.5)
        func standBy(_ item: RoomItem) {
            let h = item.halfExtents
            for off: SIMD2<Float> in [[0, h.y + 0.5], [0, -h.y - 0.5], [h.x + 0.5, 0], [-h.x - 0.5, 0]] {
                let p = SIMD2(item.x, item.z) + off
                if abs(p.x) < kitchen.width / 2 - 0.3, abs(p.y) < kitchen.depth / 2 - 0.3,
                   !kitchen.items.contains(where: { $0.kind.spec.solid && $0.contains(p, margin: 0.3) }) {
                    B.me?.pos = SIMD3(p.x, 0, p.y); break
                }
            }
            B.me.map { B.client?.sendPose($0.pose) }
        }
        B.me?.pos = farCorner
        B.me.map { B.client?.sendPose($0.pose) }
        _ = fridge; _ = counter
        wait(both, 0.3) { false }
        if simd_distance(SIMD2(farCorner.x, farCorner.z), SIMD2(fridge.x, fridge.z)) > 5 {
            B.client?.send(.cookTake(.egg))
            wait(both, 0.4) { false }
            expect(B.basket.isEmpty, "you can't raid the fridge from across the room")
        }
        standBy(fridge)
        wait(both, 0.2) { false }
        // A recipe needing a chop, to walk through every step.
        let dish = DishKind.allCases.filter { $0.ingredients.contains { $0.isChopped } }.min { $0.cookSeconds < $1.cookSeconds }!
        for ing in dish.ingredients {
            let base = Ingredient.allCases.first { $0.chopped == ing } ?? ing
            B.client?.send(.cookTake(base))
        }
        expect(wait(both, 2) { B.basket.count == dish.ingredients.count }, "\(dish.label): took \(dish.ingredients.count) things from the fridge")
        standBy(counter)
        wait(both, 0.2) { false }
        for ing in B.basket where ing.chopped != nil { B.client?.send(.cookChop(ing)) }
        expect(wait(both, 2) { Set(B.basket) == Set(dish.ingredients) }, "chopped what needed it at the counter")
        standBy(stove)
        wait(both, 0.2) { false }
        for ing in B.basket { B.client?.send(.cookAdd(stove: stove.id, ing)) }
        expect(wait(both, 2) { B.basket.isEmpty && B.stoveStates[stove.id]?.state.contents.count == dish.ingredients.count }, "into the pot")
        expect(wait(both, 2) { A.stoveStates[stove.id]?.state.contents.count == dish.ingredients.count }, "the other player sees the pot too")
        B.client?.send(.cookStart(stove: stove.id))
        expect(wait(both, 2) { B.stoveStates[stove.id]?.state.cooking == dish }, "cooking \(dish.label)")
        wait(both, dish.cookSeconds * 0.75) { false }
        B.client?.send(.cookServe(stove: stove.id))
        let served = wait(both, 3) { B.propStates.values.contains { $0.kind == .dish && $0.holder == B.myID } }
        let plate = B.propStates.values.first { $0.kind == .dish }
        expect(served && plate?.dish?.kind == dish && plate?.dish?.quality == .perfect, "served: \(plate?.dish?.label ?? "nothing")")
        B.useHeld()
        expect(wait(both, 3) { !B.propStates.values.contains { $0.kind == .dish } }, "and eaten")

        // A burnt stove doesn't outlive the room's stove being removed, and fridge limit holds.
        standBy(fridge)
        wait(both, 0.2) { false }
        for _ in 0..<(kBasketSize + 4) { B.client?.send(.cookTake(.egg)) }
        wait(both, 1) { B.basket.count >= kBasketSize }
        wait(both, 0.3) { false }
        expect(B.basket.count == kBasketSize, "hands hold \(kBasketSize) things at most")
        for _ in 0..<kBasketSize { B.client?.send(.cookDiscard(.egg)) }

        // — Cats.
        var prof = B.profile
        prof.cat = CatProfile()
        prof.cat?.name = "Biscuit"
        prof.cat?.personality = .clingy   // no wandering off mid-check
        B.saveProfile(prof)
        A.switchRoom(kitchen.id)
        expect(wait(both, 3) { A.avatars[B.myID]?.profile.cat?.name == "Biscuit" && A.cats[B.myID] != nil && B.cats[B.myID] != nil }, "a cat comes with its owner, on everyone's screen")
        if let bm = B.me {
            standBy(stove)
            let cat = B.cats[B.myID]
            wait(both, 6) { cat.map { simd_distance($0.pos, bm.pos) < 3 } ?? false }
            expect(cat.map { simd_distance($0.pos, bm.pos) < 3 } ?? false, "the cat catches up")
        }
        prof.cat = nil
        B.saveProfile(prof)
        expect(wait(both, 3) { A.cats[B.myID] == nil && B.cats[B.myID] == nil }, "and goes when dismissed")

        // — Maze lock. First the control: ordinary rooms can still be edited, by these same messages.
        let liveA = A.rooms.first { $0.id == kitchen.id }!
        let extra = RoomItem(id: 909_090, kind: .plant, x: 0, z: 0, rot: 0, color: RGB(hex: 0x00FF00))
        B.client?.send(.upsertItem(room: liveA.id, item: extra))
        expect(wait(both, 2) { A.rooms.first { $0.id == kitchen.id }?.items.contains { $0.id == extra.id } == true }, "(ordinary rooms stay editable)")
        B.client?.send(.removeItem(room: liveA.id, item: extra.id))
        wait(both, 1) { A.rooms.first { $0.id == kitchen.id }?.items.contains { $0.id == extra.id } == false }

        A.createRoom(name: "Locked Maze", template: .maze, mazeSize: .small)
        guard wait(both, 3, until: { A.rooms.contains { $0.name == "Locked Maze" } && B.rooms.contains { $0.name == "Locked Maze" } }), let maze = A.rooms.first(where: { $0.name == "Locked Maze" }) else {
            expect(false, "a maze is made"); return
        }
        A.switchRoom(maze.id); B.switchRoom(maze.id)
        wait(both, 2) { B.currentRoomID == maze.id && A.currentRoomID == maze.id }
        func mazeItems() -> [RoomItem] { A.rooms.first { $0.id == maze.id }?.items ?? [] }
        let wallPiece = maze.items.first { $0.kind.isMazePiece && $0.kind != .mazeStart && $0.kind != .mazeGoal && $0.kind != .teleporter }!
        let goal = maze.items.first { $0.kind == .mazeGoal }!
        let before = mazeItems()
        func tryEverything(_ who: GameState, _ phase: String) {
            who.client?.send(.removeItem(room: maze.id, item: wallPiece.id))
            var moved = goal; moved.x = 0; moved.z = 0
            who.client?.send(.upsertItem(room: maze.id, item: moved))
            who.client?.send(.upsertItem(room: maze.id, item: RoomItem(id: 919_191, kind: .mazeGoal, x: 0.5, z: 0.5, rot: 0, color: RGB(hex: 0xFFD700))))
            who.client?.send(.spawnProp(room: maze.id, prop: Prop(id: 929_292, kind: .beachBall, color: RGB(hex: 0xFF0000), pos: [0, 1, 0])))
            wait(both, 0.5) { false }
            let same = mazeItems() == before && !(A.rooms.first { $0.id == maze.id }?.props.contains { $0.id == 929_292 } ?? true)
            expect(same, "\(phase): raw edit messages can't touch the course")
        }
        tryEverything(B, "before any run")
        A.selectedItemID = goal.id
        expect(A.selectedItemID == nil, "(the maze can't be selected for editing)")
        A.editMode = true
        A.deleteSelected()
        B.startRace()
        expect(wait(both, 2) { A.races[maze.id] != nil && !A.editMode }, "starting a race closes the editor")
        tryEverything(B, "during the lobby")
        tryEverything(A, "the host too")
        A.client?.send(.deleteRoom(maze.id))
        let liveMaze = A.rooms.first { $0.id == maze.id }!
        let rs = RoomSettings(id: maze.id, name: "Renamed", width: 40, depth: 40, wallColor: liveMaze.wallColor, floorColor: liveMaze.floorColor)
        A.client?.send(.updateRoom(rs))
        A.client?.send(.regenMaze(room: maze.id, size: MazeSize.large.rawValue))
        wait(both, 0.6) { false }
        expect(A.rooms.contains { $0.id == maze.id } && mazeItems() == before, "nor delete, resize or regenerate it mid-run")
        A.editMode = true
        expect(!A.editMode, "edit mode refuses to open during a run")
        B.me?.pos = SIMD3(goal.x, 0, goal.z)
        // Stay out of the way of the next checks: go.
        A.switchRoom(kitchen.id); B.switchRoom(kitchen.id)
        wait(both, 2) { A.currentRoomID == kitchen.id && B.currentRoomID == kitchen.id }

        // — Drones.
        B.client?.send(.spawnProp(room: kitchen.id, prop: Prop(id: 939_393, kind: .droneLauncher, color: RGB(hex: 0x4488FF), pos: SIMD3(B.me?.pos.x ?? 0, 0.2, B.me?.pos.z ?? 0))))
        wait(both, 2) { B.propStates[939_393] != nil }
        B.client?.send(.grabProp(939_393))
        expect(wait(both, 2) { B.propStates[939_393]?.holder == B.myID }, "the drone launcher is picked up")
        func burst(_ n: Int) {
            for _ in 0..<n {
                B.client?.send(.fireDrone(939_393, origin: [0, 1.4, 0], dir: [0, 0.2, 1]))
                wait(both, 0.34) { false }
            }
        }
        let limit = RoomServer.maxDronesPerRoom
        burst(limit + 3)
        wait(both, 0.5) { false }
        expect(B.drones.count <= limit, "normally, at most \(limit) drones (\(B.drones.count))")
        var opts = A.houseOptions
        opts.unlimitedDrones = true
        A.setHouseOptions(opts)
        expect(wait(both, 2) { B.houseOptions.unlimitedDrones }, "the experimental option reaches everyone")
        burst(12)
        wait(both, 0.4) { false }
        let many = B.drones.count
        expect(many > limit, "with it on, drones pile up past the limit (\(many))")
        print("  (waiting out the old \(Int(RoomServer.droneLife)) s lifetime…)")
        wait(both, RoomServer.droneLife + 2) { false }
        expect(B.drones.count >= many - 1, "and don't power down on their own (\(B.drones.count) after \(Int(RoomServer.droneLife + 2)) s)")
        A.recallAllDrones()
        expect(wait(both, 3) { B.drones.isEmpty }, "the big red button powers them all down")
        opts.unlimitedDrones = false
        A.setHouseOptions(opts)
        wait(both, 1) { !B.houseOptions.unlimitedDrones }
        B.client?.send(.removeProp(room: kitchen.id, prop: 939_393))

        // — Laser tag and parkour.
        laserNetwork(A, B)
        madeUpNetwork(A, B)
        if CommandLine.arguments.contains("--laser-only") { print(failed == 0 ? "PASSED" : "FAILED (\(failed))"); exit(failed == 0 ? 0 : 1) }

        // — The chase.
        A.createRoom(name: "Arena", template: .arena, mazeSize: .small, arenaSize: .small)
        guard wait(both, 3, until: { A.rooms.contains { $0.name == "Arena" } && B.rooms.contains { $0.name == "Arena" } }), let arena = A.rooms.first(where: { $0.name == "Arena" }) else {
            expect(false, "an arena is made"); return
        }
        A.switchRoom(arena.id); B.switchRoom(arena.id)
        wait(both, 2) { A.currentRoomID == arena.id && B.currentRoomID == arena.id }
        expect(A.firstPerson, "arenas are first person")
        A.startRace()
        wait(both, 2) { B.races[arena.id] != nil }
        B.joinRace(arena.id)
        print("  (lobby…)")
        expect(wait(both, kRaceLobbySeconds + kRaceCountdownSeconds + 6) { A.races[arena.id]?.race.phase == .running }, "a chase starts")
        let items = A.rooms.first { $0.id == arena.id }?.items ?? []
        B.client?.send(.removeItem(room: arena.id, item: items[0].id))
        wait(both, 0.4) { false }
        expect(A.rooms.first { $0.id == arena.id }?.items == items, "arena layouts are locked too")
        expect(wait(both, 6) { !A.lurkers.isEmpty && !B.lurkers.isEmpty }, "lurkers appear on both Macs")
        // Drink one, and it's back a little later.
        if let can = items.first(where: { $0.kind == .energyDrink }), let sv = A.server {
            let was = A.me!.pos
            A.me!.pos = [can.x + 0.2, 0, can.z]; A.me!.targetPos = A.me!.pos
            wait(both, 0.4) { B.consumedPickups[arena.id]?.contains(can.id) == true }
            A.client?.send(.arenaPickup(room: arena.id, item: can.id))
            expect(wait(both, 2) { B.consumedPickups[arena.id]?.contains(can.id) == true }, "a drink someone takes is gone for everyone")
            A.me!.pos = was; A.me!.targetPos = was
            sv.queue.sync { if sv.chases[arena.id]?.consumed[can.id] != nil { sv.chases[arena.id]?.consumed[can.id] = sv.now + 0.5 } }
            expect(wait(both, 4) { B.consumedPickups[arena.id]?.contains(can.id) != true }, "and grows back (after \(Int(kDrinkRespawnSeconds)) s in a real game)")
        }
        var scared = false, danger = false
        // Nobody moves. It should not take long.
        let over = wait(both, 80) {
            if A.jumpScare != nil || B.jumpScare != nil { scared = true }
            if A.dangerLevel > 0 || B.dangerLevel > 0 { danger = true }
            return A.races[arena.id]?.race.phase == .done
        }
        expect(over, "standing still gets everyone caught (\(A.races[arena.id]?.race.finishers.count ?? 0) caught)")
        expect(scared && danger, "with a jump scare, after the warning glow")
        let recs = A.rooms.first { $0.id == arena.id }?.records.map(\.seconds) ?? []
        expect(!recs.isEmpty && recs == recs.sorted(by: >), "longest survivals are recorded, best first: \(recs.map { String(format: "%.1f", $0) })")
        expect(wait(both, 3) { A.lurkers.isEmpty && B.lurkers.isEmpty }, "the lurkers go home afterwards")

        B.leave()
        wait([A], 1) { A.peers.count == 1 }
        A.leave()
    }
}
