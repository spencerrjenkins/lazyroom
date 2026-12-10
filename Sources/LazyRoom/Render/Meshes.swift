import simd

/// Matches `struct Vertex { float3 p; float3 n; }` in the shader (32-byte stride).
struct MeshVertex {
    var p: SIMD3<Float>
    var n: SIMD3<Float>
}

struct MeshRange {
    var start: Int
    var count: Int
}

/// Generates flat-shaded low-poly primitives into one shared vertex array.
/// Flat shading means every triangle has its own vertices, so lighting can be
/// computed once per vertex and passed through to the fragment shader unchanged.
struct MeshBuilder {
    private(set) var vertices: [MeshVertex] = []
    private(set) var ranges: [MeshRange] = Array(repeating: MeshRange(start: 0, count: 0), count: MeshKind.allCases.count)

    static func build() -> MeshBuilder {
        var b = MeshBuilder()
        b.add(.cube) { $0.cube() }
        b.add(.cylinder) { $0.lathe([(0.5, 0.5), (0.5, -0.5)], segments: 14, capTop: true, capBottom: true) }
        b.add(.sphere) { $0.sphere(radius: 0.5, centerOffset: 0, rings: 8, segments: 12) }
        b.add(.cone) { $0.lathe([(0.0001, 0.5), (0.5, -0.5)], segments: 14, capTop: false, capBottom: true) }
        b.add(.capsule) { $0.capsule(radius: 0.3, height: 1.0) }
        b.add(.quad) { m in
            let a = SIMD3<Float>(-0.5, 0, -0.5), b = SIMD3<Float>(0.5, 0, -0.5)
            let c = SIMD3<Float>(0.5, 0, 0.5), d = SIMD3<Float>(-0.5, 0, 0.5)
            m.tri(a, b, c, outward: [0, 1, 0]); m.tri(a, c, d, outward: [0, 1, 0])
        }
        return b
    }

    private mutating func add(_ kind: MeshKind, _ gen: (inout MeshBuilder) -> Void) {
        let start = vertices.count
        gen(&self)
        ranges[kind.rawValue] = MeshRange(start: start, count: vertices.count - start)
    }

    /// Adds a triangle, flipping it if needed so its normal points along `outward`
    /// (for convex shapes around the origin, the triangle centroid works).
    mutating func tri(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, outward: SIMD3<Float>? = nil) {
        var n = simd_cross(b - a, c - a)
        let len = simd_length(n)
        guard len > 1e-9 else { return }
        n /= len
        let out = outward ?? (a + b + c) / 3
        if simd_dot(n, out) < 0 {
            vertices += [MeshVertex(p: a, n: -n), MeshVertex(p: c, n: -n), MeshVertex(p: b, n: -n)]
        } else {
            vertices += [MeshVertex(p: a, n: n), MeshVertex(p: b, n: n), MeshVertex(p: c, n: n)]
        }
    }

    mutating func quad(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, _ d: SIMD3<Float>) {
        tri(a, b, c); tri(a, c, d)
    }

    mutating func cube() {
        let h: Float = 0.5
        let p = [SIMD3<Float>(-h, -h, -h), [h, -h, -h], [h, h, -h], [-h, h, -h],
                 [-h, -h, h], [h, -h, h], [h, h, h], [-h, h, h]]
        let faces = [[0, 1, 2, 3], [4, 5, 6, 7], [0, 4, 7, 3], [1, 5, 6, 2], [3, 2, 6, 7], [0, 1, 5, 4]]
        for f in faces { quad(p[f[0]], p[f[1]], p[f[2]], p[f[3]]) }
    }

    /// Surface of revolution around Y through a list of (radius, y) rings.
    mutating func lathe(_ rings: [(Float, Float)], segments: Int, capTop: Bool, capBottom: Bool) {
        func pt(_ r: Float, _ y: Float, _ i: Int) -> SIMD3<Float> {
            let a = Float(i) / Float(segments) * 2 * .pi
            return SIMD3(r * cos(a), y, r * sin(a))
        }
        for k in 0..<(rings.count - 1) {
            let (r0, y0) = rings[k], (r1, y1) = rings[k + 1]
            for i in 0..<segments {
                quad(pt(r0, y0, i), pt(r0, y0, i + 1), pt(r1, y1, i + 1), pt(r1, y1, i))
            }
        }
        if capTop, let (r, y) = rings.first {
            for i in 0..<segments { tri(SIMD3(0, y, 0), pt(r, y, i), pt(r, y, i + 1), outward: [0, 1, 0]) }
        }
        if capBottom, let (r, y) = rings.last {
            for i in 0..<segments { tri(SIMD3(0, y, 0), pt(r, y, i), pt(r, y, i + 1), outward: [0, -1, 0]) }
        }
    }

    mutating func sphere(radius: Float, centerOffset: Float, rings: Int, segments: Int) {
        var rs: [(Float, Float)] = []
        for i in 0...rings {
            let t = Float(i) / Float(rings) * .pi
            rs.append((max(radius * sin(t), 0.00001), radius * cos(t) + centerOffset))
        }
        lathe(rs, segments: segments, capTop: false, capBottom: false)
    }

    mutating func capsule(radius r: Float, height h: Float) {
        let c = h / 2 - r
        var rs: [(Float, Float)] = []
        let half = 4
        for i in 0...half {
            let t = Float(i) / Float(half) * (.pi / 2)
            rs.append((max(r * sin(t), 0.00001), r * cos(t) + c))
        }
        for i in half...(half * 2) {
            let t = Float(i) / Float(half) * (.pi / 2)
            rs.append((max(r * sin(t), 0.00001), r * cos(t) - c))
        }
        lathe(rs, segments: 12, capTop: false, capBottom: false)
    }
}
