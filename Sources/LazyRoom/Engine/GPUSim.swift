import Foundation
import Metal
import simd

/// Moves big drone swarms on the GPU: every drone is one thread of a compute kernel.
/// Used by the host only, on its own command queue, so it never waits behind a frame being drawn.
final class GPUSim {
    static let shared: GPUSim? = GPUSim()
    /// Below this many drones the round trip costs more than the work.
    static let worthwhile = 1500

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private var buffers: [String: MTLBuffer] = [:]

    private struct Uniforms {
        var half: SIMD2<Float>
        var origin: SIMD2<Float>
        var nx: UInt32
        var nz: UInt32
        var people: UInt32
        var wall: Float
    }

    private init?() {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue(),
              let lib = try? d.makeLibrary(source: Self.source, options: nil), let f = lib.makeFunction(name: "drone_step"),
              let p = try? d.makeComputePipelineState(function: f) else { return nil }
        device = d; queue = q; pipeline = p
        q.label = "lazyroom.sim"
    }

    private func buffer(_ name: String, bytes: Int) -> MTLBuffer? {
        if let b = buffers[name], b.length >= bytes { return b }
        let b = device.makeBuffer(length: max(bytes, 256) * 3 / 2, options: .storageModeShared)
        buffers[name] = b
        return b
    }

    private func fill<T>(_ name: String, _ a: [T]) -> MTLBuffer? {
        let n = a.count * MemoryLayout<T>.stride
        guard let b = buffer(name, bytes: n) else { return nil }
        a.withUnsafeBytes { if let s = $0.baseAddress, n > 0 { b.contents().copyMemory(from: s, byteCount: n) } }
        return b
    }

    /// One 33 ms tick. Returns false if the GPU couldn't do it (the drones are then untouched).
    func tick(_ drones: inout [SimDrone], room: SimRoom) -> Bool {
        let n = drones.count
        let people = room.people.map { p -> SIMD4<Float> in SIMD4(p.pose.x, p.pose.y + 1.15, p.pose.z, Float(bitPattern: p.id)) }
        let boxes = room.grid.boxes.flatMap { [SIMD4($0.lo, 0), SIMD4($0.hi, 0)] }
        var u = Uniforms(half: room.half, origin: room.grid.origin, nx: UInt32(room.grid.nx), nz: UInt32(room.grid.nz),
                         people: UInt32(people.count), wall: kWallHeight)
        guard let db = fill("drones", drones), let pb = fill("people", people), let bb = fill("boxes", boxes),
              let sb = fill("start", room.grid.start), let ib = fill("items", room.grid.items),
              let cmd = queue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder() else { return false }
        enc.setComputePipelineState(pipeline)
        enc.setBuffer(db, offset: 0, index: 0)
        enc.setBuffer(pb, offset: 0, index: 1)
        enc.setBuffer(bb, offset: 0, index: 2)
        enc.setBuffer(sb, offset: 0, index: 3)
        enc.setBuffer(ib, offset: 0, index: 4)
        enc.setBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 5)
        enc.dispatchThreads(MTLSize(width: n, height: 1, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: pipeline.maxTotalThreadsPerThreadgroup, height: 1, depth: 1))
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed else { return false }
        drones.withUnsafeMutableBytes { $0.baseAddress!.copyMemory(from: db.contents(), byteCount: n * MemoryLayout<SimDrone>.stride) }
        return true
    }

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct SimDrone {
        float3 pos; float3 vel;
        uint id; uint owner; float age; float cooldown;
        float stuck; uint hit; float2 hitDir;
        float4 pad;
    };
    struct SimU { float2 half_; float2 origin; uint nx; uint nz; uint people; float wall; };

    static void step(thread SimDrone &d, float dt, device const float4 *people, device const float4 *boxes,
                     device const uint *start, device const uint *items, constant SimU &u) {
        d.age += dt;
        d.cooldown -= dt;
        int best = -1, own = -1;
        float bestDist = 1e9, ownDist = 0;
        for (uint k = 0; k < u.people; ++k) {
            float dist = distance(people[k].xyz, d.pos);
            if (as_type<uint>(people[k].w) == d.owner) { own = int(k); ownDist = dist; }
            else if (dist < bestDist) { best = int(k); bestDist = dist; }
        }
        if (best < 0 && d.age >= 2.5) { best = own; bestDist = ownDist; }
        float seed = float(d.id % 1000);
        float3 desired = float3(0, 0.3 * sin(d.age * 2 + seed), 0);
        if (best >= 0) desired = (people[best].xyz - d.pos) / max(bestDist, 1e-3) * 4.2;
        desired += float3(sin(d.age * 7.3 + seed), 0.6 * sin(d.age * 5.1 + seed * 1.7), cos(d.age * 6.7 + seed * 0.9)) * 0.9;
        if (d.stuck > 0.25) desired.y = 3;
        d.vel += (desired - d.vel) * min(1.0f, 2.8 * dt);
        float3 before = d.pos;
        d.pos += d.vel * dt;
        const float r = 0.22;
        float hx = u.half_.x - r, hz = u.half_.y - r;
        if (d.pos.x < -hx) { d.pos.x = -hx; d.vel.x = abs(d.vel.x) * 0.6; } else if (d.pos.x > hx) { d.pos.x = hx; d.vel.x = -abs(d.vel.x) * 0.6; }
        if (d.pos.z < -hz) { d.pos.z = -hz; d.vel.z = abs(d.vel.z) * 0.6; } else if (d.pos.z > hz) { d.pos.z = hz; d.vel.z = -abs(d.vel.z) * 0.6; }
        if (d.pos.y < 0.35) { d.pos.y = 0.35; d.vel.y = abs(d.vel.y) * 0.6; } else if (d.pos.y > u.wall - r) { d.pos.y = u.wall - r; d.vel.y = -abs(d.vel.y) * 0.4; }
        uint ci = uint(clamp(int(floor(d.pos.x - u.origin.x)), 0, int(u.nx) - 1));
        uint cj = uint(clamp(int(floor(d.pos.z - u.origin.y)), 0, int(u.nz) - 1));
        uint cell = cj * u.nx + ci;
        for (uint e = start[cell]; e < start[cell + 1]; ++e) {
            float3 lo = boxes[items[e] * 2].xyz, hi = boxes[items[e] * 2 + 1].xyz;
            float3 c = clamp(d.pos, lo, hi);
            float3 off = d.pos - c;
            float dist = length(off);
            if (dist >= r) continue;
            float3 nrm = dist > 1e-5 ? off / dist : float3(0, 1, 0);
            d.pos = (dist > 1e-5 ? c : float3(d.pos.x, hi.y, d.pos.z)) + nrm * r;
            float vn = dot(d.vel, nrm);
            if (vn < 0) d.vel -= 1.5 * vn * nrm;
        }
        float wanted = length(desired.xz);
        float moved = length(d.pos.xz - before.xz) / max(dt, 1e-4f);
        if (wanted > 2 && moved < 1.0) d.stuck += dt; else d.stuck = max(0.0f, d.stuck - dt * 0.5);
        if (best >= 0 && d.cooldown <= 0 && distance(d.pos, people[best].xyz) < 0.5) {
            float2 dir = people[best].xz - d.pos.xz;
            dir = length(dir) > 1e-3 ? normalize(dir) : float2(1, 0);
            d.vel = float3(-dir.x * 3.5, 2, -dir.y * 3.5);
            d.cooldown = 1.0;
            d.hit = uint(best + 1);
            d.hitDir = dir;
        }
    }

    kernel void drone_step(device SimDrone *drones [[buffer(0)]], device const float4 *people [[buffer(1)]],
                           device const float4 *boxes [[buffer(2)]], device const uint *start [[buffer(3)]],
                           device const uint *items [[buffer(4)]], constant SimU &u [[buffer(5)]],
                           uint i [[thread_position_in_grid]]) {
        SimDrone d = drones[i];
        d.hit = 0;
        step(d, 1.0 / 60, people, boxes, start, items, u);
        step(d, 1.0 / 60, people, boxes, start, items, u);
        drones[i] = d;
    }
    """
}
