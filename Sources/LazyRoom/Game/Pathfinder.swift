import simd

/// A route found by `NavGrid.findPath`.
struct NavPath {
    var points: [SIMD2<Float>]   // waypoints after the start position
    var reached: Bool            // false: the goal was walled off; this gets as close as possible
    var length: Float
}

/// Walkability grid for click-to-walk. Solid furniture is grown by the avatar's
/// radius (plus a hair), so any point marked free can hold the avatar, and a straight
/// line through free cells can be walked without bumping into anything.
struct NavGrid {
    let cell: Float
    let nx: Int
    let nz: Int
    let origin: SIMD2<Float>      // min corner of cell (0, 0)
    private(set) var blocked: [Bool]

    init(room: Room, clearance: Float = 0.3, cell: Float = 0.15) {
        self.cell = cell
        nx = max(1, Int((room.width / cell).rounded(.up)))
        nz = max(1, Int((room.depth / cell).rounded(.up)))
        origin = SIMD2(-room.width / 2, -room.depth / 2)
        var b = [Bool](repeating: false, count: nx * nz)
        let hw = room.width / 2 - clearance, hd = room.depth / 2 - clearance
        for j in 0..<nz {
            for i in 0..<nx {
                let c = origin + SIMD2(Float(i) + 0.5, Float(j) + 0.5) * cell
                if abs(c.x) > hw || abs(c.y) > hd { b[j * nx + i] = true }
            }
        }
        for item in room.items where item.kind.spec.solid {
            let h = item.halfExtents + clearance
            let i0 = max(0, Int(((item.x - h.x - origin.x) / cell).rounded(.down)))
            let i1 = min(nx - 1, Int(((item.x + h.x - origin.x) / cell).rounded(.down)))
            let j0 = max(0, Int(((item.z - h.y - origin.y) / cell).rounded(.down)))
            let j1 = min(nz - 1, Int(((item.z + h.y - origin.y) / cell).rounded(.down)))
            guard i0 <= i1, j0 <= j1 else { continue }
            for j in j0...j1 {
                for i in i0...i1 {
                    let c = origin + SIMD2(Float(i) + 0.5, Float(j) + 0.5) * cell
                    if abs(c.x - item.x) < h.x && abs(c.y - item.z) < h.y { b[j * nx + i] = true }
                }
            }
        }
        blocked = b
    }

    // MARK: Cells

    @inline(__always) func center(_ idx: Int) -> SIMD2<Float> {
        origin + SIMD2(Float(idx % nx) + 0.5, Float(idx / nx) + 0.5) * cell
    }

    func cellIndex(_ p: SIMD2<Float>) -> Int? {
        let q = (p - origin) / cell
        guard q.x >= 0, q.y >= 0 else { return nil }
        let i = Int(q.x), j = Int(q.y)
        guard i < nx, j < nz else { return nil }
        return j * nx + i
    }

    func isBlocked(_ p: SIMD2<Float>) -> Bool {
        guard let i = cellIndex(p) else { return true }
        return blocked[i]
    }

    /// The free cell closest to `p` (searching outward ring by ring).
    func nearestFree(_ p: SIMD2<Float>, maxRadius: Int = 40) -> Int? {
        let q = (p - origin) / cell
        let ci = min(max(Int(q.x.rounded(.down)), 0), nx - 1)
        let cj = min(max(Int(q.y.rounded(.down)), 0), nz - 1)
        if !blocked[cj * nx + ci] { return cj * nx + ci }
        var best: (Int, Float)?
        var foundAt: Int?
        for r in 1...maxRadius {
            for j in (cj - r)...(cj + r) where j >= 0 && j < nz {
                let ring = j == cj - r || j == cj + r
                var i = ci - r
                while i <= ci + r {
                    if i >= 0 && i < nx && !blocked[j * nx + i] {
                        let idx = j * nx + i
                        let d = simd_distance_squared(center(idx), p)
                        if best == nil || d < best!.1 { best = (idx, d) }
                    }
                    i += ring ? 1 : 2 * r   // middle rows: only the two ends belong to the ring
                }
            }
            // Something one ring further out can still be closer in straight-line terms; one more ring settles it.
            if let b = best {
                if let f = foundAt, r > f { return b.0 }
                if foundAt == nil { foundAt = r }
            }
        }
        return best?.0
    }

    /// True when the avatar can walk straight from `a` to `b`.
    func lineFree(_ a: SIMD2<Float>, _ b: SIMD2<Float>) -> Bool {
        let d = simd_distance(a, b)
        let steps = max(1, Int((d / (cell * 0.5)).rounded(.up)))
        for s in 0...steps {
            if isBlocked(simd_mix(a, b, SIMD2(repeating: Float(s) / Float(steps)))) { return false }
        }
        return true
    }

    // MARK: A*

    /// 8-connected A* (no cutting corners past furniture), then string-pulled into
    /// straight segments. If the goal can't be reached, the path leads to the reachable
    /// spot closest to it; returns nil only when there's nowhere to go at all.
    func findPath(from a: SIMD2<Float>, to goal: SIMD2<Float>, maxExpansions: Int = 120_000) -> NavPath? {
        guard let s = nearestFree(a, maxRadius: 12), let g = nearestFree(goal) else { return nil }
        let goalFree = !isBlocked(goal)
        let n = nx * nz
        var gScore = [Float](repeating: .infinity, count: n)
        var parent = [Int32](repeating: -1, count: n)
        var closed = [Bool](repeating: false, count: n)
        var heap = MinHeap()
        let gc = SIMD2(g % nx, g / nx)
        func h(_ idx: Int) -> Float {
            let dx = Float(abs(idx % nx - gc.x)), dz = Float(abs(idx / nx - gc.y))
            return (dx + dz + (Float(2).squareRoot() - 2) * min(dx, dz)) * cell
        }
        gScore[s] = 0
        heap.push(h(s), s)
        var best = (s, h(s))
        var expansions = 0
        var reached = false
        let diag = Float(2).squareRoot() * cell
        while let cur = heap.pop() {
            if closed[cur] { continue }
            closed[cur] = true
            if cur == g { reached = true; best = (g, 0); break }
            let hc = h(cur)
            if hc < best.1 { best = (cur, hc) }
            expansions += 1
            if expansions > maxExpansions { break }
            let i = cur % nx, j = cur / nx
            for dj in -1...1 {
                for di in -1...1 where di != 0 || dj != 0 {
                    let ni = i + di, nj = j + dj
                    guard ni >= 0, nj >= 0, ni < nx, nj < nz else { continue }
                    let nb = nj * nx + ni
                    if blocked[nb] || closed[nb] { continue }
                    if di != 0 && dj != 0 && (blocked[j * nx + ni] || blocked[nj * nx + i]) { continue }
                    let ng = gScore[cur] + (di != 0 && dj != 0 ? diag : cell)
                    if ng < gScore[nb] {
                        gScore[nb] = ng
                        parent[nb] = Int32(cur)
                        heap.push(ng + h(nb), nb)
                    }
                }
            }
        }
        // Rebuild the chain of cells.
        var cells: [Int] = []
        var c = best.0
        while c >= 0 {
            cells.append(c)
            c = Int(parent[c])
        }
        cells.reverse()
        var raw = cells.map(center)
        if reached && goalFree { raw[raw.count - 1] = goal }
        if raw.count == 1 && simd_distance(raw[0], a) < 0.05 {
            return NavPath(points: [], reached: reached, length: 0)
        }

        // String pulling: from each corner, jump as far ahead as a straight line allows.
        var pts: [SIMD2<Float>] = [raw[0]]
        var i = 0
        while i < raw.count - 1 {
            var k = i + 1
            while k + 1 < raw.count && lineFree(raw[i], raw[k + 1]) { k += 1 }
            pts.append(raw[k])
            i = k
        }
        // The first point is the start cell; skip it when it's in a straight line from where we stand.
        if pts.count > 1 && lineFree(a, pts[1]) { pts.removeFirst() }
        var len: Float = 0
        var prev = a
        for p in pts { len += simd_distance(prev, p); prev = p }
        return NavPath(points: pts, reached: reached, length: len)
    }
}

/// Binary min-heap of (priority, cell) for A*.
private struct MinHeap {
    private var keys: [Float] = []
    private var vals: [Int] = []

    mutating func push(_ k: Float, _ v: Int) {
        keys.append(k); vals.append(v)
        var i = keys.count - 1
        while i > 0 {
            let p = (i - 1) / 2
            if keys[p] <= keys[i] { break }
            keys.swapAt(p, i); vals.swapAt(p, i)
            i = p
        }
    }

    mutating func pop() -> Int? {
        guard let top = vals.first else { return nil }
        let lastK = keys.removeLast(), lastV = vals.removeLast()
        if !keys.isEmpty {
            keys[0] = lastK; vals[0] = lastV
            var i = 0
            while true {
                let l = 2 * i + 1, r = l + 1
                var m = i
                if l < keys.count && keys[l] < keys[m] { m = l }
                if r < keys.count && keys[r] < keys[m] { m = r }
                if m == i { break }
                keys.swapAt(m, i); vals.swapAt(m, i)
                i = m
            }
        }
        return top
    }
}
