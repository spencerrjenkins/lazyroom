import MetalKit
import QuartzCore
import simd

/// Matches `struct FrameU` in the shader.
struct FrameUniforms {
    var viewProj: M4
    var lightDir: SIMD4<Float>
    var sky: SIMD4<Float>
    var ground: SIMD4<Float>
    var sun: SIMD4<Float>
    var camRight: SIMD4<Float>
    var camUp: SIMD4<Float>
}

/// Metal renderer tuned for Apple-silicon integrated GPUs:
///  - draws only when something changes (see GameView.wake/sleep)
///  - one instanced draw call per primitive mesh, about 10 draws per frame in total
///  - static room geometry uploaded once and reused until the room changes
///  - MSAA and depth live in on-chip tile memory ("memoryless"): no RAM bandwidth
///  - fragment shaders are trivial; lighting is per vertex on flat-shaded meshes
///  - adjustable render scale, so a Retina screen can render fewer pixels
final class Renderer: NSObject, MTKViewDelegate {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let labels: LabelFactory
    weak var game: GameState?
    weak var view: GameView?

    private struct Pipes { let lit, shadow, label, particleAlpha, particleAdd: MTLRenderPipelineState }
    private let library: MTLLibrary
    private var pipes: [Int: Pipes] = [:]
    private let depthWrite: MTLDepthStencilState
    private let depthTest: MTLDepthStencilState
    private let depthOff: MTLDepthStencilState

    private let meshBuffer: MTLBuffer
    private let ranges: [MeshRange]

    private var staticBuffer: MTLBuffer?
    private var staticBatches: [(mesh: Int, offset: Int, count: Int)] = []
    private var staticKey = -1
    private var staticBuckets = InstanceBuckets()
    private var staticEmitters = EmitterBuckets()
    private var emitters = EmitterBuckets()

    private var dynBuckets = InstanceBuckets()
    private var shadows: [SIMD4<Float>] = []
    private static let inflightCount = 3
    private var ring: [MTLBuffer] = []
    private var ringIndex = 0
    private let inflight = DispatchSemaphore(value: Renderer.inflightCount)

    private var colorMS: MTLTexture?
    private var depthTex: MTLTexture?
    private var attachKey = (0, 0, 0)

    var lastTime: CFTimeInterval = 0
    static let debug = ProcessInfo.processInfo.environment["LAZYROOM_DEBUG"] == "1"   // read once, not every frame
    /// Particle time wraps here. Long (10 h) so the one-frame hiccup at the wrap is rare, short
    /// enough that 32-bit floats on the GPU keep millisecond precision.
    static let particleClockPeriod: Double = 36_000
    private var fpsFrames = 0
    private var fpsStart: CFTimeInterval = 0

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
        meshBuffer = mb.vertices.withUnsafeBytes {
            device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)!
        }
        for _ in 0..<Renderer.inflightCount {
            ring.append(device.makeBuffer(length: 64 * 1024, options: [.storageModeShared, .cpuCacheModeWriteCombined])!)
        }
        super.init()
    }

    // MARK: Pipelines

    private func pipelines(samples: Int) -> Pipes {
        if let p = pipes[samples] { return p }
        func make(_ vs: String, _ fs: String, blend: Int) -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = library.makeFunction(name: vs)
            d.fragmentFunction = library.makeFunction(name: fs)
            d.rasterSampleCount = samples
            d.depthAttachmentPixelFormat = .depth32Float
            let c = d.colorAttachments[0]!
            c.pixelFormat = .bgra8Unorm
            if blend > 0 {
                c.isBlendingEnabled = true
                c.rgbBlendOperation = .add
                c.alphaBlendOperation = .add
                c.sourceRGBBlendFactor = blend == 1 ? .sourceAlpha : .one
                c.sourceAlphaBlendFactor = .one
                // 3 = additive (sparks, flames); otherwise premultiplied "over".
                c.destinationRGBBlendFactor = blend == 3 ? .one : .oneMinusSourceAlpha
                c.destinationAlphaBlendFactor = blend == 3 ? .one : .oneMinusSourceAlpha
            }
            return try! device.makeRenderPipelineState(descriptor: d)
        }
        let p = Pipes(lit: make("lit_vs", "lit_fs", blend: 0),
                      shadow: make("shadow_vs", "shadow_fs", blend: 1),
                      label: make("label_vs", "label_fs", blend: 2),
                      particleAlpha: make("particle_vs", "particle_fs", blend: 2),
                      particleAdd: make("particle_vs", "particle_fs", blend: 3))
        pipes[samples] = p
        return p
    }

    // MARK: MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        self.view?.wake()
    }

    func draw(in view: MTKView) {
        guard let game else { return }
        let now = CACurrentMediaTime()
        if lastTime == 0 { fpsFrames = 0; fpsStart = now }   // just woke: don't count the idle time
        let dt = lastTime == 0 ? 1.0 / 60 : now - lastTime
        lastTime = now
        let size = view.drawableSize
        game.aspect = Float(size.width / max(size.height, 1))
        let animating = game.update(dt: dt, now: now)

        guard size.width >= 1, size.height >= 1, let drawable = view.currentDrawable else { return }
        inflight.wait()
        guard let cb = queue.makeCommandBuffer() else { inflight.signal(); return }
        let sem = inflight
        cb.addCompletedHandler { _ in sem.signal() }
        encode(cb, target: drawable.texture, now: now)
        cb.present(drawable)
        cb.commit()

        if game.settings.showFPS || Renderer.debug {
            fpsFrames += 1
            if now - fpsStart >= 1 {
                let fps = Int(Double(fpsFrames) / (now - fpsStart) + 0.5)
                if game.fps != fps { game.fps = fps }
                fpsFrames = 0
                fpsStart = now
            }
        }
        if Renderer.debug, Int(now * 2) != Int(lastTime * 2 - dt * 2) {
            NSLog("DEBUG animating=\(animating) ambient=\(game.hasAmbientEffects) linkFPS=\(self.view?.currentLinkFPS ?? -1) screenMax=\(view.window?.screen?.maximumFramesPerSecond ?? -1) measured=\(game.fps)")
        }
        // Effects (fog, fire...) keep drawing at a gentle 30 fps; real motion gets the full rate.
        if animating {
            self.view?.setFrameRate(fast: true)
        } else if game.hasAmbientEffects {
            self.view?.setFrameRate(fast: false)
        } else {
            self.view?.sleep()
        }
    }

    // MARK: Encoding

    private func ensureAttachments(width: Int, height: Int, samples: Int) {
        guard attachKey != (width, height, samples) else { return }
        attachKey = (width, height, samples)
        let cd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        cd.usage = .renderTarget
        cd.storageMode = .memoryless
        let dd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: width, height: height, mipmapped: false)
        dd.usage = .renderTarget
        dd.storageMode = .memoryless
        if samples > 1 {
            cd.textureType = .type2DMultisample; cd.sampleCount = samples
            dd.textureType = .type2DMultisample; dd.sampleCount = samples
            colorMS = device.makeTexture(descriptor: cd)
        } else {
            colorMS = nil
        }
        depthTex = device.makeTexture(descriptor: dd)
    }

    private func rebuildStatic(_ game: GameState) {
        staticKey = game.roomRevision
        staticBuckets.clear()
        staticEmitters.clear()   // also when there's no room (no fog floating in the void)
        if let room = game.currentRoom {
            let hidden = game.consumedPickups[room.id] ?? []
            SceneBuilder.buildRoom(room, selected: game.editMode ? game.selectedItemID : nil, ceiling: game.firstPerson || game.poolAiming != nil, hidden: hidden, into: &staticBuckets)
            SceneBuilder.roomEffects(room, hidden: hidden, into: &staticEmitters)
        }
        let total = staticBuckets.total
        staticBatches.removeAll(keepingCapacity: true)
        guard total > 0 else { staticBuffer = nil; return }
        let stride = MemoryLayout<InstanceData>.stride
        // A fresh buffer each rebuild: frames still in flight keep the old one alive.
        guard let buf = device.makeBuffer(length: total * stride, options: [.storageModeShared, .cpuCacheModeWriteCombined]) else { return }
        var off = 0
        for (mesh, list) in staticBuckets.lists.enumerated() where !list.isEmpty {
            list.withUnsafeBytes { (buf.contents() + off).copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
            staticBatches.append((mesh, off, list.count))
            off += list.count * stride
        }
        staticBuffer = buf
    }

    func encode(_ cb: MTLCommandBuffer, target: MTLTexture, now: Double) {
        guard let game else { return }
        let samples = game.settings.msaa ? 4 : 1
        ensureAttachments(width: target.width, height: target.height, samples: samples)
        let p = pipelines(samples: samples)
        if game.roomRevision != staticKey { rebuildStatic(game) }

        // Dynamic: avatars + their labels.
        dynBuckets.clear()
        shadows.removeAll(keepingCapacity: true)
        var labelDraws: [(LabelTexture, SIMD3<Float>, Float)] = []
        let eye = game.eye
        let hideSelf = game.firstPerson || game.poolAiming != nil
        emitters.clear()
        emitters.append(staticEmitters)

        // Toys: lying around / flying, or in someone's hand.
        var heldBy: [UInt32: PropState] = [:]
        for st in game.propStates.values {
            if st.holder != 0, game.avatars[st.holder] != nil {
                heldBy[st.holder] = st
                continue
            }
            PropRender.appendFree(st, now: now, highlighted: game.editMode && game.selectedPropID == st.id,
                                  into: &dynBuckets, emitters: &emitters)
            let r = st.kind.phys.radius
            shadows.append(SIMD4(st.pos.x, st.pos.z, max(r, 0.08) * 1.3, 0.3 * max(0, 1 - st.pos.y / 3)))
        }
        // Drones and their pops.
        for d in game.drones.values {
            let color = game.peers[d.owner]?.profile.bodyColor ?? PropKind.droneLauncher.defaultColor
            PropRender.appendDrone(pos: d.pos, yaw: d.yaw, tilt: d.tilt, color: color, now: now, id: d.id, into: &dynBuckets)
            shadows.append(SIMD4(d.pos.x, d.pos.z, 0.34, 0.3 * max(0, 1 - d.pos.y / 3.2)))
        }
        for b in game.bursts {
            let start = Float((b.start - game.epoch).truncatingRemainder(dividingBy: Renderer.particleClockPeriod))
            emitters.add(.burst, at: b.pos, color: b.color.v3, seed: UInt32(truncatingIfNeeded: Int(b.start * 997)) & 0xFFFFF,
                         misc: SIMD4(start, 0, 0, 0))
        }
        FeatureRender.append(game, now: now, into: &dynBuckets, shadows: &shadows, emitters: &emitters)
        for cat in game.cats.values {
            guard let prof = game.avatars[cat.owner]?.profile.cat else { continue }
            let dist = simd_distance_squared(cat.pos, eye)
            if dist < 36 {
                let key = prof.name
                if key != cat.nameKey { cat.nameKey = key; cat.nameLabel = labels.nameTag(name: prof.name, emoji: "🐈", status: "", isMe: false) }
                let top = cat.pos.y + 0.62 * prof.size * kCatScale
                if let n = cat.nameLabel {
                    let c = SIMD3(cat.pos.x, top, cat.pos.z)
                    labelDraws.append((n, c, simd_distance_squared(c, eye)))
                }
            }
            let say = cat.bubbleText ?? ""
            if say != cat.bubbleKey { cat.bubbleKey = say; cat.bubbleLabel = say.isEmpty ? nil : labels.bubble(say) }
            if let b = cat.bubbleLabel, !say.isEmpty {
                let c = SIMD3(cat.pos.x, cat.pos.y + 0.85 * prof.size * kCatScale, cat.pos.z)
                labelDraws.append((b, c, simd_distance_squared(c, eye) - 0.001))
            }
        }
        for l in game.lurkers.values {
            guard let tex = labels.lurkerFace(l.face) else { continue }
            let t = Float(now.truncatingRemainder(dividingBy: 1000))
            let c = l.pos + SIMD3(0, 1.08 + 0.03 * sin(t * 9 + Float(l.id)), 0)
            labelDraws.append((tex, c, simd_distance_squared(c, eye)))
            shadows.append(SIMD4(l.pos.x, l.pos.z, 0.9, 0.5))
        }
        if hideSelf, let mine = heldBy[game.myID], game.poolAiming == nil {
            PropRender.appendViewModel(mine, eye: game.eye, right: game.camRight, up: game.camUp, forward: game.camForward,
                                       into: &dynBuckets, emitters: &emitters)
        }

        for a in game.avatars.values {
            if hideSelf && a.id == game.myID { continue }   // don't draw yourself in first person
            SceneBuilder.appendAvatar(a, now: now, held: heldBy[a.id], ghost: game.isGhost(a.id), into: &dynBuckets, shadows: &shadows, emitters: &emitters)
            refreshLabels(a, isMe: a.id == game.myID)
            var y: Float = a.pos.y + 1.98 - 0.72 * a.crouchAmount
            if a.profile.hat == .topHat || a.profile.hat == .party { y += 0.08 }
            if let n = a.nameLabel {
                let c = SIMD3(a.pos.x, y, a.pos.z)
                labelDraws.append((n, c, simd_distance_squared(c, eye)))
                y += n.size.y + 0.04
            }
            if let b = a.bubbleLabel, a.bubbleText != nil {
                let c = SIMD3(a.pos.x, y, a.pos.z)
                labelDraws.append((b, c, simd_distance_squared(c, eye) - 0.001))
            }
        }
        labelDraws.sort { $0.2 > $1.2 }

        let stride = MemoryLayout<InstanceData>.stride
        let emitterStride = MemoryLayout<EmitterData>.stride
        let emitterCount = emitters.lists.reduce(0) { $0 + $1.count }
        let needed = dynBuckets.total * stride + shadows.count * 16 + emitterCount * emitterStride
        ringIndex = (ringIndex + 1) % Renderer.inflightCount
        if ring[ringIndex].length < needed {
            ring[ringIndex] = device.makeBuffer(length: max(needed * 2, 64 * 1024), options: [.storageModeShared, .cpuCacheModeWriteCombined])!
        }
        let dyn = ring[ringIndex]
        var dynBatches: [(Int, Int, Int)] = []
        var off = 0
        for (mesh, list) in dynBuckets.lists.enumerated() where !list.isEmpty {
            list.withUnsafeBytes { (dyn.contents() + off).copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
            dynBatches.append((mesh, off, list.count))
            off += list.count * stride
        }
        let shadowOffset = off
        if !shadows.isEmpty {
            shadows.withUnsafeBytes { (dyn.contents() + off).copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
            off += shadows.count * 16
        }
        var particleBatches: [(ParticleType, Int, Int)] = []
        for type in ParticleType.allCases {
            let list = emitters.lists[type.rawValue]
            guard !list.isEmpty else { continue }
            list.withUnsafeBytes { (dyn.contents() + off).copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
            particleBatches.append((type, off, list.count))
            off += list.count * emitterStride
        }

        // New label textures get mipmaps so they stay crisp when far away.
        let fresh = labelDraws.filter { !$0.0.mipsReady }
        if !fresh.isEmpty, let blit = cb.makeBlitCommandEncoder() {
            for (l, _, _) in fresh where !l.mipsReady {
                blit.generateMipmaps(for: l.texture)
                l.mipsReady = true
            }
            blit.endEncoding()
        }

        let rp = MTLRenderPassDescriptor()
        let ca = rp.colorAttachments[0]!
        if let ms = colorMS {
            ca.texture = ms
            ca.resolveTexture = target
            ca.storeAction = .multisampleResolve
        } else {
            ca.texture = target
            ca.storeAction = .store
        }
        ca.loadAction = .clear
        ca.clearColor = MTLClearColor(red: 0.12, green: 0.13, blue: 0.17, alpha: 1)
        rp.depthAttachment.texture = depthTex
        rp.depthAttachment.loadAction = .clear
        rp.depthAttachment.storeAction = .dontCare
        rp.depthAttachment.clearDepth = 1

        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
        var fu = game.frameUniforms()

        enc.setRenderPipelineState(p.lit)
        enc.setDepthStencilState(depthWrite)
        enc.setCullMode(.back)
        enc.setFrontFacing(.counterClockwise)
        enc.setVertexBytes(&fu, length: MemoryLayout<FrameUniforms>.stride, index: 2)
        enc.setVertexBuffer(meshBuffer, offset: 0, index: 0)
        let vstride = MemoryLayout<MeshVertex>.stride
        if let sb = staticBuffer {
            enc.setVertexBuffer(sb, offset: 0, index: 1)
            for b in staticBatches {
                let r = ranges[b.mesh]
                enc.setVertexBufferOffset(r.start * vstride, index: 0)
                enc.setVertexBufferOffset(b.offset, index: 1)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: r.count, instanceCount: b.count)
            }
        }
        if !dynBatches.isEmpty {
            enc.setVertexBuffer(dyn, offset: 0, index: 1)
            for (mesh, o, count) in dynBatches {
                let r = ranges[mesh]
                enc.setVertexBufferOffset(r.start * vstride, index: 0)
                enc.setVertexBufferOffset(o, index: 1)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: r.count, instanceCount: count)
            }
        }

        enc.setCullMode(.none)
        if !shadows.isEmpty {
            enc.setRenderPipelineState(p.shadow)
            enc.setDepthStencilState(depthTest)
            enc.setVertexBuffer(dyn, offset: shadowOffset, index: 1)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: shadows.count)
        }

        // Particles: soft alpha effects first, then glowing additive ones on top.
        // Depth-tested against the scene but not written, so they never hide each other.
        if !particleBatches.isEmpty {
            enc.setDepthStencilState(depthTest)
            var pu = (Float((now - game.epoch).truncatingRemainder(dividingBy: Renderer.particleClockPeriod)), UInt32(0), UInt32(0), UInt32(0))
            for additive in [false, true] {
                enc.setRenderPipelineState(additive ? p.particleAdd : p.particleAlpha)
                for (type, o, count) in particleBatches where type.additive == additive {
                    pu.1 = UInt32(type.count)
                    pu.2 = UInt32(type.rawValue)
                    enc.setVertexBytes(&pu, length: 16, index: 3)
                    enc.setVertexBuffer(dyn, offset: o, index: 1)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count * type.count)
                }
            }
        }

        if !labelDraws.isEmpty {
            enc.setRenderPipelineState(p.label)
            // Name tags normally show through walls; in a maze that would give everyone away.
            enc.setDepthStencilState(game.currentRoom?.isChallenge == true ? depthTest : depthOff)
            for (l, c, _) in labelDraws {
                var inst = (SIMD4<Float>(c, 1), SIMD4<Float>(l.size.x, l.size.y, 0, 0))
                enc.setVertexBytes(&inst, length: 32, index: 1)
                enc.setFragmentTexture(l.texture, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            }
        }
        enc.endEncoding()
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

    // MARK: Offscreen (used by --snapshot to verify rendering without a window)

    func renderImage(width: Int, height: Int) -> CGImage? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: d), let cb = queue.makeCommandBuffer() else { return nil }
        encode(cb, target: tex, now: CACurrentMediaTime())
        cb.commit()
        cb.waitUntilCompleted()
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        tex.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        return ctx.makeImage()
    }
}
