import AppKit
import SwiftUI

/// LazyOS: what the in-game computers run. A desktop of games, who's online, and open tables.
struct ComputerPanel: View {
    @EnvironmentObject var game: GameState
    @ViewState private var picked: ArcadeKind?
    @ViewState private var opponent: UInt32?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "desktopcomputer")
                Text("LazyOS").font(.headline)
                Text("· \(game.houseName)").foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button { game.panel = nil } label: { Label("Log off", systemImage: "power") }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(10)
            .background(Color.black.opacity(0.18))
            Divider()
            if let id = game.openTable, let t = game.arcadeTables[id] {
                GameTableView(table: t)
            } else if let mine = game.myTable, game.openTable == nil {
                // Coming back to the game you left open.
                GameTableView(table: mine)
            } else {
                desktop
            }
        }
        .frame(width: 800, height: 620)
        .background(LinearGradient(colors: [Color(red: 0.13, green: 0.17, blue: 0.3), Color(red: 0.09, green: 0.1, blue: 0.17)], startPoint: .top, endPoint: .bottom))
        .foregroundStyle(.white)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .shadow(radius: 24)
    }

    private var others: [PeerInfo] {
        game.peers.values.filter { $0.id != game.myID && !$0.isBot }.sorted { $0.profile.name < $1.profile.name }
    }

    private var desktop: some View {
        HStack(alignment: .top, spacing: 0) {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                    ForEach(ArcadeKind.allCases) { k in
                        Button { picked = k } label: {
                            VStack(spacing: 4) {
                                Text(k.emoji).font(.system(size: 30))
                                Text(k.label).font(.callout.bold()).lineLimit(1)
                                Text(k.blurb).font(.caption2).foregroundStyle(.white.opacity(0.65))
                                    .multilineTextAlignment(.center).lineLimit(3)
                            }
                            .frame(maxWidth: .infinity, minHeight: 112)
                            .padding(6)
                            .background(RoundedRectangle(cornerRadius: 10).fill(picked == k ? Color.accentColor.opacity(0.55) : Color.white.opacity(0.08)))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(12)
            }
            .frame(maxWidth: .infinity)
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                if let k = picked {
                    Text("\(k.emoji) \(k.label)").font(.title3.bold())
                    Button { game.arcadeStart(k, cpu: true) } label: { Label("Play the computer", systemImage: "cpu").frame(maxWidth: .infinity) }
                    Button { game.arcadeStart(k, cpu: false) } label: { Label("Open a table for anyone", systemImage: "person.2").frame(maxWidth: .infinity) }
                    if !others.isEmpty {
                        Text("Invite someone").font(.caption.bold()).foregroundStyle(.white.opacity(0.7))
                        ForEach(others) { p in
                            Button { game.arcadeStart(k, cpu: false, invite: p.id) } label: {
                                HStack {
                                    Circle().fill(p.profile.bodyColor.color).frame(width: 10)
                                    Text(p.profile.name).lineLimit(1)
                                    Spacer()
                                    Image(systemName: "paperplane")
                                }
                            }
                        }
                    }
                } else {
                    Text("Pick a game").font(.title3.bold())
                    Text("Play the computer, or anyone in the house, from any computer.").font(.caption).foregroundStyle(.white.opacity(0.7))
                }
                Divider()
                Text("Tables in the house").font(.caption.bold()).foregroundStyle(.white.opacity(0.7))
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        let tables = game.arcadeTables.values.sorted { $0.id < $1.id }
                        if tables.isEmpty { Text("None yet.").font(.caption).foregroundStyle(.white.opacity(0.6)) }
                        ForEach(tables) { t in
                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(t.kind.emoji) \(t.kind.label)").font(.callout.bold())
                                Text(t.names.map { $0.isEmpty ? "open seat" : $0 }.joined(separator: " vs ")).font(.caption)
                                HStack {
                                    if t.open && !t.seats.contains(game.myID) { Button("Join") { game.arcadeJoin(t.id) } }
                                    if !t.seats.contains(game.myID) { Button("Watch") { game.arcadeWatch(t.id) } }
                                }
                            }
                            .padding(6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.07)))
                        }
                    }
                }
            }
            .padding(12)
            .frame(width: 240)
        }
    }
}

/// One game in progress: names, whose turn, the board, and the way out.
struct GameTableView: View {
    @EnvironmentObject var game: GameState
    let table: ArcadeTable
    @ViewState private var selected: Int?
    @ViewState private var promotion: ArcadeMove?
    @ViewState private var nimTake = 1

    private var seatView: ArcadeSeatView? { game.arcadeViews[table.id] }

    var body: some View {
        VStack(spacing: 8) {
            header
            if let v = seatView {
                ZStack {
                    board(v)
                    if promotion != nil { promotionPicker }
                }
                .onChange(of: v.state) { promotion = nil }      // the question was about a position that's gone
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 12)
                if !v.state.note.isEmpty { Text(v.state.note).font(.callout.bold()) }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            footer
        }
        .padding(.vertical, 10)
    }

    private var header: some View {
        HStack(spacing: 14) {
            Text("\(table.kind.emoji) \(table.kind.label)").font(.title3.bold())
            Spacer()
            seatLabel(0)
            Text("vs").foregroundStyle(.white.opacity(0.6))
            seatLabel(1)
        }
        .padding(.horizontal, 14)
    }

    private func seatLabel(_ i: Int) -> some View {
        let name = table.names[i].isEmpty ? "waiting…" : table.names[i]
        let turn = (seatView?.state.result ?? -1) == -1 && seatView?.state.turn == i && !table.open
        return HStack(spacing: 5) {
            Circle().fill(ArcadeBoards.seatColor(table.kind, i)).frame(width: 12, height: 12).overlay(Circle().stroke(.white.opacity(0.5)))
            Text(name).fontWeight(turn ? .bold : .regular).lineLimit(1)
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Capsule().fill(turn ? Color.accentColor.opacity(0.65) : .clear))
    }

    private var footer: some View {
        let mine = table.seats.firstIndex(of: game.myID)
        let result = seatView?.state.result ?? -1
        return HStack {
            if result != -1 {
                Text(resultText(result, mine)).font(.headline)
            } else if table.open {
                Text("Waiting for someone to sit down. Anyone with a computer can join.").font(.caption)
            } else if mine == nil {
                Text("You're watching.").font(.caption)
            } else if seatView?.state.turn == mine {
                Text("Your move.").font(.callout.bold())
            } else {
                Text("Their move…").font(.callout)
            }
            Spacer()
            if table.kind == .go, result == -1, isMyTurn { Button("Pass") { play(ArcadeMove(a: 81)) } }
            if table.kind == .nim, result == -1, isMyTurn {
                Stepper("Take \(nimTake)", value: $nimTake, in: 1...7).fixedSize()
            }
            if result == -1, mine != nil, !table.open { Button("Resign") { game.client?.send(.arcadeResign(table.id)) } }
            if result != -1, mine != nil, !table.open || table.seats.contains(kArcadeCPU) {
                Button(table.rematch.contains(game.myID) ? "Waiting for them…" : "Rematch") { game.client?.send(.arcadeRematch(table.id)) }
                    .disabled(table.rematch.contains(game.myID))
            }
            Button(mine == nil ? "Stop watching" : "Leave table") {
                game.client?.send(.arcadeLeave(table.id))
                game.openTable = nil
            }
        }
        .padding(.horizontal, 14)
    }

    private func resultText(_ r: Int, _ mine: Int?) -> String {
        if r == 2 { return "It's a draw." }
        if let mine { return r == mine ? "🎉 You win!" : "You lost. Rematch?" }
        return "\(table.names[r].isEmpty ? "Someone" : table.names[r]) wins."
    }

    private var isMyTurn: Bool {
        guard let v = seatView, v.seat >= 0, v.state.result == -1, !table.open else { return false }
        return v.state.turn == v.seat
    }

    private func play(_ m: ArcadeMove) {
        game.client?.send(.arcadeMove(table.id, m))
        selected = nil
    }

    // MARK: Boards

    private func board(_ v: ArcadeSeatView) -> some View {
        GeometryReader { geo in
            let layout = ArcadeBoards.layout(table.kind, in: geo.size)
            Canvas { ctx, _ in
                ArcadeBoards.draw(v, selected: selected, flip: v.seat == 1, layout: layout, ctx: ctx)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onEnded { e in
                tapped(ArcadeBoards.hit(table.kind, at: e.location, layout: layout, flip: v.seat == 1), v)
            })
        }
    }

    private func tapped(_ cell: Int?, _ v: ArcadeSeatView) {
        guard let cell, isMyTurn else { return }
        switch ArcadeBoards.tap(v.state, cell: cell, selected: selected, nimTake: nimTake) {
        case .play(let m): play(m)
        case .promote(let m): promotion = m
        case .select(let s): selected = s
        }
    }

    private var promotionPicker: some View {
        VStack(spacing: 8) {
            Text("Promote to").font(.headline)
            HStack {
                ForEach([(5, "♛"), (4, "♜"), (3, "♝"), (2, "♞")], id: \.0) { (t, g) in
                    Button { if var m = promotion { m.c = t; promotion = nil; play(m) } } label: { Text(g).font(.system(size: 34)) }
                }
            }
            Button("Cancel") { promotion = nil; selected = nil }.keyboardShortcut(.cancelAction)
        }
        .padding(16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }
}

/// Draws every board, and works out which cell a click landed on.
enum ArcadeBoards {
    enum Tap: Equatable {
        case play(ArcadeMove)
        case promote(ArcadeMove)   // several moves share this square pair: ask which
        case select(Int?)
    }

    /// What a click on `cell` means right now. Kept out of the view so the test can play with it.
    static func tap(_ st: ArcadeState, cell: Int, selected: Int?, nimTake: Int) -> Tap {
        let moves = ArcadeRules.legalMoves(st)
        func direct(_ i: Int) -> Tap {
            if let m = moves.first(where: { $0.a == i }) { return .play(m) }
            return .select(nil)
        }
        switch st.kind {
        case .chess, .checkers:
            if let s = selected {
                let options = moves.filter { $0.a == s && $0.b == cell }
                if let first = options.first { return options.count > 1 ? .promote(first) : .play(first) }
            }
            return .select(moves.contains { $0.a == cell } ? cell : nil)
        case .morris:
            // Placing and removing take one click, moving takes two (from, to).
            if st.aux[2] == 1 || st.aux[st.turn] < 9 { return direct(cell) }
            if let s = selected, let m = moves.first(where: { $0.a == s && $0.b == cell }) { return .play(m) }
            return .select(moves.contains { $0.a == cell } ? cell : nil)
        case .nim:
            if let m = moves.first(where: { $0.a == cell && $0.b == nimTake }) { return .play(m) }
            if let m = moves.last(where: { $0.a == cell }) { return .play(m) }   // asked for too many: takes what's there
            return .select(nil)
        case .connectFour:
            return direct(cell % 7)
        case .battleship:
            return direct(cell - (1 - st.turn) * 100)
        default:
            return direct(cell)
        }
    }

    struct Layout {
        var origin: CGPoint
        var cell: CGFloat
        var size: CGSize
    }

    static func seatColor(_ k: ArcadeKind, _ seat: Int) -> Color {
        switch k {
        case .chess, .reversi, .morris: return seat == 0 ? Color(white: 0.95) : Color(white: 0.12)
        case .hex, .gomoku, .go: return seat == 0 ? Color(white: 0.12) : Color(white: 0.95)
        case .checkers: return seat == 0 ? Color(red: 0.85, green: 0.2, blue: 0.2) : Color(white: 0.12)
        case .connectFour: return seat == 0 ? .red : .yellow
        default: return seat == 0 ? Color(red: 0.3, green: 0.65, blue: 1) : Color(red: 1, green: 0.5, blue: 0.3)
        }
    }

    /// Grid dimensions, in cells.
    private static func grid(_ k: ArcadeKind) -> (Int, Int) {
        switch k {
        case .battleship: return (21, 10)
        case .mancala: return (8, 2)
        case .morris: return (7, 7)
        case .dotsAndBoxes: return (5, 5)
        case .memory: return (6, 6)
        case .nim: return (8, 4)
        case .hex: return (17, 11)
        default: return (k.shape.w, k.shape.h)
        }
    }

    static func layout(_ k: ArcadeKind, in s: CGSize) -> Layout {
        let (w, h) = grid(k)
        let cell = min(s.width / CGFloat(w), s.height / CGFloat(h))
        let size = CGSize(width: cell * CGFloat(w), height: cell * CGFloat(h))
        return Layout(origin: CGPoint(x: (s.width - size.width) / 2, y: (s.height - size.height) / 2), cell: cell, size: size)
    }

    private static func hexCenter(_ i: Int, _ l: Layout) -> CGPoint {
        let r = i / 11, c = i % 11
        return CGPoint(x: l.origin.x + (CGFloat(c) + CGFloat(r) * 0.5 + 0.5) * l.cell, y: l.origin.y + (CGFloat(r) + 0.5) * l.cell)
    }

    static func hit(_ k: ArcadeKind, at p: CGPoint, layout l: Layout, flip: Bool) -> Int? {
        let x = (p.x - l.origin.x) / l.cell, y = (p.y - l.origin.y) / l.cell
        guard x >= 0, y >= 0, x < CGFloat(grid(k).0), y < CGFloat(grid(k).1) else { return nil }
        let cx = Int(x), cy = Int(y)
        switch k {
        case .chess, .checkers, .reversi:
            let rank = flip ? cy : 7 - cy, file = flip ? 7 - cx : cx
            return rank * 8 + file
        case .connectFour: return cx
        case .ticTacToe: return cy * 3 + cx
        case .memory: return cy * 6 + cx
        case .gomoku: return cy * 15 + cx
        case .go: return cy * 9 + cx
        case .hex:
            return (0..<121).min { a, b in dist(hexCenter(a, l), p) < dist(hexCenter(b, l), p) }.flatMap { dist(hexCenter($0, l), p) < l.cell * 0.65 ? $0 : nil }
        case .morris:
            return (0..<24).min { a, b in
                dist(morrisPoint(a, l), p) < dist(morrisPoint(b, l), p)
            }.flatMap { dist(morrisPoint($0, l), p) < l.cell * 0.55 ? $0 : nil }
        case .dotsAndBoxes:
            // Closest edge midpoint.
            return (0..<60).min { a, b in dist(edgeMid(a, l), p) < dist(edgeMid(b, l), p) }
        case .battleship:
            // Enemy waters on the right; left is your own fleet.
            guard cx >= 11 else { return nil }
            let target = (flip ? 0 : 100) + cy * 10 + (cx - 11)
            return target
        case .mancala:
            // Pits run counterclockwise, flipped so yours are always at the bottom.
            guard cx >= 1, cx <= 6 else { return nil }
            let mineBottom = cy == 1
            let col = cx - 1
            if flip { return mineBottom ? 7 + col : 5 - col }
            return mineBottom ? col : 12 - col
        case .nim: return cy
        }
    }

    private static func dist(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

    private static func morrisPoint(_ i: Int, _ l: Layout) -> CGPoint {
        let (c, r) = ArcadeRules.morrisLayout[i]
        return CGPoint(x: l.origin.x + (CGFloat(c) + 0.5) * l.cell, y: l.origin.y + (CGFloat(r) + 0.5) * l.cell)
    }

    private static func dot(_ r: Int, _ c: Int, _ l: Layout) -> CGPoint {
        let u = (l.size.width - l.cell * 0.5) / 5
        return CGPoint(x: l.origin.x + l.cell * 0.25 + CGFloat(c) * u, y: l.origin.y + l.cell * 0.25 + CGFloat(r) * u)
    }

    private static func edgeMid(_ e: Int, _ l: Layout) -> CGPoint {
        if e < 30 {
            let a = dot(e / 5, e % 5, l), b = dot(e / 5, e % 5 + 1, l)
            return CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
        }
        let i = e - 30
        let a = dot(i / 6, i % 6, l), b = dot(i / 6 + 1, i % 6, l)
        return CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
    }

    private static let chessGlyphs = ["", "♟", "♞", "♝", "♜", "♛", "♚"]
    private static let highlight = Color.yellow.opacity(0.4)

    static func draw(_ v: ArcadeSeatView, selected: Int?, flip: Bool, layout l: Layout, ctx: GraphicsContext) {
        let st = v.state
        let c = l.cell
        func rect(_ x: Int, _ y: Int, _ w: Int = 1, _ h: Int = 1) -> CGRect {
            CGRect(x: l.origin.x + CGFloat(x) * c, y: l.origin.y + CGFloat(y) * c, width: CGFloat(w) * c, height: CGFloat(h) * c)
        }
        func disc(_ x: Int, _ y: Int, _ color: Color, scale: CGFloat = 0.8) {
            let r = rect(x, y).insetBy(dx: c * (1 - scale) / 2, dy: c * (1 - scale) / 2)
            ctx.fill(Path(ellipseIn: r), with: .color(color))
            ctx.stroke(Path(ellipseIn: r), with: .color(.black.opacity(0.35)), lineWidth: 1)
        }
        func text(_ s: String, _ r: CGRect, size: CGFloat, color: Color = .white) {
            ctx.draw(Text(s).font(.system(size: size, weight: .bold)).foregroundColor(color), at: CGPoint(x: r.midX, y: r.midY))
        }
        func sq(_ i: Int) -> (Int, Int) {
            let rank = i / 8, file = i % 8
            return flip ? (7 - file, rank) : (file, 7 - rank)
        }
        let legal = selected.map { s in ArcadeRules.legalMoves(st).filter { $0.a == s } } ?? []

        switch st.kind {
        case .chess, .checkers:
            for i in 0..<64 {
                let (x, y) = sq(i)
                let dark = (i / 8 + i % 8) % 2 == 0
                ctx.fill(Path(rect(x, y)), with: .color(st.kind == .chess ? (dark ? Color(red: 0.46, green: 0.59, blue: 0.34) : Color(red: 0.93, green: 0.93, blue: 0.82))
                                                                         : (dark ? Color(red: 0.93, green: 0.88, blue: 0.75) : Color(red: 0.35, green: 0.22, blue: 0.14))))
                if st.last.contains(i) { ctx.fill(Path(rect(x, y)), with: .color(highlight)) }
                if selected == i { ctx.fill(Path(rect(x, y)), with: .color(Color.blue.opacity(0.4))) }
            }
            for i in 0..<64 where st.cells[i] != 0 {
                let (x, y) = sq(i)
                let p = st.cells[i]
                if st.kind == .chess {
                    let white = p <= 6
                    let g = chessGlyphs[(p - 1) % 6 + 1]
                    let at = CGPoint(x: rect(x, y).midX, y: rect(x, y).midY)
                    // Solid glyphs, outlined so white shows on the pale squares.
                    if white {
                        for (dx, dy) in [(-1.2, 0.0), (1.2, 0.0), (0.0, -1.2), (0.0, 1.2)] as [(CGFloat, CGFloat)] {
                            ctx.draw(Text(g).font(.system(size: c * 0.78)).foregroundColor(.black), at: CGPoint(x: at.x + dx, y: at.y + dy))
                        }
                    }
                    ctx.draw(Text(g).font(.system(size: c * 0.78)).foregroundColor(white ? .white : .black), at: at)
                } else {
                    disc(x, y, p <= 2 ? Color(red: 0.85, green: 0.2, blue: 0.2) : Color(white: 0.12))
                    if p == 2 || p == 4 { text("♛", rect(x, y), size: c * 0.42, color: .yellow) }
                }
            }
            for m in legal {
                let (x, y) = sq(m.b)
                let r = rect(x, y).insetBy(dx: c * 0.36, dy: c * 0.36)
                ctx.fill(Path(ellipseIn: r), with: .color(.black.opacity(0.35)))
            }
        case .reversi:
            let hints = st.result == -1 && v.seat == st.turn ? Set(ArcadeRules.legalMoves(st).map(\.a)) : []
            for i in 0..<64 {
                let (x, y) = sq(i)
                ctx.fill(Path(rect(x, y).insetBy(dx: 0.5, dy: 0.5)), with: .color(Color(red: 0.1, green: 0.5, blue: 0.27)))
                if st.last.first == i { ctx.fill(Path(rect(x, y)), with: .color(highlight)) }
                if st.cells[i] != 0 { disc(x, y, st.cells[i] == 1 ? Color(white: 0.95) : Color(white: 0.12)) }
                else if hints.contains(i) { disc(x, y, .black.opacity(0.25), scale: 0.25) }
            }
        case .connectFour:
            ctx.fill(Path(rect(0, 0, 7, 6)), with: .color(Color(red: 0.12, green: 0.3, blue: 0.75)))
            for i in 0..<42 {
                let x = i % 7, y = 5 - i / 7
                disc(x, y, st.cells[i] == 0 ? Color(white: 0.1) : (st.cells[i] == 1 ? .red : .yellow))
                if st.last.contains(i) && st.result != -1 { ctx.stroke(Path(ellipseIn: rect(x, y).insetBy(dx: c * 0.1, dy: c * 0.1)), with: .color(.white), lineWidth: 3) }
            }
        case .ticTacToe:
            for i in 0..<9 {
                let x = i % 3, y = i / 3
                ctx.fill(Path(rect(x, y).insetBy(dx: 3, dy: 3)), with: .color(st.last.contains(i) ? Color.yellow.opacity(0.25) : Color.white.opacity(0.08)))
                if st.cells[i] != 0 { text(st.cells[i] == 1 ? "✕" : "◯", rect(x, y), size: c * 0.55, color: st.cells[i] == 1 ? Color(red: 0.4, green: 0.75, blue: 1) : Color(red: 1, green: 0.6, blue: 0.35)) }
            }
        case .gomoku, .go:
            let n = st.kind == .go ? 9 : 15
            ctx.fill(Path(rect(0, 0, n, n)), with: .color(Color(red: 0.84, green: 0.67, blue: 0.4)))
            var lines = Path()
            for i in 0..<n {
                let a = rect(i, 0), b = rect(0, i)
                lines.move(to: CGPoint(x: a.midX, y: rect(0, 0).midY)); lines.addLine(to: CGPoint(x: a.midX, y: rect(0, n - 1).midY))
                lines.move(to: CGPoint(x: rect(0, 0).midX, y: b.midY)); lines.addLine(to: CGPoint(x: rect(n - 1, 0).midX, y: b.midY))
            }
            ctx.stroke(lines, with: .color(.black.opacity(0.7)), lineWidth: 1)
            for i in st.cells.indices where st.cells[i] != 0 {
                disc(i % n, i / n, st.cells[i] == 1 ? Color(white: 0.1) : Color(white: 0.96), scale: 0.86)
                if st.last.contains(i) { disc(i % n, i / n, .red, scale: 0.22) }
            }
        case .hex:
            // Whose edges are whose: seat 0 joins top to bottom, seat 1 left to right.
            func edge(_ a: Int, _ b: Int, _ color: Color, _ off: CGVector) {
                var p = Path()
                p.move(to: CGPoint(x: hexCenter(a, l).x + off.dx, y: hexCenter(a, l).y + off.dy))
                p.addLine(to: CGPoint(x: hexCenter(b, l).x + off.dx, y: hexCenter(b, l).y + off.dy))
                ctx.stroke(p, with: .color(color), style: StrokeStyle(lineWidth: c * 0.2, lineCap: .round))
            }
            edge(0, 10, Color(white: 0.05), CGVector(dx: 0, dy: -c * 0.46))
            edge(110, 120, Color(white: 0.05), CGVector(dx: 0, dy: c * 0.46))
            edge(0, 110, Color(white: 0.97), CGVector(dx: -c * 0.46, dy: 0))
            edge(10, 120, Color(white: 0.97), CGVector(dx: c * 0.46, dy: 0))
            let r = c * 0.56
            for i in 0..<121 {
                let p = hexCenter(i, l)
                var path = Path()
                for k in 0..<6 {
                    let a = CGFloat(k) * .pi / 3 + .pi / 6
                    let q = CGPoint(x: p.x + cos(a) * r, y: p.y + sin(a) * r * 0.97)
                    if k == 0 { path.move(to: q) } else { path.addLine(to: q) }
                }
                path.closeSubpath()
                let v = st.cells[i]
                ctx.fill(path, with: .color(v == 0 ? Color(red: 0.7, green: 0.55, blue: 0.35) : v == 1 ? Color(white: 0.1) : Color(white: 0.96)))
                ctx.stroke(path, with: .color(st.last.contains(i) ? .red : .black.opacity(0.5)), lineWidth: st.last.contains(i) ? 2 : 0.7)
            }
        case .dotsAndBoxes:
            for r in 0..<5 {
                for co in 0..<5 where st.aux[r * 5 + co] != 0 {
                    let a = dot(r, co, l), b = dot(r + 1, co + 1, l)
                    ctx.fill(Path(CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)), with: .color(seatColor(.dotsAndBoxes, st.aux[r * 5 + co] - 1).opacity(0.55)))
                }
            }
            for e in 0..<60 {
                let a: CGPoint, b: CGPoint
                if e < 30 { a = dot(e / 5, e % 5, l); b = dot(e / 5, e % 5 + 1, l) }
                else { let i = e - 30; a = dot(i / 6, i % 6, l); b = dot(i / 6 + 1, i % 6, l) }
                var p = Path(); p.move(to: a); p.addLine(to: b)
                let val = st.cells[e]
                ctx.stroke(p, with: .color(val == 0 ? .white.opacity(0.1) : seatColor(.dotsAndBoxes, val - 1)), lineWidth: val == 0 ? 2 : 6)
            }
            for r in 0...5 { for co in 0...5 {
                let p = dot(r, co, l)
                ctx.fill(Path(ellipseIn: CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10)), with: .color(.white))
            } }
        case .battleship:
            // Left: your fleet (what they've shot at). Right: what you know of theirs.
            let me = max(v.seat, 0)
            for (off, board) in [(0, me), (11, 1 - me)] {
                for i in 0..<100 {
                    let idx = board * 100 + i
                    let x = off + i % 10, y = i / 10
                    let cell = st.cells[idx]
                    let water = Color(red: 0.12, green: 0.32, blue: 0.55)
                    let isShip = (cell == 1) || (cell == 3 && st.aux[idx] != 0)
                    ctx.fill(Path(rect(x, y).insetBy(dx: 0.5, dy: 0.5)), with: .color(isShip ? Color(white: 0.55) : water))
                    if cell == 2 { disc(x, y, .white.opacity(0.75), scale: 0.3) }
                    if cell == 3 { disc(x, y, .red, scale: 0.55) }
                    if st.last.contains(idx) { ctx.stroke(Path(rect(x, y)), with: .color(.yellow), lineWidth: 2) }
                }
            }
        case .mancala:
            let myBottomStart = flip ? 7 : 0, topStart = flip ? 5 : 12
            let myStore = flip ? 13 : 6, theirStore = flip ? 6 : 13
            ctx.fill(Path(roundedRect: rect(0, 0, 8, 2), cornerRadius: c * 0.3), with: .color(Color(red: 0.4, green: 0.24, blue: 0.13)))
            func well(_ r: CGRect, _ n: Int, _ hot: Bool) {
                ctx.fill(Path(roundedRect: r.insetBy(dx: c * 0.08, dy: c * 0.08), cornerRadius: c * 0.3), with: .color(Color(red: 0.2, green: 0.11, blue: 0.06)))
                if hot { ctx.stroke(Path(roundedRect: r.insetBy(dx: c * 0.08, dy: c * 0.08), cornerRadius: c * 0.3), with: .color(.yellow), lineWidth: 2) }
                text("\(n)", r, size: c * 0.32)
            }
            well(rect(0, 0, 1, 2), st.cells[theirStore], st.last.contains(theirStore))
            well(rect(7, 0, 1, 2), st.cells[myStore], st.last.contains(myStore))
            for col in 0..<6 {
                let bottom = myBottomStart + col, top = topStart - col
                well(rect(1 + col, 1), st.cells[bottom], st.last.contains(bottom))
                well(rect(1 + col, 0), st.cells[top], st.last.contains(top))
            }
        case .morris:
            var lines = Path()
            for (a, nbrs) in ArcadeRules.morrisAdjacent.enumerated() {
                for b in nbrs where b > a { lines.move(to: morrisPoint(a, l)); lines.addLine(to: morrisPoint(b, l)) }
            }
            ctx.stroke(lines, with: .color(.white.opacity(0.75)), lineWidth: 3)
            for i in 0..<24 {
                let p = morrisPoint(i, l)
                let val = st.cells[i]
                let rad = val == 0 ? c * 0.09 : c * 0.32
                let box = CGRect(x: p.x - rad, y: p.y - rad, width: rad * 2, height: rad * 2)
                ctx.fill(Path(ellipseIn: box), with: .color(val == 0 ? .white : (val == 1 ? Color(white: 0.95) : Color(white: 0.1))))
                ctx.stroke(Path(ellipseIn: box), with: .color(selected == i ? .blue : (st.last.contains(i) ? .yellow : .black.opacity(0.5))), lineWidth: val == 0 ? 0 : 2)
            }
        case .memory:
            let glyphs = ["🍕", "🐈", "🦆", "🎱", "🚀", "🌵", "🍩", "🎈", "🐙", "🧀", "🎸", "🌈", "👾", "🦖", "🍄", "🧩", "⚡️", "🪐"]
            for i in 0..<36 {
                let x = i % 6, y = i / 6
                let up = st.aux[i] != 0
                let bg: Color = st.aux[i] == 2 ? seatColor(.memory, 0).opacity(0.55) : st.aux[i] == 3 ? seatColor(.memory, 1).opacity(0.55) : up ? Color.white.opacity(0.9) : Color(red: 0.3, green: 0.3, blue: 0.5)
                ctx.fill(Path(roundedRect: rect(x, y).insetBy(dx: 4, dy: 4), cornerRadius: 8), with: .color(bg))
                if up, st.cells[i] > 0 { text(glyphs[(st.cells[i] - 1) % glyphs.count], rect(x, y), size: c * 0.5) }
            }
        case .nim:
            for row in 0..<4 {
                text("\(st.cells[row])", rect(0, row), size: c * 0.35)
                for k in 0..<min(st.cells[row], 7) { disc(1 + k, row, Color(red: 0.95, green: 0.78, blue: 0.25), scale: 0.62) }
            }
        }
    }
}

/// Shown anywhere in the house when someone asks you to play.
struct ArcadeInviteBanner: View {
    @EnvironmentObject var game: GameState
    let invite: ArcadeInvite

    var body: some View {
        HStack(spacing: 10) {
            Text(invite.kind.emoji).font(.title2)
            Text("\(invite.fromName) wants to play \(invite.kind.label)").font(.callout.bold())
            Button("Play") { game.acceptInvite() }
            Button { game.pendingInvite = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }
}
