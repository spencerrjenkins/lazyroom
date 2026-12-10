import Metal
import simd

/// Matches `struct FrameU` in the shader.
struct FrameUniforms {
    var viewProj: M4
    var sunVP: M4 = .identity
    var lightDir: SIMD4<Float>
    var sky: SIMD4<Float>
    var ground: SIMD4<Float>
    var sun: SIMD4<Float>
    var camRight: SIMD4<Float>
    var camUp: SIMD4<Float>
    var camForward: SIMD4<Float> = .zero
    var eye: SIMD4<Float> = .zero
    var fog: SIMD4<Float> = .zero
    var params: SIMD4<Float> = .zero
    var proj: SIMD4<Float> = .zero
}

/// Matches `struct PointLight`.
struct PointLight {
    var posR: SIMD4<Float>
    var color: SIMD4<Float>
    init(_ p: SIMD3<Float>, _ c: SIMD3<Float>, radius: Float, power: Float = 0.6) {
        posR = SIMD4(p, radius); color = SIMD4(c * power, 0)
    }
    static let most = 16
}

/// Matches `struct DroneIn`.
struct DroneIn {
    var posYaw: SIMD4<Float>
    var colorTilt: SIMD4<Float>
    var misc: SIMD4<Float>
    static let spheres = 3, cubes = 6, cylinders = 4
    static let parts = spheres + cubes + cylinders
}

/// One core's share of what moves this frame.
struct SceneSection {
    var world = InstanceBuckets()        // seen, and casts a shadow
    var hands = InstanceBuckets()        // held in front of the camera: seen, no shadow
    var unseen = InstanceBuckets()       // only its shadow shows (yourself, in first person)
    var blobs: [Blob] = []
    var emitters = EmitterBuckets()
}

/// Everything needed to draw one picture, copied out of the game. Once it's built the game can move
/// on while another core turns it into GPU commands.
struct FrameScene {
    struct Batch { var mesh: Int; var offset: Int; var count: Int }
    struct Label { var tex: LabelTexture; var at: SIMD3<Float>; var dist: Float }

    var uniforms: FrameUniforms
    var effects = 0
    var msaa = true
    var dof: Float = 0
    var focus: Float = 5
    var firstPerson = false
    var sky = false
    var labelsHidden = false             // name tags don't show through walls here
    var scale: Float = 1                 // picture pixels per window pixel
    var particleTime: Float = 0

    var still: MTLBuffer?
    var stillBatches: [Batch] = []
    var stillKey = 0
    var moving: MTLBuffer
    var world: [Batch] = []
    var hands: [Batch] = []
    var unseen: [Batch] = []
    var drones = (offset: 0, count: 0, spin: Float(0))
    var blobs = (offset: 0, count: 0)
    var particles: [(type: ParticleType, offset: Int, count: Int)] = []
    var lights: [PointLight] = []
    var labels: [Label] = []
    var shadowSize = 2048

    /// Anything that needs the picture in a texture first, instead of going straight to the screen.
    var usesPost: Bool { Self.usesPost(effects: effects, dof: dof) }
    static func usesPost(effects: Int, dof: Float) -> Bool { effects > 0 || dof > 0.001 }
}

/// Finds the most pixels this GPU can draw without missing a frame, and keeps looking: rooms fill up,
/// windows get bigger, laptops get hot.
final class ResolutionGovernor: @unchecked Sendable {
    private struct State { var scale: Float = 1; var load: Double = 0; var frames = 0 }
    private let state = Locked(State())

    var scale: Float { state.with { $0.scale } }

    /// Called for every finished frame with the time the GPU spent on it.
    func finished(gpu: Double, frame: Double, auto: Bool, nativePixels: Float) {
        guard auto, gpu > 0, gpu < 1, frame > 0 else { return }
        let heat = ProcessInfo.processInfo.thermalState
        let hot = heat == .serious || heat == .critical
        // Use most of every frame, but leave a little for the rest of the Mac to draw with.
        let budget = frame * (hot ? 0.5 : 0.8)
        let top = min(hot ? 1 : 2, max(0.5, (Self.mostPixels / max(nativePixels, 1)).squareRoot()))
        state.with { s in
            let load = gpu / budget
            s.load = s.frames == 0 ? load : s.load * 0.85 + load * 0.15
            s.frames += 1
            guard s.frames >= (s.load > 1.15 ? 6 : 20) || s.scale > top else { return }
            var want = s.scale
            if s.load > 1.02 { want *= Float(max(0.7, 0.96 / s.load.squareRoot())) }
            else if s.load < 0.72 { want *= Float(min(1.2, (0.88 / max(s.load, 0.05)).squareRoot())) }
            want = (min(max(want, 0.5), top) * 20).rounded(.down) / 20
            if want != s.scale { s.scale = want; s.frames = 0; s.load = 0 }
        }
    }

    static let mostPixels: Float = 9_000_000      // beyond this it's only memory traffic
}
