import simd

extension simd_float4x4 {
    static let identity = matrix_identity_float4x4

    static func translation(_ t: SIMD3<Float>) -> simd_float4x4 {
        var m = matrix_identity_float4x4
        m.columns.3 = SIMD4(t, 1)
        return m
    }

    static func scale(_ s: SIMD3<Float>) -> simd_float4x4 {
        simd_float4x4(diagonal: SIMD4(s, 1))
    }

    static func rotationY(_ a: Float) -> simd_float4x4 {
        let c = cos(a), s = sin(a)
        return simd_float4x4(columns: (SIMD4(c, 0, -s, 0), SIMD4(0, 1, 0, 0), SIMD4(s, 0, c, 0), SIMD4(0, 0, 0, 1)))
    }

    static func rotationX(_ a: Float) -> simd_float4x4 {
        let c = cos(a), s = sin(a)
        return simd_float4x4(columns: (SIMD4(1, 0, 0, 0), SIMD4(0, c, s, 0), SIMD4(0, -s, c, 0), SIMD4(0, 0, 0, 1)))
    }

    static func rotationZ(_ a: Float) -> simd_float4x4 {
        let c = cos(a), s = sin(a)
        return simd_float4x4(columns: (SIMD4(c, s, 0, 0), SIMD4(-s, c, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(0, 0, 0, 1)))
    }

    /// Right-handed perspective projection with Metal's 0...1 depth range.
    static func perspective(fovY: Float, aspect: Float, near: Float, far: Float) -> simd_float4x4 {
        let ys = 1 / tan(fovY / 2)
        let xs = ys / aspect
        let zs = far / (near - far)
        return simd_float4x4(columns: (SIMD4(xs, 0, 0, 0), SIMD4(0, ys, 0, 0), SIMD4(0, 0, zs, -1), SIMD4(0, 0, zs * near, 0)))
    }

    static func lookAt(eye: SIMD3<Float>, center: SIMD3<Float>, up: SIMD3<Float>) -> simd_float4x4 {
        let f = simd_normalize(center - eye)
        let s = simd_normalize(simd_cross(f, up))
        let u = simd_cross(s, f)
        return simd_float4x4(columns: (
            SIMD4(s.x, u.x, -f.x, 0),
            SIMD4(s.y, u.y, -f.y, 0),
            SIMD4(s.z, u.z, -f.z, 0),
            SIMD4(-simd_dot(s, eye), -simd_dot(u, eye), simd_dot(f, eye), 1)
        ))
    }
}

typealias M4 = simd_float4x4

@inline(__always) func T(_ x: Float, _ y: Float, _ z: Float) -> M4 { .translation(SIMD3(x, y, z)) }
@inline(__always) func T(_ v: SIMD3<Float>) -> M4 { .translation(v) }
@inline(__always) func S(_ x: Float, _ y: Float, _ z: Float) -> M4 { .scale(SIMD3(x, y, z)) }
@inline(__always) func S(_ v: SIMD3<Float>) -> M4 { .scale(v) }
@inline(__always) func S(_ u: Float) -> M4 { .scale(SIMD3(u, u, u)) }

func lerpAngle(_ a: Float, _ b: Float, _ t: Float) -> Float {
    var d = (b - a).truncatingRemainder(dividingBy: 2 * .pi)
    if d > .pi { d -= 2 * .pi } else if d < -.pi { d += 2 * .pi }
    return wrapAngle(a + d * t)   // stays in -π...π however many times someone spins around
}

/// Wraps an angle into -π...π.
func wrapAngle(_ a: Float) -> Float {
    var r = a.truncatingRemainder(dividingBy: 2 * .pi)
    if r > .pi { r -= 2 * .pi } else if r < -.pi { r += 2 * .pi }
    return r
}

func angleDiff(_ a: Float, _ b: Float) -> Float {
    var d = (b - a).truncatingRemainder(dividingBy: 2 * .pi)
    if d > .pi { d -= 2 * .pi } else if d < -.pi { d += 2 * .pi }
    return abs(d)
}

/// Ray vs axis-aligned box (slab test). Returns entry distance.
func rayAABB(origin o: SIMD3<Float>, dir d: SIMD3<Float>, lo: SIMD3<Float>, hi: SIMD3<Float>) -> Float? {
    let inv = 1 / d
    let t0 = (lo - o) * inv, t1 = (hi - o) * inv
    let tmin = simd_min(t0, t1), tmax = simd_max(t0, t1)
    let enter = max(max(tmin.x, tmin.y), tmin.z)
    let exit = min(min(tmax.x, tmax.y), tmax.z)
    guard exit >= max(enter, 0) else { return nil }
    return max(enter, 0)
}
