import Foundation

/// The games on the in-game computers. Every game is two seats, turn by turn, and keeps its
/// whole state in the same small struct of integers, so one host, one wire format and one
/// fuzz test cover them all.
enum ArcadeKind: String, Codable, CaseIterable, Identifiable {
    case chess, checkers, reversi, connectFour, ticTacToe, gomoku, dotsAndBoxes, battleship, mancala, morris, memory, go, hex, nim

    var id: String { rawValue }

    var label: String {
        switch self {
        case .chess: return "Chess"
        case .checkers: return "Checkers"
        case .reversi: return "Reversi"
        case .connectFour: return "Connect Four"
        case .ticTacToe: return "Tic-Tac-Toe"
        case .gomoku: return "Gomoku"
        case .dotsAndBoxes: return "Dots & Boxes"
        case .battleship: return "Battleship"
        case .mancala: return "Mancala"
        case .morris: return "Nine Men's Morris"
        case .memory: return "Memory Match"
        case .go: return "Go 9×9"
        case .hex: return "Hex"
        case .nim: return "Nim"
        }
    }

    var emoji: String {
        switch self {
        case .chess: return "♞"
        case .checkers: return "⛀"
        case .reversi: return "◐"
        case .connectFour: return "🔴"
        case .ticTacToe: return "⨯"
        case .gomoku: return "⚫️"
        case .dotsAndBoxes: return "⣿"
        case .battleship: return "🚢"
        case .mancala: return "🫘"
        case .morris: return "⧈"
        case .memory: return "🃏"
        case .go: return "⚪️"
        case .hex: return "⬡"
        case .nim: return "🪙"
        }
    }

    var blurb: String {
        switch self {
        case .chess: return "The classic. Castling, en passant, promotion."
        case .checkers: return "Jumps are forced. Reach the far side to crown a king."
        case .reversi: return "Outflank discs to flip them. Most discs wins."
        case .connectFour: return "Four in a row, gravity included."
        case .ticTacToe: return "You know this one."
        case .gomoku: return "Five in a row on a big board."
        case .dotsAndBoxes: return "Finish a box to go again."
        case .battleship: return "Fleets placed for you. Find theirs first."
        case .mancala: return "Sow your stones. Land in your store to go again."
        case .morris: return "Make mills, remove their pieces. Down to two loses."
        case .memory: return "Flip pairs. A match goes again."
        case .go: return "Surround territory. Komi 6.5."
        case .hex: return "Black joins top to bottom, white left to right. Never a draw."
        case .nim: return "Take from one pile. Whoever takes the last coin wins."
        }
    }

    /// Board size, cell count and extra-state count. Anything else from the network is refused.
    var shape: (w: Int, h: Int, cells: Int, aux: Int) {
        switch self {
        case .chess: return (8, 8, 64, 3)
        case .checkers: return (8, 8, 64, 2)
        case .reversi: return (8, 8, 64, 0)
        case .connectFour: return (7, 6, 42, 0)
        case .ticTacToe: return (3, 3, 9, 0)
        case .gomoku: return (15, 15, 225, 0)
        case .dotsAndBoxes: return (5, 5, 60, 25)
        case .battleship: return (10, 10, 200, 200)
        case .mancala: return (14, 1, 14, 0)
        case .morris: return (24, 1, 24, 3)
        case .memory: return (6, 6, 36, 38)
        case .go: return (9, 9, 81, 4)
        case .hex: return (11, 11, 121, 0)
        case .nim: return (4, 1, 4, 0)
        }
    }
}

struct ArcadeMove: Codable, Hashable {
    var a: Int
    var b: Int = -1
    var c: Int = -1
}

struct ArcadeState: Codable, Equatable {
    var kind: ArcadeKind
    var cells: [Int]
    var aux: [Int]
    var turn = 0            // 0 or 1
    var result = -1         // -1 still playing, 0/1 that seat won, 2 draw
    var last: [Int] = []    // cells to highlight
    var moves = 0
    var note = ""

    /// Refuses anything the rules below couldn't safely run on.
    func sanitized() -> ArcadeState? {
        let sh = kind.shape
        guard cells.count == sh.cells, aux.count == sh.aux, last.count <= 16, moves >= 0, moves < 1_000_000 else { return nil }
        var s = self
        s.turn = turn == 1 ? 1 : 0
        s.result = (-1...2).contains(result) ? result : -1
        s.cells = cells.map { min(max($0, 0), 4096) }     // (only aux uses -1)
        s.aux = aux.map { min(max($0, -1), 4096) }
        s.note = note.limited(120)
        return s
    }
}

enum ArcadeRules {
    // MARK: Start

    static func new(_ k: ArcadeKind, seed: UInt64 = UInt64.random(in: 1...UInt64.max)) -> ArcadeState {
        let sh = k.shape
        var s = ArcadeState(kind: k, cells: [Int](repeating: 0, count: sh.cells), aux: [Int](repeating: 0, count: sh.aux))
        var rng = SplitMix64(seed: seed)
        switch k {
        case .chess:
            let back = [4, 2, 3, 5, 6, 3, 2, 4]
            for f in 0..<8 {
                s.cells[f] = back[f]
                s.cells[8 + f] = 1
                s.cells[48 + f] = 7
                s.cells[56 + f] = back[f] + 6
            }
            s.aux = [15, -1, 0]
        case .checkers:
            for r in 0..<8 {
                for c in 0..<8 where (r + c) % 2 == 1 {
                    if r < 3 { s.cells[r * 8 + c] = 1 } else if r > 4 { s.cells[r * 8 + c] = 3 }
                }
            }
            s.aux = [-1, 0]
        case .reversi:
            s.cells[27] = 2; s.cells[36] = 2; s.cells[28] = 1; s.cells[35] = 1
        case .battleship:
            for seat in 0..<2 {
                for (sid, len) in [5, 4, 3, 3, 2].enumerated() {
                    placing: while true {
                        let horiz = Bool.random(using: &rng)
                        let r = Int.random(in: 0..<(horiz ? 10 : 11 - len), using: &rng)
                        let c = Int.random(in: 0..<(horiz ? 11 - len : 10), using: &rng)
                        let idx = (0..<len).map { seat * 100 + (horiz ? r * 10 + c + $0 : (r + $0) * 10 + c) }
                        if idx.contains(where: { s.cells[$0] != 0 }) { continue placing }
                        for i in idx { s.cells[i] = 1; s.aux[i] = sid + 1 }
                        break
                    }
                }
            }
        case .mancala:
            for i in 0..<14 where i != 6 && i != 13 { s.cells[i] = 4 }
        case .memory:
            var deck: [Int] = []
            for v in 1...18 { deck += [v, v] }
            s.cells = deck.shuffled(using: &rng)
            s.aux[36] = -1; s.aux[37] = -1
        case .go:
            s.aux = [-1, 0, 0, 0]
        case .nim:
            s.cells = [1, 3, 5, 7]
        default:
            break
        }
        return s
    }

    // MARK: Hidden information

    /// What one seat may see (-1: a spectator). Finished games show everything.
    static func view(_ s: ArcadeState, seat: Int) -> ArcadeState {
        guard s.result == -1 else { return s }
        var v = s
        switch s.kind {
        case .battleship:
            for i in 0..<200 {
                let owner = i / 100
                if owner == seat { continue }
                let sunk = s.aux[i] != 0 && !hasAfloat(s, board: owner, ship: s.aux[i])
                if s.cells[i] == 1 { v.cells[i] = 0 }
                if !sunk { v.aux[i] = 0 }
            }
        case .memory:
            for i in 0..<36 where s.aux[i] == 0 { v.cells[i] = 0 }
        default:
            break
        }
        return v
    }

    private static func hasAfloat(_ s: ArcadeState, board: Int, ship: Int) -> Bool {
        (board * 100..<board * 100 + 100).contains { s.aux[$0] == ship && s.cells[$0] == 1 }
    }

    // MARK: Moves

    static func legalMoves(_ s: ArcadeState) -> [ArcadeMove] {
        guard s.result == -1 else { return [] }
        switch s.kind {
        case .chess: return chessMoves(s)
        case .checkers: return checkersMoves(s)
        case .reversi: return (0..<64).filter { !reversiFlips(s.cells, $0, s.turn).isEmpty }.map { ArcadeMove(a: $0) }
        case .connectFour: return (0..<7).filter { s.cells[35 + $0] == 0 }.map { ArcadeMove(a: $0) }
        case .ticTacToe, .gomoku, .hex: return s.cells.indices.filter { s.cells[$0] == 0 }.map { ArcadeMove(a: $0) }
        case .dotsAndBoxes: return (0..<60).filter { s.cells[$0] == 0 }.map { ArcadeMove(a: $0) }
        case .battleship:
            let off = (1 - s.turn) * 100
            return (0..<100).filter { s.cells[off + $0] == 0 || s.cells[off + $0] == 1 }.map { ArcadeMove(a: $0) }
        case .mancala:
            let off = s.turn * 7
            return (0..<6).filter { s.cells[off + $0] > 0 }.map { ArcadeMove(a: off + $0) }
        case .morris: return morrisMoves(s)
        case .memory:
            return (0..<36).filter { i in
                s.aux[i] == 0 || (s.aux[36] >= 0 && s.aux[37] >= 0 && (i == s.aux[36] || i == s.aux[37]))
            }.map { ArcadeMove(a: $0) }
        case .go: return goMoves(s)
        case .nim:
            var out: [ArcadeMove] = []
            for p in 0..<4 where s.cells[p] > 0 { for n in 1...min(s.cells[p], 64) { out.append(ArcadeMove(a: p, b: n)) } }
            return out
        }
    }

    /// Plays a move. The caller has checked it's in `legalMoves`.
    static func apply(_ s: inout ArcadeState, _ m: ArcadeMove) {
        s.moves += 1
        s.note = ""
        switch s.kind {
        case .chess:
            chessApply(&s, m)
            let moves = chessMoves(s)
            if moves.isEmpty {
                if chessInCheck(s.cells, s.turn) {
                    s.result = 1 - s.turn
                    s.note = "Checkmate!"
                } else {
                    s.result = 2
                    s.note = "Stalemate."
                }
            } else if s.aux[2] >= 100 {
                s.result = 2
                s.note = "Draw by the 50-move rule."
            } else if chessBareKings(s.cells) {
                s.result = 2
                s.note = "Draw: not enough pieces left to mate."
            } else if chessInCheck(s.cells, s.turn) {
                s.note = "Check!"
            }
        case .checkers: checkersApply(&s, m)
        case .reversi:
            let flips = reversiFlips(s.cells, m.a, s.turn)
            s.cells[m.a] = s.turn + 1
            for f in flips { s.cells[f] = s.turn + 1 }
            s.last = [m.a] + Array(flips.prefix(15))
            let other = 1 - s.turn
            func canMove(_ seat: Int) -> Bool { (0..<64).contains { !reversiFlips(s.cells, $0, seat).isEmpty } }
            if canMove(other) {
                s.turn = other
            } else if !canMove(s.turn) {
                let a = s.cells.filter { $0 == 1 }.count, b = s.cells.filter { $0 == 2 }.count
                s.result = a == b ? 2 : a > b ? 0 : 1
                s.note = "\(a) to \(b)."
            } else {
                s.note = "No move for the other side, so you go again."
            }
        case .connectFour:
            let r = (0..<6).first { s.cells[$0 * 7 + m.a] == 0 } ?? 0
            let i = r * 7 + m.a
            s.cells[i] = s.turn + 1
            s.last = [i]
            finishRow(&s, w: 7, h: 6, at: i, need: 4)
        case .ticTacToe:
            s.cells[m.a] = s.turn + 1
            s.last = [m.a]
            finishRow(&s, w: 3, h: 3, at: m.a, need: 3)
        case .gomoku:
            s.cells[m.a] = s.turn + 1
            s.last = [m.a]
            finishRow(&s, w: 15, h: 15, at: m.a, need: 5)
        case .dotsAndBoxes: dotsApply(&s, m)
        case .battleship: battleshipApply(&s, m)
        case .mancala: mancalaApply(&s, m)
        case .morris: morrisApply(&s, m)
        case .memory: memoryApply(&s, m)
        case .go: goApply(&s, m)
        case .hex:
            s.cells[m.a] = s.turn + 1
            s.last = [m.a]
            if hexConnected(s.cells, s.turn) { s.result = s.turn } else { s.turn = 1 - s.turn }
        case .nim:
            s.cells[m.a] -= m.b
            s.last = [m.a]
            if s.cells.allSatisfy({ $0 == 0 }) { s.result = s.turn; s.note = "Took the last coin!" } else { s.turn = 1 - s.turn }
        }
    }

    private static func finishRow(_ s: inout ArcadeState, w: Int, h: Int, at i: Int, need: Int) {
        let me = s.cells[i]
        let r0 = i / w, c0 = i % w
        for (dr, dc) in [(0, 1), (1, 0), (1, 1), (1, -1)] {
            var line = [i]
            for sign in [1, -1] {
                var r = r0 + dr * sign, c = c0 + dc * sign
                while r >= 0, r < h, c >= 0, c < w, s.cells[r * w + c] == me {
                    line.append(r * w + c)
                    r += dr * sign
                    c += dc * sign
                }
            }
            if line.count >= need {
                s.result = s.turn
                s.last = Array(line.prefix(16))
                return
            }
        }
        if !s.cells.contains(0) { s.result = 2; s.note = "A draw." } else { s.turn = 1 - s.turn }
    }

    // MARK: Chess (cells: 0 empty, 1-6 white P N B R Q K, 7-12 black; aux: castling bits, ep square, halfmove clock)

    private static func chessSide(_ p: Int) -> Int { p == 0 ? -1 : (p <= 6 ? 0 : 1) }
    private static func chessType(_ p: Int) -> Int { p == 0 ? 0 : (p - 1) % 6 + 1 }
    private static let knightSteps = [(1, 2), (2, 1), (2, -1), (1, -2), (-1, -2), (-2, -1), (-2, 1), (-1, 2)]
    private static let kingSteps = [(1, 0), (1, 1), (0, 1), (-1, 1), (-1, 0), (-1, -1), (0, -1), (1, -1)]

    static func chessAttacked(_ c: [Int], _ sq: Int, by side: Int) -> Bool {
        let r = sq / 8, f = sq % 8
        func at(_ r: Int, _ f: Int) -> Int? { (r >= 0 && r < 8 && f >= 0 && f < 8) ? c[r * 8 + f] : nil }
        func piece(_ t: Int) -> Int { side == 0 ? t : t + 6 }
        let pr = side == 0 ? r - 1 : r + 1
        if at(pr, f - 1) == piece(1) || at(pr, f + 1) == piece(1) { return true }
        for (dr, df) in knightSteps where at(r + dr, f + df) == piece(2) { return true }
        for (dr, df) in kingSteps where at(r + dr, f + df) == piece(6) { return true }
        for (i, (dr, df)) in kingSteps.enumerated() {
            let slider = i % 2 == 0 ? 4 : 3   // straight: rook, diagonal: bishop
            var rr = r + dr, ff = f + df
            while let p = at(rr, ff) {
                if p != 0 {
                    if p == piece(slider) || p == piece(5) { return true }
                    break
                }
                rr += dr; ff += df
            }
        }
        return false
    }

    static func chessInCheck(_ c: [Int], _ side: Int) -> Bool {
        let king = side == 0 ? 6 : 12
        guard let sq = c.firstIndex(of: king) else { return false }
        return chessAttacked(c, sq, by: 1 - side)
    }

    private static func chessBareKings(_ c: [Int]) -> Bool {
        let rest = c.filter { $0 != 0 && chessType($0) != 6 }
        return rest.isEmpty || (rest.count == 1 && (chessType(rest[0]) == 2 || chessType(rest[0]) == 3))
    }

    private static func chessPseudo(_ s: ArcadeState) -> [ArcadeMove] {
        let c = s.cells, side = s.turn
        var out: [ArcadeMove] = []
        out.reserveCapacity(48)
        for sq in 0..<64 {
            let p = c[sq]
            guard chessSide(p) == side else { continue }
            let r = sq / 8, f = sq % 8
            switch chessType(p) {
            case 1:
                let dir = side == 0 ? 1 : -1, start = side == 0 ? 1 : 6, promo = side == 0 ? 7 : 0
                func add(_ to: Int) {
                    if to / 8 == promo { for t in [5, 4, 3, 2] { out.append(ArcadeMove(a: sq, b: to, c: t)) } } else { out.append(ArcadeMove(a: sq, b: to)) }
                }
                let one = r + dir
                guard one >= 0, one < 8 else { continue }
                if c[one * 8 + f] == 0 {
                    add(one * 8 + f)
                    if r == start, c[(r + 2 * dir) * 8 + f] == 0 { out.append(ArcadeMove(a: sq, b: (r + 2 * dir) * 8 + f)) }
                }
                for df in [-1, 1] where f + df >= 0 && f + df < 8 {
                    let to = one * 8 + f + df
                    if chessSide(c[to]) == 1 - side || to == s.aux[1] { add(to) }
                }
            case 2, 6:
                for (dr, df) in chessType(p) == 2 ? knightSteps : kingSteps {
                    let rr = r + dr, ff = f + df
                    guard rr >= 0, rr < 8, ff >= 0, ff < 8 else { continue }
                    if chessSide(c[rr * 8 + ff]) != side { out.append(ArcadeMove(a: sq, b: rr * 8 + ff)) }
                }
                if chessType(p) == 6 {
                    let home = side == 0 ? 0 : 56
                    if sq == home + 4, !chessAttacked(c, sq, by: 1 - side) {
                        let kBit = side == 0 ? 1 : 4, qBit = side == 0 ? 2 : 8
                        if s.aux[0] & kBit != 0, c[home + 5] == 0, c[home + 6] == 0, chessType(c[home + 7]) == 4, !chessAttacked(c, home + 5, by: 1 - side) {
                            out.append(ArcadeMove(a: sq, b: home + 6))
                        }
                        if s.aux[0] & qBit != 0, c[home + 1] == 0, c[home + 2] == 0, c[home + 3] == 0, chessType(c[home]) == 4, !chessAttacked(c, home + 3, by: 1 - side) {
                            out.append(ArcadeMove(a: sq, b: home + 2))
                        }
                    }
                }
            default:
                let t = chessType(p)
                for (i, (dr, df)) in kingSteps.enumerated() {
                    if t == 3 && i % 2 == 0 { continue }
                    if t == 4 && i % 2 == 1 { continue }
                    var rr = r + dr, ff = f + df
                    while rr >= 0, rr < 8, ff >= 0, ff < 8 {
                        let q = c[rr * 8 + ff]
                        if q == 0 { out.append(ArcadeMove(a: sq, b: rr * 8 + ff)) } else {
                            if chessSide(q) != side { out.append(ArcadeMove(a: sq, b: rr * 8 + ff)) }
                            break
                        }
                        rr += dr; ff += df
                    }
                }
            }
        }
        return out
    }

    static func chessMoves(_ s: ArcadeState) -> [ArcadeMove] {
        chessPseudo(s).filter { m in
            var t = s
            chessApply(&t, m)
            return !chessInCheck(t.cells, s.turn)
        }
    }

    private static func chessApply(_ s: inout ArcadeState, _ m: ArcadeMove) {
        let p = s.cells[m.a], side = s.turn
        let t = chessType(p)
        let capture = s.cells[m.b] != 0
        var ep = -1
        s.cells[m.a] = 0
        var piece = p
        if t == 1 {
            if m.b == s.aux[1] {
                s.cells[side == 0 ? m.b - 8 : m.b + 8] = 0   // en passant
                s.aux[2] = -1
            }
            if abs(m.b - m.a) == 16 { ep = (m.a + m.b) / 2 }
            if m.c > 0 { piece = side == 0 ? m.c : m.c + 6 }
        }
        s.cells[m.b] = piece
        if t == 6 && abs(m.b - m.a) == 2 {
            let home = side == 0 ? 0 : 56
            if m.b == home + 6 { s.cells[home + 5] = s.cells[home + 7]; s.cells[home + 7] = 0 }
            else { s.cells[home + 3] = s.cells[home]; s.cells[home] = 0 }
        }
        var bits = s.aux[0]
        for sq in [m.a, m.b] {
            switch sq {
            case 0: bits &= ~2
            case 7: bits &= ~1
            case 4: bits &= ~3
            case 56: bits &= ~8
            case 63: bits &= ~4
            case 60: bits &= ~12
            default: break
            }
        }
        s.aux[0] = bits
        s.aux[1] = ep
        s.aux[2] = (t == 1 || capture) ? 0 : s.aux[2] + 1
        s.last = [m.a, m.b]
        s.turn = 1 - side
    }

    /// For tests: counts positions `depth` moves ahead.
    static func chessPerft(_ s: ArcadeState, _ depth: Int) -> Int {
        if depth == 0 { return 1 }
        var n = 0
        for m in chessMoves(s) {
            var t = s
            chessApply(&t, m)
            n += chessPerft(t, depth - 1)
        }
        return n
    }

    static func chessFromFEN(_ fen: String) -> ArcadeState {
        var s = new(.chess)
        let parts = fen.split(separator: " ").map(String.init)
        s.cells = [Int](repeating: 0, count: 64)
        let map: [Character: Int] = ["P": 1, "N": 2, "B": 3, "R": 4, "Q": 5, "K": 6, "p": 7, "n": 8, "b": 9, "r": 10, "q": 11, "k": 12]
        for (i, rank) in parts[0].split(separator: "/").enumerated() {
            var f = 0
            for ch in rank {
                if let n = ch.wholeNumberValue { f += n } else { s.cells[(7 - i) * 8 + f] = map[ch] ?? 0; f += 1 }
            }
        }
        s.turn = parts[1] == "w" ? 0 : 1
        var bits = 0
        for ch in parts[2] { bits |= ["K": 1, "Q": 2, "k": 4, "q": 8][ch] ?? 0 }
        s.aux = [bits, -1, 0]
        if parts.count > 3, parts[3] != "-", let u = parts[3].utf8.first, let v = parts[3].utf8.last {
            s.aux[1] = (Int(v) - 49) * 8 + Int(u) - 97
        }
        return s
    }

    // MARK: Checkers (1 man and 2 king of seat 0, moving up; 3 man and 4 king of seat 1; aux: piece mid-jump, plies without a capture)

    private static func checkersOwner(_ p: Int) -> Int { p == 1 || p == 2 ? 0 : p == 3 || p == 4 ? 1 : -1 }

    private static func checkersSteps(_ p: Int) -> [(Int, Int)] {
        switch p {
        case 1: return [(1, 1), (1, -1)]
        case 3: return [(-1, 1), (-1, -1)]
        default: return [(1, 1), (1, -1), (-1, 1), (-1, -1)]
        }
    }

    private static func checkersMoves(_ s: ArcadeState) -> [ArcadeMove] {
        var jumps: [ArcadeMove] = [], slides: [ArcadeMove] = []
        for i in 0..<64 where checkersOwner(s.cells[i]) == s.turn {
            if s.aux[0] >= 0 && s.aux[0] != i { continue }
            let r = i / 8, c = i % 8
            for (dr, dc) in checkersSteps(s.cells[i]) {
                let r1 = r + dr, c1 = c + dc
                guard r1 >= 0, r1 < 8, c1 >= 0, c1 < 8 else { continue }
                let mid = s.cells[r1 * 8 + c1]
                if mid == 0 {
                    slides.append(ArcadeMove(a: i, b: r1 * 8 + c1))
                } else if checkersOwner(mid) == 1 - s.turn {
                    let r2 = r + dr * 2, c2 = c + dc * 2
                    if r2 >= 0, r2 < 8, c2 >= 0, c2 < 8, s.cells[r2 * 8 + c2] == 0 { jumps.append(ArcadeMove(a: i, b: r2 * 8 + c2)) }
                }
            }
        }
        return jumps.isEmpty ? (s.aux[0] >= 0 ? [] : slides) : jumps
    }

    private static func checkersApply(_ s: inout ArcadeState, _ m: ArcadeMove) {
        var piece = s.cells[m.a]
        s.cells[m.a] = 0
        let jump = abs(m.b / 8 - m.a / 8) == 2
        if jump { s.cells[(m.a + m.b) / 2] = 0; s.aux[1] = 0 } else { s.aux[1] += 1 }
        let crowned = (piece == 1 && m.b / 8 == 7) || (piece == 3 && m.b / 8 == 0)
        if crowned { piece += 1 }
        s.cells[m.b] = piece
        s.last = s.aux[0] == m.a ? s.last.suffix(14) + [m.b] : [m.a, m.b]
        s.aux[0] = -1
        if jump && !crowned {
            s.aux[0] = m.b
            if !checkersMoves(s).isEmpty { s.note = "Keep jumping!"; return }
            s.aux[0] = -1
        }
        s.turn = 1 - s.turn
        if checkersMoves(s).isEmpty {
            s.result = 1 - s.turn
        } else if s.aux[1] >= 80 {
            s.result = 2
            s.note = "Draw: 40 moves without a capture."
        }
    }

    // MARK: Reversi

    private static func reversiFlips(_ c: [Int], _ i: Int, _ seat: Int) -> [Int] {
        guard c[i] == 0 else { return [] }
        let me = seat + 1, them = 2 - seat
        var flips: [Int] = []
        for (dr, df) in kingSteps {
            var r = i / 8 + dr, f = i % 8 + df
            var run: [Int] = []
            while r >= 0, r < 8, f >= 0, f < 8, c[r * 8 + f] == them {
                run.append(r * 8 + f)
                r += dr; f += df
            }
            if !run.isEmpty, r >= 0, r < 8, f >= 0, f < 8, c[r * 8 + f] == me { flips += run }
        }
        return flips
    }

    // MARK: Dots & boxes (edges 0-29 horizontal: row*5+col, rows 0...5; edges 30-59 vertical: 30+row*6+col, cols 0...5)

    /// The four edges of box (row, col).
    static func dotsBoxEdges(_ r: Int, _ c: Int) -> [Int] { [r * 5 + c, (r + 1) * 5 + c, 30 + r * 6 + c, 30 + r * 6 + c + 1] }

    private static func dotsApply(_ s: inout ArcadeState, _ m: ArcadeMove) {
        s.cells[m.a] = s.turn + 1
        s.last = [m.a]
        var scored = false
        for r in 0..<5 {
            for c in 0..<5 where s.aux[r * 5 + c] == 0 {
                if dotsBoxEdges(r, c).allSatisfy({ s.cells[$0] != 0 }) {
                    s.aux[r * 5 + c] = s.turn + 1
                    scored = true
                }
            }
        }
        if !s.cells.contains(0) {
            let a = s.aux.filter { $0 == 1 }.count, b = s.aux.filter { $0 == 2 }.count
            s.result = a > b ? 0 : 1
            s.note = "\(a) boxes to \(b)."
        } else if !scored {
            s.turn = 1 - s.turn
        } else {
            s.note = "Box! Go again."
        }
    }

    // MARK: Battleship (cells: 0 water, 1 ship, 2 miss, 3 hit; aux: ship id)

    private static func battleshipApply(_ s: inout ArcadeState, _ m: ArcadeMove) {
        let board = 1 - s.turn
        let i = board * 100 + m.a
        s.last = [i]
        if s.cells[i] == 1 {
            s.cells[i] = 3
            if !hasAfloat(s, board: board, ship: s.aux[i]) {
                s.note = "Sunk their \(["carrier", "battleship", "cruiser", "submarine", "destroyer"][min(max(s.aux[i] - 1, 0), 4)])!"
            } else {
                s.note = "Hit!"
            }
            if !s.cells[board * 100..<board * 100 + 100].contains(1) {
                s.result = s.turn
                s.note = "Fleet destroyed!"
                return
            }
        } else {
            s.cells[i] = 2
            s.note = "Miss."
        }
        s.turn = board
    }

    // MARK: Mancala (0-5 pits, 6 store; 7-12 pits, 13 store)

    private static func mancalaApply(_ s: inout ArcadeState, _ m: ArcadeMove) {
        var seeds = s.cells[m.a]
        s.cells[m.a] = 0
        let myStore = s.turn == 0 ? 6 : 13, theirStore = s.turn == 0 ? 13 : 6
        var i = m.a
        while seeds > 0 {
            i = (i + 1) % 14
            if i == theirStore { continue }
            s.cells[i] += 1
            seeds -= 1
        }
        s.last = [m.a, i]
        let mine = s.turn == 0 ? (0...5) : (7...12)
        if mine.contains(i), s.cells[i] == 1, s.cells[12 - i] > 0 {
            s.cells[myStore] += s.cells[12 - i] + 1
            s.cells[12 - i] = 0
            s.cells[i] = 0
            s.note = "Capture!"
        }
        let empty0 = (0...5).allSatisfy { s.cells[$0] == 0 }, empty1 = (7...12).allSatisfy { s.cells[$0] == 0 }
        if empty0 || empty1 {
            for p in 0...5 { s.cells[6] += s.cells[p]; s.cells[p] = 0 }
            for p in 7...12 { s.cells[13] += s.cells[p]; s.cells[p] = 0 }
            s.result = s.cells[6] == s.cells[13] ? 2 : s.cells[6] > s.cells[13] ? 0 : 1
            s.note = "\(s.cells[6]) to \(s.cells[13])."
            return
        }
        if i == myStore { s.note = "Landed in your store: go again!" } else { s.turn = 1 - s.turn }
    }

    // MARK: Nine Men's Morris (24 points, three nested squares; aux: placed by seat 0, by seat 1, removing)

    static let morrisAdjacent: [[Int]] = [
        [1, 9], [0, 2, 4], [1, 14], [4, 10], [1, 3, 5, 7], [4, 13], [7, 11], [4, 6, 8], [7, 12],
        [0, 10, 21], [3, 9, 11, 18], [6, 10, 15], [8, 13, 17], [5, 12, 14, 20], [2, 13, 23],
        [11, 16], [15, 17, 19], [12, 16], [10, 19], [16, 18, 20, 22], [13, 19], [9, 22], [19, 21, 23], [14, 22],
    ]
    static let morrisMills: [[Int]] = [
        [0, 1, 2], [3, 4, 5], [6, 7, 8], [9, 10, 11], [12, 13, 14], [15, 16, 17], [18, 19, 20], [21, 22, 23],
        [0, 9, 21], [3, 10, 18], [6, 11, 15], [1, 4, 7], [16, 19, 22], [8, 12, 17], [5, 13, 20], [2, 14, 23],
    ]
    /// Where each point sits on a 7×7 layout (column, row from the top).
    static let morrisLayout: [(Int, Int)] = [
        (0, 0), (3, 0), (6, 0), (1, 1), (3, 1), (5, 1), (2, 2), (3, 2), (4, 2),
        (0, 3), (1, 3), (2, 3), (4, 3), (5, 3), (6, 3),
        (2, 4), (3, 4), (4, 4), (1, 5), (3, 5), (5, 5), (0, 6), (3, 6), (6, 6),
    ]

    private static func inMill(_ c: [Int], _ p: Int) -> Bool {
        guard c[p] != 0 else { return false }
        return morrisMills.contains { $0.contains(p) && $0.allSatisfy { c[$0] == c[p] } }
    }

    private static func morrisMoves(_ s: ArcadeState) -> [ArcadeMove] {
        let me = s.turn + 1, them = 2 - s.turn
        if s.aux[2] == 1 {
            let targets = (0..<24).filter { s.cells[$0] == them }
            let free = targets.filter { !inMill(s.cells, $0) }
            return (free.isEmpty ? targets : free).map { ArcadeMove(a: $0) }
        }
        if s.aux[s.turn] < 9 { return (0..<24).filter { s.cells[$0] == 0 }.map { ArcadeMove(a: $0) } }
        let mine = (0..<24).filter { s.cells[$0] == me }
        var out: [ArcadeMove] = []
        let flying = mine.count == 3
        for p in mine {
            for q in flying ? Array(0..<24) : morrisAdjacent[p] where s.cells[q] == 0 { out.append(ArcadeMove(a: p, b: q)) }
        }
        return out
    }

    private static func morrisApply(_ s: inout ArcadeState, _ m: ArcadeMove) {
        let me = s.turn + 1
        if s.aux[2] == 1 {
            s.cells[m.a] = 0
            s.last = [m.a]
            s.aux[2] = 0
        } else {
            var to = m.a
            if s.aux[s.turn] < 9 {
                s.cells[m.a] = me
                s.aux[s.turn] += 1
                s.last = [m.a]
            } else {
                s.cells[m.a] = 0
                s.cells[m.b] = me
                to = m.b
                s.last = [m.a, m.b]
            }
            if inMill(s.cells, to), s.cells.contains(2 - s.turn) {
                s.aux[2] = 1
                s.note = "A mill! Remove one of theirs."
                return
            }
        }
        s.turn = 1 - s.turn
        let them = s.turn + 1
        let left = s.cells.filter { $0 == them }.count
        if s.aux[s.turn] >= 9 && left < 3 {
            s.result = 1 - s.turn
            s.note = "Down to two pieces."
        } else if morrisMoves(s).isEmpty {
            s.result = 1 - s.turn
            s.note = "No moves left."
        } else if s.moves >= 300 {
            s.result = 2
            s.note = "Draw: 300 moves."
        }
    }

    // MARK: Memory (cells: card values; aux 0-35: 0 face down, 1 face up, 2/3 matched by seat; aux 36, 37: the two cards showing)

    private static func memoryApply(_ s: inout ArcadeState, _ m: ArcadeMove) {
        if s.aux[36] >= 0, s.aux[37] >= 0 {   // last turn's mismatch turns back over
            s.aux[s.aux[36]] = 0
            s.aux[s.aux[37]] = 0
            s.aux[36] = -1
            s.aux[37] = -1
        }
        s.aux[m.a] = 1
        s.last = [m.a]
        if s.aux[36] < 0 {
            s.aux[36] = m.a
            return
        }
        let first = s.aux[36]
        s.last = [first, m.a]
        if s.cells[first] == s.cells[m.a] {
            s.aux[first] = s.turn + 2
            s.aux[m.a] = s.turn + 2
            s.aux[36] = -1
            s.note = "A match! Go again."
            if !(0..<36).contains(where: { s.aux[$0] < 2 }) {
                let a = (0..<36).filter { s.aux[$0] == 2 }.count / 2, b = (0..<36).filter { s.aux[$0] == 3 }.count / 2
                s.result = a == b ? 2 : a > b ? 0 : 1
                s.note = "\(a) pairs to \(b)."
            }
        } else {
            s.aux[37] = m.a
            s.note = "No match."
            s.turn = 1 - s.turn
        }
    }

    // MARK: Go (aux: ko point, consecutive passes, black captures, white captures; move 81 is a pass)

    private static func goNeighbors(_ i: Int) -> [Int] {
        var n: [Int] = []
        if i % 9 > 0 { n.append(i - 1) }
        if i % 9 < 8 { n.append(i + 1) }
        if i >= 9 { n.append(i - 9) }
        if i < 72 { n.append(i + 9) }
        return n
    }

    private static func goGroup(_ c: [Int], _ start: Int) -> (stones: [Int], liberties: Int) {
        let color = c[start]
        var seen = Set([start]), stack = [start], libs = Set<Int>()
        while let p = stack.popLast() {
            for q in goNeighbors(p) {
                if c[q] == 0 { libs.insert(q) } else if c[q] == color, seen.insert(q).inserted { stack.append(q) }
            }
        }
        return (Array(seen), libs.count)
    }

    /// Plays at `i`; nil when it's illegal (suicide or an immediate ko recapture).
    private static func goTry(_ s: ArcadeState, _ i: Int) -> (cells: [Int], captured: Int, ko: Int)? {
        guard s.cells[i] == 0, i != s.aux[0] else { return nil }
        var c = s.cells
        let me = s.turn + 1
        c[i] = me
        var captured: [Int] = []
        for q in goNeighbors(i) where c[q] == 3 - me {
            let g = goGroup(c, q)
            if g.liberties == 0 {
                for st in g.stones { c[st] = 0 }
                captured += g.stones
            }
        }
        let mine = goGroup(c, i)
        if mine.liberties == 0 { return nil }
        let ko = captured.count == 1 && mine.stones.count == 1 && mine.liberties == 1 ? captured[0] : -1
        return (c, captured.count, ko)
    }

    private static func goMoves(_ s: ArcadeState) -> [ArcadeMove] {
        (0..<81).filter { goTry(s, $0) != nil }.map { ArcadeMove(a: $0) } + [ArcadeMove(a: 81)]
    }

    /// Area scoring: stones plus empty regions touching only that color.
    static func goScore(_ c: [Int]) -> (black: Int, white: Int) {
        var black = c.filter { $0 == 1 }.count, white = c.filter { $0 == 2 }.count
        var seen = Set<Int>()
        for i in 0..<81 where c[i] == 0 && !seen.contains(i) {
            var region = [i], stack = [i], touches = Set<Int>()
            seen.insert(i)
            while let p = stack.popLast() {
                for q in goNeighbors(p) {
                    if c[q] == 0 {
                        if seen.insert(q).inserted { stack.append(q); region.append(q) }
                    } else {
                        touches.insert(c[q])
                    }
                }
            }
            if touches == [1] { black += region.count } else if touches == [2] { white += region.count }
        }
        return (black, white)
    }

    private static func goApply(_ s: inout ArcadeState, _ m: ArcadeMove) {
        if m.a == 81 {
            s.aux[1] += 1
            s.aux[0] = -1
            s.last = []
            s.note = "Pass."
            if s.aux[1] >= 2 { goFinish(&s); return }
        } else if let r = goTry(s, m.a) {
            s.cells = r.cells
            s.aux[0] = r.ko
            s.aux[1] = 0
            s.aux[2 + s.turn] += r.captured
            s.last = [m.a]
        }
        s.turn = 1 - s.turn
        if s.moves >= 400 { goFinish(&s) }
    }

    private static func goFinish(_ s: inout ArcadeState) {
        let score = goScore(s.cells)
        let white = Double(score.white) + 6.5
        s.result = Double(score.black) > white ? 0 : 1
        s.note = "Black \(score.black), white \(score.white) + 6.5 komi."
    }

    // MARK: Hex (11×11, rhombus: seat 0 joins top to bottom, seat 1 left to right)

    static func hexNeighbors(_ i: Int) -> [Int] {
        let r = i / 11, c = i % 11
        return [(r - 1, c), (r - 1, c + 1), (r, c - 1), (r, c + 1), (r + 1, c - 1), (r + 1, c)]
            .filter { $0.0 >= 0 && $0.0 < 11 && $0.1 >= 0 && $0.1 < 11 }.map { $0.0 * 11 + $0.1 }
    }

    private static func hexConnected(_ c: [Int], _ seat: Int) -> Bool {
        let me = seat + 1
        var stack = (0..<11).map { seat == 0 ? $0 : $0 * 11 }.filter { c[$0] == me }
        var seen = Set(stack)
        while let p = stack.popLast() {
            if seat == 0 ? p / 11 == 10 : p % 11 == 10 { return true }
            for q in hexNeighbors(p) where c[q] == me && seen.insert(q).inserted { stack.append(q) }
        }
        return false
    }

    // MARK: Computer opponent

    /// Good enough to be a fun opponent, not to beat anyone who's thinking. It sees only what
    /// its seat may see, plays wins it can see and stops yours.
    static func cpuMove(_ view: ArcadeState, rng: inout SplitMix64) -> ArcadeMove? {
        let moves = legalMoves(view)
        guard !moves.isEmpty else { return nil }
        let seat = view.turn
        // Random boards don't have useful lookahead: their moves depend on what's hidden.
        if view.kind == .memory { return memoryPick(view, moves, &rng) }
        if view.kind == .battleship { return battleshipPick(view, moves, &rng) }
        if view.kind == .nim {
            let x = view.cells.reduce(0, ^)
            if x != 0, let m = moves.first(where: { (view.cells[$0.a] - $0.b) == (view.cells[$0.a] ^ x) }) { return m }
            return moves.randomElement(using: &rng)
        }
        let lookahead = moves.count <= 60 && view.kind != .gomoku && view.kind != .hex && view.kind != .go || view.kind == .chess
        // Every move gets its own look at the future, on whichever core is free.
        let scores = Par.map(moves.count, grain: lookahead ? 2 : 6) { i -> Double in
            let m = moves[i]
            if view.kind == .go, goFillsOwnEye(view, m.a) { return -1000 }
            var t = view
            apply(&t, m)
            if t.result == seat { return 100_000 }
            if t.result == 1 - seat { return -90_000 }
            if t.result == 2 { return -50 }
            guard lookahead, t.turn != seat else { return evaluate(t, seat) }
            var worst = Double.infinity
            for r in legalMoves(t) {
                var u = t
                fastApply(&u, r)
                var e = u.result == 1 - seat ? -50_000 : evaluate(u, seat)
                // `fastApply` doesn't notice checkmate, and being mated is worth noticing.
                if u.kind == .chess, chessInCheck(u.cells, seat), chessMoves(u).isEmpty { e = -50_000 }
                worst = min(worst, e)
            }
            return worst < .infinity ? worst : evaluate(t, seat)
        }
        var best: [ArcadeMove] = []
        var bestScore = -Double.infinity
        let noise = view.kind == .go || view.kind == .hex ? 0.15 : 0.6
        for (m, s) in zip(moves, scores) {
            // In Go, a move that gains nothing is worse than no move: pass, and let the game end.
            let score = s + (m.a == 81 && view.kind == .go ? 0.45 : Double.random(in: 0..<noise, using: &rng))
            if score > bestScore + 0.001 { bestScore = score; best = [m] } else if abs(score - bestScore) <= 0.001 { best.append(m) }
        }
        return best.randomElement(using: &rng)
    }

    private static func goFillsOwnEye(_ s: ArcadeState, _ i: Int) -> Bool {
        guard i < 81 else { return false }
        return goNeighbors(i).allSatisfy { s.cells[$0] == s.turn + 1 && goGroup(s.cells, $0).liberties > 1 }
    }

    /// Like `apply`, skipping chess's costly end-of-game check.
    private static func fastApply(_ s: inout ArcadeState, _ m: ArcadeMove) {
        if s.kind == .chess { chessApply(&s, m) } else { apply(&s, m) }
    }

    private static func evaluate(_ s: ArcadeState, _ seat: Int) -> Double {
        let sign = seat == 0 ? 1.0 : -1.0
        switch s.kind {
        case .chess:
            let values = [0.0, 1, 3, 3.2, 5, 9, 0]
            var v = 0.0
            for (i, p) in s.cells.enumerated() where p != 0 {
                let t = chessType(p)
                var worth = values[t]
                let r = Double(i / 8), f = Double(i % 8)
                worth += 0.03 * (3.5 - abs(3.5 - r)) + 0.03 * (3.5 - abs(3.5 - f))
                v += chessSide(p) == 0 ? worth : -worth
            }
            return v * sign
        case .checkers:
            var v = 0.0
            for p in s.cells { v += p == 1 ? 1 : p == 2 ? 1.6 : p == 3 ? -1 : p == 4 ? -1.6 : 0 }
            return v * sign
        case .reversi:
            var v = 0.0
            let corners: Set<Int> = [0, 7, 56, 63]
            for (i, p) in s.cells.enumerated() where p != 0 {
                let w = corners.contains(i) ? 12.0 : (i % 8 == 0 || i % 8 == 7 || i / 8 == 0 || i / 8 == 7) ? 2 : 1
                v += p == 1 ? w : -w
            }
            return v * sign
        case .dotsAndBoxes:
            let a = s.aux.filter { $0 == 1 }.count, b = s.aux.filter { $0 == 2 }.count
            var v = Double(a - b) * sign * 5
            // Don't hand over a box: third edges are bad.
            for r in 0..<5 { for c in 0..<5 where s.aux[r * 5 + c] == 0 && dotsBoxEdges(r, c).filter({ s.cells[$0] != 0 }).count == 3 { v -= s.turn == seat ? -1 : 2 } }
            return v
        case .mancala: return Double(s.cells[6] - s.cells[13]) * sign
        case .morris:
            let a = s.cells.filter { $0 == 1 }.count, b = s.cells.filter { $0 == 2 }.count
            // Someone about to take a piece has as good as taken it. (That's also why it blocks mills.)
            var v = Double(a - b) * sign + (s.aux[2] == 1 ? (s.turn == seat ? 2 : -2) : 0)
            for m in morrisMills {      // two in a row with the third place open
                let x = m.filter { s.cells[$0] == seat + 1 }.count, y = m.filter { s.cells[$0] == 2 - seat }.count
                if x == 2, y == 0 { v += 0.3 } else if y == 2, x == 0 { v -= 0.35 }
            }
            return v
        case .go: return goEstimate(s, seat)
        case .gomoku: return fiveScore(s.cells, seat)
        case .hex: return Double(hexDistance(s.cells, 1 - seat) - hexDistance(s.cells, seat)) * 3 + lineScore(s, seat) * 0.01
        case .connectFour, .ticTacToe:
            return lineScore(s, seat)
        default: return 0
        }
    }

    /// Gomoku: every stretch of five that only one side has stones in. It's the opponent's move, so
    /// their fours count as lost games and their open threes as emergencies.
    private static func fiveScore(_ c: [Int], _ seat: Int) -> Double {
        let mine = [0.0, 0.4, 3, 22, 160, 0], theirs = [0.0, 0.5, 4, 60, 20_000, 0]
        var v = 0.0
        for r in 0..<15 { for k in 0..<15 { for (dr, dk) in [(0, 1), (1, 0), (1, 1), (1, -1)] {
            let er = r + dr * 4, ek = k + dk * 4
            guard er < 15, ek >= 0, ek < 15 else { continue }
            var x = 0, y = 0
            for n in 0..<5 {
                let s = c[(r + dr * n) * 15 + k + dk * n]
                if s == seat + 1 { x += 1 } else if s != 0 { y += 1 }
            }
            if y == 0 { v += mine[x] } else if x == 0 { v -= theirs[y] }
        } } }
        return v
    }

    /// How many more stones this side needs to connect, at the very least.
    private static func hexDistance(_ c: [Int], _ seat: Int) -> Int {
        let me = seat + 1
        var dist = [Int](repeating: 999, count: 121)
        var now: [Int] = [], next: [Int] = []       // reached at this cost; reached at one more
        func reach(_ i: Int, _ d: Int) {
            guard c[i] == 0 || c[i] == me else { return }
            let cost = d + (c[i] == me ? 0 : 1)
            guard cost < dist[i] else { return }
            dist[i] = cost
            if cost == d { now.append(i) } else { next.append(i) }
        }
        for k in 0..<11 { reach(seat == 0 ? k : k * 11, 0) }
        var d = 0
        while !now.isEmpty || !next.isEmpty {
            if now.isEmpty { now = next; next = []; d += 1 }
            let p = now.removeLast()
            guard dist[p] == d else { continue }
            for q in hexNeighbors(p) { reach(q, d) }
        }
        return (0..<11).map { dist[seat == 0 ? 110 + $0 : $0 * 11 + 10] }.min() ?? 999
    }

    /// Go: each stone leans on the points around it; whoever leans hardest owns the point, including
    /// points with a lone stone of the other color on them. Groups about to be captured count as captured.
    private static func goEstimate(_ s: ArcadeState, _ seat: Int) -> Double {
        var lean = [Double](repeating: 0, count: 81)
        let me = seat + 1
        for i in 0..<81 where s.cells[i] != 0 {
            let sign = s.cells[i] == me ? 1.0 : -1.0, r = i / 9, c = i % 9
            for dr in -3...3 { for dc in -3...3 {
                let d = abs(dr) + abs(dc), rr = r + dr, cc = c + dc
                if d <= 3, rr >= 0, rr < 9, cc >= 0, cc < 9 { lean[rr * 9 + cc] += sign * [4.0, 2, 1, 0.5][d] }
            } }
        }
        var v = lean.reduce(0) { $0 + min(max($1 / 3, -1), 1) }
        v += Double(s.aux[2 + seat] - s.aux[3 - seat]) * 1.0
        var seen = Set<Int>()
        for i in 0..<81 where s.cells[i] != 0 && !seen.contains(i) {
            let g = goGroup(s.cells, i)
            seen.formUnion(g.stones)
            let n = Double(g.stones.count), mine = s.cells[i] == me
            if g.liberties == 1 { v += mine ? -2 * n - 1 : (s.turn == seat ? 2 : 0.8) * n }   // they move next: a group in danger is gone
            else if g.liberties == 2 { v += mine ? -0.3 * n : 0.3 * n }
        }
        return v
    }

    /// Rewards owning long lines (and the middle), and punishes the opponent's.
    private static func lineScore(_ s: ArcadeState, _ seat: Int) -> Double {
        let sh = s.kind.shape
        let w = sh.w, h = sh.h
        var v = 0.0
        for i in s.cells.indices where s.cells[i] != 0 {
            let side = s.cells[i] == seat + 1 ? 1.0 : -1.2
            let r = i / w, c = i % w
            let center = -abs(Double(r) - Double(h - 1) / 2) - abs(Double(c) - Double(w - 1) / 2)
            v += side * center * 0.1
            for (dr, dc) in [(0, 1), (1, 0), (1, 1), (1, -1)] {
                var run = 1, rr = r + dr, cc = c + dc
                while rr >= 0, rr < h, cc >= 0, cc < w, s.cells[rr * w + cc] == s.cells[i] { run += 1; rr += dr; cc += dc }
                v += side * Double(run * run)
            }
        }
        return v
    }

    private static func memoryPick(_ v: ArcadeState, _ moves: [ArcadeMove], _ rng: inout SplitMix64) -> ArcadeMove? {
        // It only knows what's face up right now: a forgetful opponent, on purpose.
        if v.aux[36] >= 0, v.aux[37] < 0 {
            let wanted = v.cells[v.aux[36]]
            if let m = moves.first(where: { v.cells[$0.a] == wanted && wanted != 0 }) { return m }
        }
        return moves.randomElement(using: &rng)
    }

    private static func battleshipPick(_ v: ArcadeState, _ moves: [ArcadeMove], _ rng: inout SplitMix64) -> ArcadeMove? {
        let off = (1 - v.turn) * 100
        let hunting = moves.filter { m in
            let r = m.a / 10, c = m.a % 10
            return [(r - 1, c), (r + 1, c), (r, c - 1), (r, c + 1)].contains { rr, cc in
                guard rr >= 0, rr < 10, cc >= 0, cc < 10 else { return false }
                let i = off + rr * 10 + cc
                return v.cells[i] == 3 && v.aux[i] == 0   // a hit on a ship not sunk yet
            }
        }
        if let m = hunting.randomElement(using: &rng) { return m }
        return moves.filter { ($0.a / 10 + $0.a % 10) % 2 == 0 }.randomElement(using: &rng) ?? moves.randomElement(using: &rng)
    }
}

/// One computer-game table, as everyone sees it in LazyNet.
struct ArcadeTable: Codable, Equatable, Identifiable {
    var id: UInt32
    var kind: ArcadeKind
    var seats: [UInt32]        // two entries: 0 = open, kArcadeCPU = the computer
    var names: [String]
    var result = -1
    var turn = 0
    var rematch: [UInt32] = []
    var watchers = 0

    var open: Bool { seats.contains(0) }

    func sanitized() -> ArcadeTable? {
        guard seats.count == 2, names.count == 2 else { return nil }
        var t = self
        t.names = names.map { $0.limited(20) }
        t.result = (-1...2).contains(result) ? result : -1
        t.turn = turn == 1 ? 1 : 0
        t.rematch = Array(rematch.prefix(2))
        return t
    }
}

let kArcadeCPU = UInt32.max
let kMaxArcadeTables = 32
