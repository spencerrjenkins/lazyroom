import MetalKit
import QuartzCore
import simd

/// The Metal renderer. Where the work goes:
///  - the main thread runs the game and copies what moves into a `FrameScene`, with the copying and
///    the matrices spread over every core (see `buildScene`);
///  - a render thread turns that into GPU commands while the main thread starts on the next frame;
///  - the GPU decides what's in view (compute, indirect draws), builds drone swarms, animates every
///    particle, and does light, shadow, ambient occlusion, bloom, depth of field and scaling;
///  - the resolution follows what this GPU can do in one frame (`ResolutionGovernor`).
/// It still draws only when something changes (see GameView.wake/sleep): a still room costs nothing.
/// With effects and depth of field off, everything goes to the screen in one pass through on-chip
/// tile memory, which is about as little work as drawing a room can be.
final class Renderer: NSObject, MTKViewDelegate {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let labels: LabelFactory
    weak var game: GameState?
    weak var view: GameView?
    let governor = ResolutionGovernor()

    private struct PipeKey: Hashable { var samples: Int; var fx: Int; var direct: Bool }
    private struct Pipes { let lit, blob, label, sky, particleAlpha, particleAdd: MTLRenderPipelineState }
    private let library: MTLLibrary
    private var pipes: [PipeKey: Pipes] = [:]
    private var casterPipe: MTLRenderPipelineState!
    private var finalPipe: MTLRenderPipelineState!
    private var overlayLabels: [Bool: MTLRenderPipelineState] = [:]
    private var kernels: [String: MTLComputePipelineState] = [:]
    private let depthWrite: MTLDepthStencilState
    private let depthTest: MTLDepthStencilState
    private let depthOff: MTLDepthStencilState

    private let meshBuffer: MTLBuffer
    private let ranges: [MeshRange]
    private let radii: [Float]

    // ---- Main thread only.
    private var staticBuffer: MTLBuffer?
    private var staticBatches: [FrameScene.Batch] = []
    private var staticKey = -1
    private var staticEmitters = EmitterBuckets()
    private var staticLights: [PointLight] = []
    private static let inflightCount = 3
    private var ring: [MTLBuffer] = []
    private var ringIndex = 0
    private let inflight = DispatchSemaphore(value: Renderer.inflightCount)

    // ---- Render thread only.
    private let renderQueue = DispatchQueue(label: "lazyroom.render", qos: .userInteractive)
    private var tex: [String: MTLTexture] = [:]
    private var visible: MTLBuffer?
    private var droneParts: MTLBuffer?
    private var args: [MTLBuffer] = []
    private var argsIndex = 0
    private var stillShadowKey: (Int, Int) = (-1, 0)
    private var identity: MTLBuffer?

    var lastTime: CFTimeInterval = 0
    static let debug = ProcessInfo.processInfo.environment["LAZYROOM_DEBUG"] == "1"   // read once, not every frame
    /// Particle time wraps here. Long (10 h) so the one-frame hiccup at the wrap is rare, short
    /// enough that 32-bit floats on the GPU keep millisecond precision.
    static let particleClockPeriod: Double = 36_000
    private var fpsFrames = 0
    private var fpsStart: CFTimeInterval = 0

    /// What the last frames cost, for the FPS counter and `--bench`.
    struct Stats { var build = 0.0, encode = 0.0, gpu = 0.0, scale: Float = 1 }
    let stats = Locked(Stats())

    init?(device: MTLDevice) {
        self.device = device
        guard let q = device.makeCommandQueue() else { return nil }
        queue = q
        labels = LabelFactory(device: device)
        do {
            library = try device.makeLibrary(source: kShaderSource, options: nil)
        } catch {
            NSLog("LazyRoom shader compile failed: \(error)")
            return nil
        }
        func ds(_ cmp: MTLCompareFunction, _ write: Bool) -> MTLDepthStencilState {
            let d = MTLDepthStencilDescriptor()
            d.depthCompareFunction = cmp
            d.isDepthWriteEnabled = write
            return device.makeDepthStencilState(descriptor: d)!
        }
        depthWrite = ds(.less, true)
        depthTest = ds(.lessEqual, false)
        depthOff = ds(.always, false)

        let mb = MeshBuilder.build()
        ranges = mb.ranges
        radii = mb.ranges.map { r in mb.vertices[r.start..<(r.start + r.count)].map { simd_length($0.p) }.max() ?? 1 }
        meshBuffer = mb.vertices.withUnsafeBytes {
            device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)!
        }
        for _ in 0..<Renderer.inflightCount {
            ring.append(device.makeBuffer(length: 256 * 1024, options: [.storageModeShared, .cpuCacheModeWriteCombined])!)
            args.append(device.makeBuffer(length: 4096, options: .storageModeShared)!)
        }
        super.init()
        do { try makeSharedPipelines() } catch {
            NSLog("LazyRoom pipeline setup failed: \(error)")
            return nil
        }
    }

    // MARK: Pipelines

    private func makeSharedPipelines() throws {
        // Different pipelines compile at the same time: it's the slowest part of starting up.
        let names = ["cull_cs", "drone_build_cs", "ao_cs", "ao_blur_cs", "bloom_first_cs", "bloom_down_cs", "bloom_up_cs", "dof_pre_cs", "dof_cs"]
        let made = Par.map(names.count) { i in self.library.makeFunction(name: names[i]).flatMap { try? self.device.makeComputePipelineState(function: $0) } }
        for (n, p) in zip(names, made) {
            guard let p else { throw NSError(domain: "LazyRoom", code: 1, userInfo: [NSLocalizedDescriptionKey: "no kernel \(n)"]) }
            kernels[n] = p
        }
        let c = MTLRenderPipelineDescriptor()
        c.vertexFunction = library.makeFunction(name: "caster_vs")
        c.depthAttachmentPixelFormat = .depth16Unorm
        casterPipe = try device.makeRenderPipelineState(descriptor: c)
        let f = MTLRenderPipelineDescriptor()
        f.vertexFunction = library.makeFunction(name: "final_vs")
        f.fragmentFunction = library.makeFunction(name: "final_fs")
        f.colorAttachments[0].pixelFormat = .bgra8Unorm
        finalPipe = try device.makeRenderPipelineState(descriptor: f)
        for hidden in [false, true] {
            let l = MTLRenderPipelineDescriptor()
            l.vertexFunction = library.makeFunction(name: "label_vs")
            l.fragmentFunction = try function("label_fs", fx: 0, occluded: hidden)
            l.colorAttachments[0].pixelFormat = .bgra8Unorm
            Self.blend(l.colorAttachments[0], 2)
            overlayLabels[hidden] = try device.makeRenderPipelineState(descriptor: l)
        }
    }

    private func function(_ name: String, fx: Int, occluded: Bool = false) throws -> MTLFunction {
        let v = MTLFunctionConstantValues()
        var f = Int32(fx), o = occluded
        v.setConstantValue(&f, type: .int, index: 0)
        v.setConstantValue(&o, type: .bool, index: 1)
        return try library.makeFunction(name: name, constantValues: v)
    }

    /// 1 = alpha, 2 = premultiplied "over", 3 = additive (sparks, flames).
    private static func blend(_ c: MTLRenderPipelineColorAttachmentDescriptor, _ kind: Int) {
        guard kind > 0 else { return }
        c.isBlendingEnabled = true
        c.rgbBlendOperation = .add
        c.alphaBlendOperation = .add
        c.sourceRGBBlendFactor = kind == 1 ? .sourceAlpha : .one
        c.sourceAlphaBlendFactor = .one
        c.destinationRGBBlendFactor = kind == 3 ? .one : .oneMinusSourceAlpha
        c.destinationAlphaBlendFactor = kind == 3 ? .one : .oneMinusSourceAlpha
    }

    private func pipelines(_ key: PipeKey) -> Pipes {
        if let p = pipes[key] { return p }
        let specs: [(String, String, Int)] = [("lit_vs", "lit_fs", 0), ("shadow_vs", "shadow_fs", 1), ("label_vs", "label_fs", 2),
                                              ("sky_vs", "sky_fs", 0), ("particle_vs", "particle_fs", 2), ("particle_vs", "particle_fs", 3)]
        let made = Par.map(specs.count) { i -> MTLRenderPipelineState in
            let (vs, fs, blend) = specs[i]
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = try! self.function(vs, fx: key.fx)
            d.fragmentFunction = try! self.function(fs, fx: key.fx)
            d.rasterSampleCount = key.samples
            d.depthAttachmentPixelFormat = .depth32Float
            let c = d.colorAttachments[0]!
            c.pixelFormat = key.direct ? .bgra8Unorm : .rgba16Float
            Self.blend(c, blend)
            // The picture's alpha says how much each spot glows; see-through things leave it alone.
            if !key.direct, blend > 0 { c.writeMask = [.red, .green, .blue] }
            return try! self.device.makeRenderPipelineState(descriptor: d)
        }
        let p = Pipes(lit: made[0], blob: made[1], label: made[2], sky: made[3], particleAlpha: made[4], particleAdd: made[5])
        pipes[key] = p
        return p
    }

    // MARK: MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        self.view?.wake()
    }

    func draw(in view: MTKView) {
        guard let game, let layer = view.layer as? CAMetalLayer else { return }
        let now = CACurrentMediaTime()
        if lastTime == 0 { fpsFrames = 0; fpsStart = now }   // just woke: don't count the idle time
        let dt = lastTime == 0 ? 1.0 / 60 : now - lastTime
        let before = lastTime
        lastTime = now
        let size = view.drawableSize
        game.aspect = Float(size.width / max(size.height, 1))
        let animating = game.update(dt: dt, now: now)
        game.framesDrawn += 1

        guard size.width >= 1, size.height >= 1 else { return }
        inflight.wait()
        let scale = game.settings.renderScale == 0 ? governor.scale : game.settings.renderScale
        let scene = buildScene(game, now: now, scale: scale)
        let auto = game.settings.renderScale == 0
        let frame = 1 / Double(max(self.view?.currentLinkFPS ?? 60, 30))
        renderQueue.async { [self] in
            autoreleasepool {
                // Waiting for the screen to hand back a buffer happens here, not on the main thread.
                guard let drawable = layer.nextDrawable(), let cb = queue.makeCommandBuffer() else { inflight.signal(); return }
                let native = Float(drawable.texture.width * drawable.texture.height)
                let sem = inflight, gov = governor, st = stats
                cb.addCompletedHandler { c in
                    sem.signal()
                    let t = c.gpuEndTime - c.gpuStartTime
                    gov.finished(gpu: t, frame: frame, auto: auto && scene.usesPost, nativePixels: native)
                    st.with { $0.gpu = t; $0.scale = scene.scale }
                }
                encode(scene, cb, target: drawable.texture)
                cb.present(drawable)
                cb.commit()
            }
        }

        if game.settings.showFPS || Renderer.debug {
            fpsFrames += 1
            if now - fpsStart >= 1 {
                let fps = Int(Double(fpsFrames) / (now - fpsStart) + 0.5)
                if game.fps != fps { game.fps = fps }
                let s = stats.with { $0 }
                let note = String(format: "%.0f%% · GPU %.1f ms", s.scale * 100, s.gpu * 1000)
                if game.gpuNote != note { game.gpuNote = note }
                fpsFrames = 0
                fpsStart = now
            }
        }
        if Renderer.debug, Int(now * 2) != Int(before * 2) {
            let s = stats.with { $0 }
            NSLog("DEBUG animating=\(animating) ambient=\(game.hasAmbientEffects) linkFPS=\(self.view?.currentLinkFPS ?? -1) measured=\(game.fps) scale=\(s.scale) gpu=\(s.gpu * 1000) build=\(s.build * 1000) encode=\(s.encode * 1000)")
        }
        // Real motion gets the full rate. Effects (fog, fire...) do too on ultra, and 30 fps otherwise.
        if animating || (game.settings.effects == 2 && game.hasAmbientEffects) {
            self.view?.setFrameRate(fast: true)
        } else if game.hasAmbientEffects {
            self.view?.setFrameRate(fast: false)
        } else {
            self.view?.sleep()
        }
    }

    // MARK: Building the scene (main thread, helped by every core)

    private func rebuildStatic(_ game: GameState) {
        staticKey = game.roomRevision
        var buckets = InstanceBuckets()
        staticEmitters.clear()   // also when there's no room (no fog floating in the void)
        staticLights.removeAll()
        if let room = game.currentRoom {
            let hidden = game.consumedPickups[room.id] ?? []
            SceneBuilder.buildRoom(room, selected: game.editMode ? game.selectedItemID : nil, ceiling: game.firstPerson || game.poolAiming != nil, hidden: hidden, into: &buckets)
            SceneBuilder.roomEffects(room, hidden: hidden, into: &staticEmitters)
            staticLights = SceneBuilder.roomLights(room)
        }
        let total = buckets.total
        staticBatches.removeAll(keepingCapacity: true)
        guard total > 0 else { staticBuffer = nil; return }
        // A fresh buffer each rebuild: frames still in flight keep the old one alive.
        guard let buf = device.makeBuffer(length: total * MemoryLayout<InstanceData>.stride, options: [.storageModeShared, .cpuCacheModeWriteCombined]) else { return }
        var off = 0
        staticBatches = Self.copy([buckets], into: buf, at: &off)
        staticBuffer = buf
    }

    /// Lays the sections' instances out in a buffer, grouped by mesh, copying on several cores.
    private static func copy(_ parts: [InstanceBuckets], into buf: MTLBuffer, at off: inout Int) -> [FrameScene.Batch] {
        let stride = MemoryLayout<InstanceData>.stride
        var out: [FrameScene.Batch] = []
        var jobs: [(part: Int, mesh: Int, to: Int)] = []
        for mesh in MeshKind.allCases.indices {
            let start = off
            for (i, p) in parts.enumerated() where !p.lists[mesh].isEmpty {
                jobs.append((i, mesh, off))
                off += p.lists[mesh].count * stride
            }
            if off > start { out.append(.init(mesh: mesh, offset: start, count: (off - start) / stride)) }
        }
        let base = UnsafeSendableBox(buf.contents())
        Par.chunks(jobs.count, grain: 4) { _, r in
            for j in r {
                parts[jobs[j].part].lists[jobs[j].mesh].withUnsafeBytes { (base.value + jobs[j].to).copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
            }
        }
        return out
    }

    private func buildScene(_ game: GameState, now: Double, scale: Float) -> FrameScene {
        let t0 = CACurrentMediaTime()
        if game.roomRevision != staticKey { rebuildStatic(game) }
        let eye = game.eye
        let hideSelf = game.firstPerson || game.poolAiming != nil
        let fx = game.settings.effects
        let room = game.currentRoom
        let match = game.laserHere?.match
        let armed = match.map { $0.phase == .countdown || $0.phase == .running } ?? false

        var heldBy: [UInt32: PropState] = [:]
        var loose: [PropState] = []
        for st in game.propStates.values {
            if st.holder != 0, game.avatars[st.holder] != nil { heldBy[st.holder] = st } else { loose.append(st) }
        }
        let people = Array(game.avatars.values)
        let blocks = game.parkourBlocksInView(now)
        let selectedProp = game.editMode ? game.selectedPropID : nil
        let epoch = game.epoch, myID = game.myID
        let looks: [LaserLook?] = people.map { a in
            guard armed, let p = match?.player(a.id), let i = game.laserHere else { return nil }
            return LaserLook(color: game.laserColor(a.id), down: i.down(p, raceClock()) > 0)
        }
        let ghosts = people.map { game.isGhost($0.id) }

        // People, toys, parkour blocks and the rest: split into jobs, one list of shapes each.
        let peopleJobs = Par.chunkCount(people.count, grain: 4), toyJobs = Par.chunkCount(loose.count, grain: 40), blockJobs = Par.chunkCount(blocks.count, grain: 80)
        let jobs = peopleJobs + toyJobs + blockJobs
        func range(_ k: Int, _ n: Int, _ count: Int) -> Range<Int> { (n * k / count)..<(n * (k + 1) / count) }
        let busy = people.count + loose.count / 8 + blocks.count / 16 > 6
        var sections = Par.map(jobs, grain: busy ? 1 : jobs) { j -> SceneSection in
            var s = SceneSection()
            if j < peopleJobs {
                for i in range(j, people.count, peopleJobs) {
                    let a = people[i]
                    let floor: Float? = room?.parkour == nil ? 0 : ParkourRender.floor(under: a.pos, blocks)
                    if hideSelf && a.id == myID {
                        // You can't see yourself, but your shadow can.
                        if fx > 0 {
                            var none: [Blob] = [], sparks = EmitterBuckets()
                            SceneBuilder.appendAvatar(a, now: now, held: heldBy[a.id], laser: looks[i], floor: nil, into: &s.unseen, shadows: &none, emitters: &sparks)
                        }
                        if let floor, room?.parkour != nil { s.blobs.append(Blob(a.pos.x, a.pos.z, 0.34, 0.5, y: floor + 0.012)) }   // where you'll land
                        continue
                    }
                    SceneBuilder.appendAvatar(a, now: now, held: heldBy[a.id], ghost: ghosts[i], laser: looks[i], floor: floor,
                                              into: &s.world, shadows: &s.blobs, emitters: &s.emitters)
                }
            } else if j < peopleJobs + toyJobs {
                for i in range(j - peopleJobs, loose.count, toyJobs) {
                    let st = loose[i]
                    PropRender.appendFree(st, now: now, highlighted: selectedProp == st.id, into: &s.world, emitters: &s.emitters)
                    let r = st.kind.phys.radius
                    s.blobs.append(Blob(st.pos.x, st.pos.z, max(r, 0.08) * 1.3, 0.3 * max(0, 1 - st.pos.y / 3)))
                }
            } else {
                for i in range(j - peopleJobs - toyJobs, blocks.count, blockJobs) { ParkourRender.append(blocks[i], now: now, into: &s.world) }
            }
            return s
        }

        // The odds and ends.
        var last = SceneSection()
        last.emitters.append(staticEmitters)
        for b in game.bursts {
            let start = Float((b.start - epoch).truncatingRemainder(dividingBy: Renderer.particleClockPeriod))
            last.emitters.add(.burst, at: b.pos, color: b.color.v3, seed: UInt32(truncatingIfNeeded: Int(b.start * 997)) & 0xFFFFF,
                              misc: SIMD4(start, 0, 0, 0))
        }
        FeatureRender.append(game, now: now, into: &last.world, shadows: &last.blobs, emitters: &last.emitters)
        var lights = staticLights
        LaserRender.append(game, now: now, into: &last, lights: &lights)
        if hideSelf, game.poolAiming == nil {
            if let i = people.firstIndex(where: { $0.id == myID }), let look = looks[i] {
                LaserRender.viewModel(game, look, into: &last.hands)
            } else if let mine = heldBy[myID] {
                PropRender.appendViewModel(mine, eye: eye, right: game.camRight, up: game.camUp, forward: game.camForward, into: &last.hands, emitters: &last.emitters)
            }
        }
        for st in game.propStates.values where st.kind == .sparkler && st.on { lights.append(PointLight(st.pos + SIMD3(0, 0.3, 0), [1, 0.85, 0.5], radius: 2.5)) }

        // Drones: where they are. The GPU makes the rest.
        let swarm = Array(game.drones.values)
        let owners = game.peers
        let drones = Par.map(swarm.count, grain: 250) { i -> DroneIn in
            let d = swarm[i]
            let c = owners[d.owner]?.profile.bodyColor ?? PropKind.droneLauncher.defaultColor
            return DroneIn(posYaw: SIMD4(d.pos, d.yaw), colorTilt: SIMD4(c.v3, d.tilt), misc: SIMD4(Float(d.id % 7), 0, 0, 0))
        }
        last.blobs += swarm.map { Blob($0.pos.x, $0.pos.z, 0.34, 0.3 * max(0, 1 - $0.pos.y / 3.2)) }

        let labelDraws = collectLabels(game, now: now, blobs: &last.blobs)
        sections.append(last)
        if fx > 0 {   // real shadows do most of this job now
            for i in sections.indices { for k in sections[i].blobs.indices { sections[i].blobs[k].a.w *= room?.parkour != nil ? 0.8 : 0.45 } }
        }

        // One buffer for all of it.
        let emitterStride = MemoryLayout<EmitterData>.stride, blobStride = MemoryLayout<Blob>.stride
        var needed = drones.count * MemoryLayout<DroneIn>.stride
        for s in sections {
            needed += (s.world.total + s.hands.total + s.unseen.total) * MemoryLayout<InstanceData>.stride + s.blobs.count * blobStride
            needed += s.emitters.lists.reduce(0) { $0 + $1.count } * emitterStride
        }
        ringIndex = (ringIndex + 1) % Renderer.inflightCount
        if ring[ringIndex].length < needed {
            ring[ringIndex] = device.makeBuffer(length: needed * 2, options: [.storageModeShared, .cpuCacheModeWriteCombined])!
        }
        let buf = ring[ringIndex]
        var scene = FrameScene(uniforms: game.frameUniforms(), moving: buf)
        var off = 0
        scene.world = Self.copy(sections.map(\.world), into: buf, at: &off)
        scene.hands = Self.copy(sections.map(\.hands), into: buf, at: &off)
        scene.unseen = Self.copy(sections.map(\.unseen), into: buf, at: &off)
        func put<T>(_ a: [T]) {
            a.withUnsafeBytes { if let p = $0.baseAddress, $0.count > 0 { (buf.contents() + off).copyMemory(from: p, byteCount: $0.count); off += $0.count } }
        }
        scene.drones = (off, drones.count, Float((now * 47).truncatingRemainder(dividingBy: 2 * .pi * 100)))
        put(drones)
        let blobAt = off
        for s in sections { put(s.blobs) }
        scene.blobs = (blobAt, (off - blobAt) / blobStride)
        for type in ParticleType.allCases {
            let start = off
            for s in sections { put(s.emitters.lists[type.rawValue]) }
            if off > start { scene.particles.append((type, start, (off - start) / emitterStride)) }
        }

        scene.still = staticBuffer
        scene.stillBatches = staticBatches
        scene.stillKey = staticKey
        scene.effects = fx
        scene.msaa = game.settings.msaa
        scene.dof = game.settings.dofAmount
        scene.focus = game.focusDistance
        scene.firstPerson = hideSelf
        scene.labelsHidden = room?.isChallenge == true     // otherwise they'd give everyone away
        scene.labels = labelDraws
        scene.scale = scene.usesPost ? scale : 1
        scene.particleTime = Float((now - epoch).truncatingRemainder(dividingBy: Renderer.particleClockPeriod))
        // Fires light up the room, the nearest lamps win.
        for e in staticEmitters.lists[ParticleType.fire.rawValue] + last.emitters.lists[ParticleType.burst.rawValue] {
            let t = Float(now.truncatingRemainder(dividingBy: 600)), burst = e.misc.x > 0
            let age = scene.particleTime - e.misc.x
            let power = burst ? max(0, 0.9 - age * 1.8) : 0.75 + 0.12 * sin(t * 11 + e.pos.w) + 0.08 * sin(t * 23)
            if power > 0 { lights.append(PointLight(SIMD3(e.pos.x, e.pos.y + 0.4, e.pos.z), burst ? SIMD3(e.color.x, e.color.y, e.color.z) : [1, 0.55, 0.2], radius: 4.5, power: power)) }
        }
        let about = hideSelf ? eye + game.camForward * 4 : game.camTarget
        if lights.count > PointLight.most {
            lights.sort { simd_distance_squared(SIMD3($0.posR.x, $0.posR.y, $0.posR.z), about) < simd_distance_squared(SIMD3($1.posR.x, $1.posR.y, $1.posR.z), about) }
            lights.removeLast(lights.count - PointLight.most)
        }
        scene.lights = fx == 2 ? lights : []

        // The sun.
        var u = scene.uniforms
        u.camForward = SIMD4(game.camForward, 0)
        u.proj = game.projParams
        u.eye = SIMD4(eye, 0)
        if room?.parkour != nil {
            scene.sky = true
            u.fog = SIMD4(kSkyColor, 1)
            u.eye.w = 0.017
        }
        if fx > 0 {
            let dir = SIMD3(u.lightDir.x, u.lightDir.y, u.lightDir.z)
            let (vp, size, texel) = Self.sunCamera(dir, room: room, about: game.me?.pos ?? eye)
            u.sunVP = vp
            scene.shadowSize = size
            u.params = SIMD4(max(0.012, texel * 1.6), Float(size), Float(scene.lights.count), scene.particleTime)
        } else {
            u.params = SIMD4(0, 1, 0, scene.particleTime)
        }
        scene.uniforms = u
        stats.with { $0.build = CACurrentMediaTime() - t0 }
        return scene
    }

    /// An orthographic camera at the sun that just fits the room (or, on an endless course, the part around you).
    private static func sunCamera(_ dir: SIMD3<Float>, room: Room?, about: SIMD3<Float>) -> (M4, Int, Float) {
        let view = M4.lookAt(eye: dir * 60, center: .zero, up: SIMD3(0, 0, 1))
        var lo = SIMD3<Float>(repeating: .infinity), hi = -lo
        var size = 4096
        func add(_ p: SIMD3<Float>) { let q = view.transformPoint(p); lo = simd_min(lo, q); hi = simd_max(hi, q) }
        if let room, room.parkour == nil {
            for x in [-room.width / 2, room.width / 2] { for z in [-room.depth / 2, room.depth / 2] { for y in [Float(0), kWallHeight + 0.8] { add(SIMD3(x, y, z)) } } }
            if max(room.width, room.depth) < 14 { size = 2048 }
        } else {
            // Steps of whole texels, or shadow edges would crawl as you run.
            let r: Float = 21
            var c = view.transformPoint(about + SIMD3(0, 0, -10))
            let step = 2 * r / Float(size)
            c.x = (c.x / step).rounded() * step; c.y = (c.y / step).rounded() * step
            lo = c - SIMD3(r, r, 45); hi = c + SIMD3(r, r, 45)
        }
        let w = hi - lo
        let ortho = M4(columns: (SIMD4(2 / w.x, 0, 0, 0), SIMD4(0, 2 / w.y, 0, 0), SIMD4(0, 0, -1 / w.z, 0),
                                 SIMD4(-(hi.x + lo.x) / w.x, -(hi.y + lo.y) / w.y, hi.z / w.z, 1)))
        return (ortho * view, size, max(w.x, w.y) / Float(size))
    }

    private func collectLabels(_ game: GameState, now: Double, blobs: inout [Blob]) -> [FrameScene.Label] {
        var out: [FrameScene.Label] = []
        let eye = game.eye
        func add(_ t: LabelTexture, _ c: SIMD3<Float>, _ nearer: Float = 0) { out.append(.init(tex: t, at: c, dist: simd_distance_squared(c, eye) - nearer)) }
        for cat in game.cats.values {
            guard let prof = game.avatars[cat.owner]?.profile.cat else { continue }
            if simd_distance_squared(cat.pos, eye) < 36 {
                if prof.name != cat.nameKey { cat.nameKey = prof.name; cat.nameLabel = labels.nameTag(name: prof.name, emoji: "🐈", status: "", isMe: false) }
                if let n = cat.nameLabel { add(n, SIMD3(cat.pos.x, cat.pos.y + 0.62 * prof.size * kCatScale, cat.pos.z)) }
            }
            let say = cat.bubbleText ?? ""
            if say != cat.bubbleKey { cat.bubbleKey = say; cat.bubbleLabel = say.isEmpty ? nil : labels.bubble(say) }
            if let b = cat.bubbleLabel, !say.isEmpty { add(b, SIMD3(cat.pos.x, cat.pos.y + 0.85 * prof.size * kCatScale, cat.pos.z), 0.001) }
        }
        for l in game.lurkers.values {
            guard let tex = labels.lurkerFace(l.face) else { continue }
            let t = Float(now.truncatingRemainder(dividingBy: 1000))
            // Labels stand on their bottom edge: this is the floor, plus a little hover.
            add(tex, l.pos + SIMD3(0, 0.06 + 0.03 * sin(t * 9 + Float(l.id)), 0))
            blobs.append(Blob(l.pos.x, l.pos.z, 0.9, 0.5))
        }
        let hideSelf = game.firstPerson || game.poolAiming != nil
        for a in game.avatars.values {
            if hideSelf && a.id == game.myID { continue }
            refreshLabels(a, isMe: a.id == game.myID)
            var y: Float = a.pos.y + 1.98 - 0.72 * a.crouchAmount
            if a.profile.hat == .topHat || a.profile.hat == .party { y += 0.08 }
            if let n = a.nameLabel { add(n, SIMD3(a.pos.x, y, a.pos.z)); y += n.size.y + 0.04 }
            if let b = a.bubbleLabel, a.bubbleText != nil { add(b, SIMD3(a.pos.x, y, a.pos.z), 0.001) }
        }
        out.sort { $0.dist > $1.dist }
        return out
    }

    private func refreshLabels(_ a: AvatarState, isMe: Bool) {
        let p = a.profile
        let key = "\(p.name)|\(p.statusEmoji)|\(p.statusText)|\(isMe)"
        if key != a.nameKey {
            a.nameKey = key
            a.nameLabel = labels.nameTag(name: p.name, emoji: p.statusEmoji, status: p.statusText, isMe: isMe)
        }
        let bk = a.bubbleText ?? ""
        if bk != a.bubbleKey {
            a.bubbleKey = bk
            a.bubbleLabel = bk.isEmpty ? nil : labels.bubble(bk)
        }
    }

    // MARK: Textures (render thread)

    private func texture(_ name: String, _ w: Int, _ h: Int, _ format: MTLPixelFormat, samples: Int = 1, memoryless: Bool = false, write: Bool = false) -> MTLTexture {
        let w = max(1, w), h = max(1, h)
        if let t = tex[name], t.width == w, t.height == h, t.pixelFormat == format, t.sampleCount == samples, (t.storageMode == .memoryless) == memoryless { return t }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
        d.usage = memoryless ? .renderTarget : write ? [.shaderRead, .shaderWrite] : [.renderTarget, .shaderRead]
        d.storageMode = memoryless ? .memoryless : .private
        if samples > 1 { d.textureType = .type2DMultisample; d.sampleCount = samples }
        let t = device.makeTexture(descriptor: d)!
        t.label = name
        tex[name] = t
        return t
    }

    private func grow(_ b: inout MTLBuffer?, bytes: Int) -> MTLBuffer {
        if let b, b.length >= bytes { return b }
        let n = device.makeBuffer(length: max(bytes * 3 / 2, 64 * 1024), options: .storageModePrivate)!
        b = n
        return n
    }

    // MARK: Encoding (render thread)

    private struct Draw { var buffer: MTLBuffer; var offset: Int; var mesh: Int; var count: Int; var args = 0; var visible = 0 }

    private func encode(_ s: FrameScene, _ cb: MTLCommandBuffer, target: MTLTexture) {
        let t0 = CACurrentMediaTime()
        var u = s.uniforms
        let uBytes = MemoryLayout<FrameUniforms>.stride, iBytes = MemoryLayout<InstanceData>.stride

        // New label textures get mipmaps so they stay crisp when far away.
        let fresh = s.labels.filter { !$0.tex.mipsReady }
        if !fresh.isEmpty, let blit = cb.makeBlitCommandEncoder() {
            for l in fresh where !l.tex.mipsReady {
                blit.generateMipmaps(for: l.tex.texture)
                l.tex.mipsReady = true
            }
            blit.endEncoding()
        }

        // ---- Compute: build the drones, find out what's in view.
        var droneDraws: [Draw] = []
        var draws: [Draw] = []
        if let sb = s.still { draws += s.stillBatches.map { Draw(buffer: sb, offset: $0.offset, mesh: $0.mesh, count: $0.count) } }
        draws += (s.world + s.hands).map { Draw(buffer: s.moving, offset: $0.offset, mesh: $0.mesh, count: $0.count) }
        argsIndex = (argsIndex + 1) % Renderer.inflightCount
        let argBuf = args[argsIndex]
        if let c = cb.makeComputeCommandEncoder() {
            if s.drones.count > 0 {
                let n = s.drones.count
                let parts = grow(&droneParts, bytes: n * DroneIn.parts * iBytes)
                var du = (UInt32(n), UInt32(0), UInt32(n * DroneIn.spheres), UInt32(n * (DroneIn.spheres + DroneIn.cubes)), s.drones.spin, Float(0), Float(0), Float(0))
                c.setComputePipelineState(kernels["drone_build_cs"]!)
                c.setBuffer(s.moving, offset: s.drones.offset, index: 0)
                c.setBuffer(parts, offset: 0, index: 1)
                c.setBytes(&du, length: 32, index: 2)
                run(c, "drone_build_cs", n)
                c.memoryBarrier(scope: .buffers)
                droneDraws = [Draw(buffer: parts, offset: 0, mesh: MeshKind.sphere.rawValue, count: n * DroneIn.spheres),
                              Draw(buffer: parts, offset: Int(du.2) * iBytes, mesh: MeshKind.cube.rawValue, count: n * DroneIn.cubes),
                              Draw(buffer: parts, offset: Int(du.3) * iBytes, mesh: MeshKind.cylinder.rawValue, count: n * DroneIn.cylinders)]
                draws += droneDraws
            }
            let vis = grow(&visible, bytes: draws.reduce(0) { $0 + $1.count } * 4)
            c.setComputePipelineState(kernels["cull_cs"]!)
            var cu = CullUniforms(u.viewProj, eye: u.eye, pixels: Float(target.height) * s.scale, yScale: u.proj.w)
            var at = 0
            for i in draws.indices {
                draws[i].args = i * 16
                draws[i].visible = at
                let r = ranges[draws[i].mesh]
                (argBuf.contents() + i * 16).storeBytes(of: MTLDrawPrimitivesIndirectArguments(vertexCount: UInt32(r.count), instanceCount: 0, vertexStart: UInt32(r.start), baseInstance: 0),
                                                        as: MTLDrawPrimitivesIndirectArguments.self)
                cu.radius = radii[draws[i].mesh]
                cu.count = UInt32(draws[i].count)
                c.setBuffer(draws[i].buffer, offset: draws[i].offset, index: 0)
                c.setBuffer(vis, offset: at, index: 1)
                c.setBuffer(argBuf, offset: i * 16, index: 2)
                c.setBytes(&cu, length: MemoryLayout<CullUniforms>.stride, index: 3)
                run(c, "cull_cs", draws[i].count)
                at += draws[i].count * 4
            }
            c.endEncoding()
        }

        // ---- Sun shadows. Furniture's are kept until the room changes; only what moves is redone.
        var stillMap: MTLTexture?, movingMap: MTLTexture?
        if s.effects > 0 {
            let n = s.shadowSize
            stillMap = texture("shadow.still", n, n, .depth16Unorm)
            movingMap = texture("shadow.moving", n, n, .depth16Unorm)
            if stillShadowKey != (s.stillKey, n) {
                stillShadowKey = (s.stillKey, n)
                shadowPass(cb, stillMap!, &u, (s.still.map { b in s.stillBatches.map { Draw(buffer: b, offset: $0.offset, mesh: $0.mesh, count: $0.count) } }) ?? [])
            }
            shadowPass(cb, movingMap!, &u, (s.world + s.unseen).map { Draw(buffer: s.moving, offset: $0.offset, mesh: $0.mesh, count: $0.count) } + droneDraws)
        }

        // ---- The picture.
        let post = s.usesPost
        let w = post ? max(1, Int((Float(target.width) * s.scale).rounded())) : target.width
        let h = post ? max(1, Int((Float(target.height) * s.scale).rounded())) : target.height
        let samples = s.msaa ? 4 : 1
        let p = pipelines(PipeKey(samples: samples, fx: s.effects, direct: !post))
        let format: MTLPixelFormat = post ? .rgba16Float : .bgra8Unorm
        let color = post ? texture("color", w, h, format) : target
        let depth = post ? texture("depth", w, h, .depth32Float) : nil
        let rp = MTLRenderPassDescriptor()
        let ca = rp.colorAttachments[0]!
        if samples > 1 {
            ca.texture = texture("color.ms", w, h, format, samples: samples, memoryless: true)
            ca.resolveTexture = color
            ca.storeAction = .multisampleResolve
            rp.depthAttachment.texture = texture("depth.ms", w, h, .depth32Float, samples: samples, memoryless: true)
            rp.depthAttachment.resolveTexture = depth
            rp.depthAttachment.storeAction = depth == nil ? .dontCare : .multisampleResolve
        } else {
            ca.texture = color
            ca.storeAction = .store
            rp.depthAttachment.texture = depth ?? texture("depth.direct", w, h, .depth32Float, memoryless: true)
            rp.depthAttachment.storeAction = depth == nil ? .dontCare : .store
        }
        ca.loadAction = .clear
        ca.clearColor = MTLClearColor(red: 0.12, green: 0.13, blue: 0.17, alpha: post ? 0 : 1)
        rp.depthAttachment.loadAction = .clear
        rp.depthAttachment.clearDepth = 1
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return }

        var lights = s.lights.isEmpty ? [PointLight(.zero, .zero, radius: 0)] : s.lights
        enc.setRenderPipelineState(p.lit)
        enc.setDepthStencilState(depthWrite)
        enc.setCullMode(.back)
        enc.setFrontFacing(.counterClockwise)
        enc.setVertexBytes(&u, length: uBytes, index: 2)
        enc.setFragmentBytes(&u, length: uBytes, index: 0)
        enc.setFragmentBytes(&lights, length: lights.count * MemoryLayout<PointLight>.stride, index: 1)
        enc.setFragmentTexture(stillMap, index: 0)
        enc.setFragmentTexture(movingMap, index: 1)
        enc.setVertexBuffer(meshBuffer, offset: 0, index: 0)
        if let vis = visible {
            for d in draws {
                enc.setVertexBuffer(d.buffer, offset: d.offset, index: 1)
                enc.setVertexBuffer(vis, offset: d.visible, index: 3)
                enc.drawPrimitives(type: .triangle, indirectBuffer: argBuf, indirectBufferOffset: d.args)
            }
        }
        enc.setCullMode(.none)
        if s.sky {
            enc.setRenderPipelineState(p.sky)
            enc.setDepthStencilState(depthTest)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        if s.blobs.count > 0 {
            enc.setRenderPipelineState(p.blob)
            enc.setDepthStencilState(depthTest)
            enc.setVertexBuffer(s.moving, offset: s.blobs.offset, index: 1)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: s.blobs.count)
        }

        // Particles: soft alpha effects first, then glowing additive ones on top.
        // Depth-tested against the scene but not written, so they never hide each other.
        if !s.particles.isEmpty {
            enc.setDepthStencilState(depthTest)
            var pu = (s.particleTime, UInt32(0), UInt32(0), UInt32(0))
            for additive in [false, true] {
                enc.setRenderPipelineState(additive ? p.particleAdd : p.particleAlpha)
                for (type, o, count) in s.particles where type.additive == additive {
                    // Twice the sparks and confetti when there's power to spare. (Not fog: it would just be thicker.)
                    let each = type.count * (s.effects == 2 && (additive && type != .fire || type == .confetti) ? 2 : 1)
                    pu.1 = UInt32(each)
                    pu.2 = UInt32(type.rawValue)
                    enc.setVertexBytes(&pu, length: 16, index: 3)
                    enc.setVertexBuffer(s.moving, offset: o, index: 1)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count * each)
                }
            }
        }
        if !post { drawLabels(enc, s, p.label, depthState: s.labelsHidden ? depthTest : depthOff) }
        enc.endEncoding()

        if post { finish(s, cb, &u, color: color, depth: depth!, target: target, w: w, h: h) }
        stats.with { $0.encode = CACurrentMediaTime() - t0 }
    }

    private func shadowPass(_ cb: MTLCommandBuffer, _ map: MTLTexture, _ u: inout FrameUniforms, _ draws: [Draw]) {
        let rp = MTLRenderPassDescriptor()
        rp.depthAttachment.texture = map
        rp.depthAttachment.loadAction = .clear
        rp.depthAttachment.clearDepth = 1
        rp.depthAttachment.storeAction = .store
        guard let e = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
        e.setRenderPipelineState(casterPipe)
        e.setDepthStencilState(depthWrite)
        e.setCullMode(.none)
        e.setDepthBias(1.5, slopeScale: 2, clamp: 0.02)
        e.setDepthClipMode(.clamp)
        e.setVertexBuffer(meshBuffer, offset: 0, index: 0)
        e.setVertexBytes(&u, length: MemoryLayout<FrameUniforms>.stride, index: 2)
        for d in draws where d.mesh != MeshKind.quad.rawValue {     // walls, floor and ceiling let the sun in
            e.setVertexBuffer(d.buffer, offset: d.offset, index: 1)
            e.drawPrimitives(type: .triangle, vertexStart: ranges[d.mesh].start, vertexCount: ranges[d.mesh].count, instanceCount: d.count)
        }
        e.endEncoding()
    }

    private func drawLabels(_ enc: MTLRenderCommandEncoder, _ s: FrameScene, _ pipe: MTLRenderPipelineState, depthState: MTLDepthStencilState?) {
        guard !s.labels.isEmpty else { return }
        enc.setRenderPipelineState(pipe)
        if let depthState { enc.setDepthStencilState(depthState) }
        for l in s.labels {
            var inst = (SIMD4<Float>(l.at, 1), SIMD4<Float>(l.tex.size.x, l.tex.size.y, 0, 0))
            enc.setVertexBytes(&inst, length: 32, index: 1)
            enc.setFragmentTexture(l.tex.texture, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        }
    }

    /// Occlusion, bloom, depth of field, then scaled onto the screen with the name tags on top (always
    /// at full resolution, whatever the picture is drawn at).
    private func finish(_ s: FrameScene, _ cb: MTLCommandBuffer, _ u: inout FrameUniforms, color: MTLTexture, depth: MTLTexture, target: MTLTexture, w: Int, h: Int) {
        let fancy = s.effects == 2
        var p = PostUniforms(size: SIMD2(Float(w), Float(h)), target: SIMD2(Float(target.width), Float(target.height)),
                             focus: s.focus, aperture: s.dof * 0.035, nearGuard: s.firstPerson ? 1 : 0,
                             ao: s.effects > 0 && !s.sky ? 1 : s.sky && s.effects > 0 ? 0.6 : 0, bloom: s.effects > 0 ? (fancy ? 0.8 : 0.6) : 0, samples: fancy ? 16 : 9)
        if s.dof <= 0.001 { p.aperture = 0 }
        let hw = (w + 1) / 2, hh = (h + 1) / 2
        var aoTex = texture("white", 1, 1, .r8Unorm, write: true), bloomTex = aoTex, dofTex = aoTex
        if let c = cb.makeComputeCommandEncoder() {
            func pass(_ k: String, _ t: [MTLTexture], into o: MTLTexture) {
                c.setComputePipelineState(kernels[k]!)
                for (i, x) in t.enumerated() { c.setTexture(x, index: i) }
                c.setTexture(o, index: t.count)
                c.setBytes(&u, length: MemoryLayout<FrameUniforms>.stride, index: 0)
                c.setBytes(&p, length: MemoryLayout<PostUniforms>.stride, index: 1)
                c.dispatchThreads(MTLSize(width: o.width, height: o.height, depth: 1), threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
            }
            if p.ao > 0 {
                let raw = texture("ao.raw", hw, hh, .r8Unorm, write: true)
                aoTex = texture("ao", hw, hh, .r8Unorm, write: true)
                pass("ao_cs", [depth], into: raw)
                pass("ao_blur_cs", [raw, depth], into: aoTex)
            }
            if p.bloom > 0 {
                let levels = fancy ? 6 : 4
                var down: [MTLTexture] = []
                var bw = hw, bh = hh
                for i in 0..<levels where bw > 4 && bh > 4 {
                    let t = texture("bloom.\(i)", bw, bh, .rgba16Float, write: true)
                    pass(i == 0 ? "bloom_first_cs" : "bloom_down_cs", [i == 0 ? color : down[i - 1]], into: t)
                    down.append(t)
                    bw /= 2; bh /= 2
                }
                if var small = down.last {
                    for i in stride(from: down.count - 2, through: 0, by: -1) {
                        let t = texture("bloom.up.\(i)", down[i].width, down[i].height, .rgba16Float, write: true)
                        pass("bloom_up_cs", [small, down[i]], into: t)
                        small = t
                    }
                    bloomTex = small
                }
            }
            if p.aperture > 0 {
                let pre = texture("dof.pre", hw, hh, .rgba16Float, write: true)
                dofTex = texture("dof", hw, hh, .rgba16Float, write: true)
                pass("dof_pre_cs", [color, depth, aoTex], into: pre)
                pass("dof_cs", [pre], into: dofTex)
            }
            c.endEncoding()
        }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = target
        rp.colorAttachments[0].loadAction = .dontCare
        rp.colorAttachments[0].storeAction = .store
        guard let e = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
        e.setRenderPipelineState(finalPipe)
        e.setFragmentBytes(&u, length: MemoryLayout<FrameUniforms>.stride, index: 0)
        e.setFragmentBytes(&p, length: MemoryLayout<PostUniforms>.stride, index: 1)
        for (i, t) in [color, depth, aoTex, bloomTex, dofTex].enumerated() { e.setFragmentTexture(t, index: i) }
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        e.setVertexBytes(&u, length: MemoryLayout<FrameUniforms>.stride, index: 2)
        e.setFragmentTexture(depth, index: 1)
        var size = p.target
        e.setFragmentBytes(&size, length: 8, index: 0)
        drawLabels(e, s, overlayLabels[s.labelsHidden]!, depthState: nil)
        e.endEncoding()
    }

    private func run(_ c: MTLComputeCommandEncoder, _ k: String, _ n: Int) {
        guard n > 0 else { return }
        c.dispatchThreads(MTLSize(width: n, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: kernels[k]!.threadExecutionWidth, height: 1, depth: 1))
    }

    // MARK: Offscreen (used by --snapshot and --bench, which have no window)

    func renderImage(width: Int, height: Int, scale: Float = 1) -> CGImage? {
        guard let tex = offscreen(width, height) else { return nil }
        renderOffscreen(to: tex, scale: scale)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        tex.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        return ctx.makeImage()
    }

    func offscreen(_ width: Int, _ height: Int) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .shared
        return device.makeTexture(descriptor: d)
    }

    func renderOffscreen(to tex: MTLTexture, scale: Float) {
        guard let game else { return }
        inflight.wait()
        let scene = buildScene(game, now: CACurrentMediaTime(), scale: scale)
        renderQueue.sync {
            guard let cb = queue.makeCommandBuffer() else { return }
            encode(scene, cb, target: tex)
            cb.commit()
            cb.waitUntilCompleted()
            if let e = cb.error { NSLog("LazyRoom: GPU error \(e)") }
            stats.with { $0.gpu = cb.gpuEndTime - cb.gpuStartTime; $0.scale = scene.scale }
        }
        inflight.signal()
    }
}

/// Matches `struct PostU`.
private struct PostUniforms {
    var size: SIMD2<Float>
    var target: SIMD2<Float>
    var focus: Float
    var aperture: Float
    var nearGuard: Float
    var ao: Float
    var bloom: Float
    var samples: Float
    var pad: SIMD2<Float> = .zero
}

/// Matches `struct CullU`.
private struct CullUniforms {
    var planes: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
    var eye: SIMD4<Float>
    var radius: Float = 1
    var minSize: Float
    var count: UInt32 = 0
    var pad: UInt32 = 0

    init(_ vp: M4, eye: SIMD4<Float>, pixels: Float, yScale: Float) {
        let t = vp.transpose
        func plane(_ p: SIMD4<Float>) -> SIMD4<Float> { p / max(simd_length(SIMD3(p.x, p.y, p.z)), 1e-9) }
        let r0 = t.columns.0, r1 = t.columns.1, r2 = t.columns.2, r3 = t.columns.3
        planes = (plane(r3 + r0), plane(r3 - r0), plane(r3 + r1), plane(r3 - r1), plane(r2))
        self.eye = eye
        // An object whose whole bounding sphere is under half a pixel across.
        minSize = 0.5 / max(pixels * max(yScale, 0.1), 1)
    }
}
