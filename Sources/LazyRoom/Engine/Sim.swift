import Foundation
import simd

typealias Box = (lo: SIMD3<Float>, hi: SIMD3<Float>)

/// Which boxes could matter near a point: a 1 m grid over the floor. A laser tag map has ~600 solid
/// pieces; looking at the three or four around a toy instead of all of them is most of the win.
struct BoxGrid {
    static let margin: Float = 0.6       // bigger than any toy or drone
    let nx: Int, nz: Int
    let origin: SIMD2<Float>
    let boxes: [Box]
    private(set) var start: [UInt32]     // cell → first entry in `items` (one extra at the end)
    private(set) var items: [UInt32]

    init(boxes: [Box], half: SIMD2<Float>) {
        self.boxes = boxes
        origin = -half - 1
        nx = max(1, Int((half.x * 2 + 2).rounded(.up)))
        nz = max(1, Int((half.y * 2 + 2).rounded(.up)))
        let (nx, nz, origin) = (nx, nz, origin)
        func span(_ b: Box) -> (ClosedRange<Int>, ClosedRange<Int>) {
            func c(_ v: Float, _ n: Int) -> Int { min(max(Int(v.rounded(.down)), 0), n - 1) }
            return (c(b.lo.x - Self.margin - origin.x, nx)...c(b.hi.x + Self.margin - origin.x, nx),
                    c(b.lo.z - Self.margin - origin.y, nz)...c(b.hi.z + Self.margin - origin.y, nz))
        }
        var count = [UInt32](repeating: 0, count: nx * nz + 1)
        for b in boxes { let (xs, zs) = span(b); for j in zs { for i in xs { count[j * nx + i + 1] += 1 } } }
        for k in 1..<count.count { count[k] += count[k - 1] }
        start = count
        items = [UInt32](repeating: 0, count: Int(count.last!))
        for (k, b) in boxes.enumerated() {
            let (xs, zs) = span(b)
            for j in zs { for i in xs { items[Int(count[j * nx + i])] = UInt32(k); count[j * nx + i] += 1 } }
        }
    }

    @inline(__always) func cell(_ x: Float, _ z: Float) -> Int {
        let i = min(max(Int((x - origin.x).rounded(.down)), 0), nx - 1)
        let j = min(max(Int((z - origin.y).rounded(.down)), 0), nz - 1)
        return j * nx + i
    }

    /// Indexes (in the original order) of the boxes within `margin` of a point's column.
    @inline(__always) func near(_ x: Float, _ z: Float) -> ArraySlice<UInt32> {
        let c = cell(x, z)
        return items[Int(start[c])..<Int(start[c + 1])]
    }
}

/// Everything the physics may look at during one tick, frozen. Because nobody changes it, any
/// number of cores (or the GPU) can read it at once without a single lock.
struct SimRoom {
    struct Person {
        var id: UInt32
        var pose: Pose
        var walk: SIMD2<Float>
        var name: String
        var hasCat: Bool
    }
    let id: UInt32
    let half: SIMD2<Float>
    let grid: BoxGrid
    let people: [Person]

    init(_ room: Room, people: [Person]) {
        id = room.id
        half = SIMD2(room.width / 2, room.depth / 2)
        grid = BoxGrid(boxes: room.items.filter { $0.kind.spec.solid }.map(\.aabb), half: half)
        self.people = people
    }
}

// MARK: - Toys

struct ToyJob {
    var prop: Prop
    var vel: SIMD3<Float>
    var room: Int                // index into the tick's SimRooms
    var thrower: UInt32 = 0      // just let go of it: a plate can't hit its own thrower on the way out
    var resting = false
    var splat: UInt32 = 0        // a flung plate landed on this person
}

enum ToySim {
    static let maxSpeed: Float = 20

    /// One physics step. Fast toys are moved in several smaller steps, so they can't pass through
    /// thin maze walls or end up inside furniture.
    static func step(_ j: inout ToyJob, _ dt: Float, room: SimRoom) {
        let r = j.prop.kind.phys.radius
        let n = max(1, min(10, Int((simd_length(j.vel) * dt / (r * 0.8)).rounded(.up))))
        for _ in 0..<n { j.resting = substep(&j, dt / Float(n), room: room) }
    }

    private static func substep(_ j: inout ToyJob, _ dt: Float, room: SimRoom) -> Bool {
        var p = j.prop.pos, v = j.vel
        defer { j.prop.pos = p; j.vel = v }
        let ph = j.prop.kind.phys
        let r = ph.radius
        let boxes = room.grid.boxes
        if ph.buoyancy > 0 { v.y += ph.buoyancy * dt } else { v.y -= ph.gravity * dt }
        v *= max(0, 1 - ph.drag * dt)
        let prev = p
        p += v * dt
        var supported = false

        // People first: toys bounce off avatars, and walking into one kicks it. (Walls and
        // furniture come after, so a kick can never push a toy through them.)
        for person in room.people {
            let a = SIMD2(person.pose.x, person.pose.z)
            var d = SIMD2(p.x, p.z) - a
            let dist = simd_length(d)
            let reach = r + 0.3
            guard dist < reach, p.y < person.pose.y + 1.75 + r, p.y > person.pose.y - r else { continue }
            if person.id == j.thrower { continue }
            // A flung plate of food ends where it lands.
            if j.prop.kind == .dish, j.splat == 0, simd_length(v) > 3.5 { j.splat = person.id }
            d = dist > 1e-4 ? d / dist : SIMD2(1, 0)
            p.x = a.x + d.x * reach
            p.z = a.y + d.y * reach
            let vh = SIMD2(v.x, v.z)
            let rel = simd_dot(vh - person.walk, d)
            if rel < 0 {
                let nv = vh - (1 + ph.restitution) * rel * d
                v.x = nv.x; v.z = nv.y
                if ph.buoyancy == 0 && j.prop.kind == .beachBall { v.y += min(-rel, 4) * 0.4 }
            }
        }

        if p.y < r {
            p.y = r
            if v.y < 0 { v.y = -v.y * ph.restitution; if v.y < 0.5 { v.y = 0 } }
            if ph.buoyancy == 0 { supported = true }
        }
        let top = kWallHeight - r
        if p.y > top {
            p.y = top
            if v.y > 0 { v.y = ph.buoyancy > 0 ? 0 : -v.y * ph.restitution }
            if ph.buoyancy > 0 { supported = true }
        }

        /// The highest top among boxes whose footprint covers a point.
        func tallest(_ q: SIMD3<Float>) -> Float? {
            var t: Float?
            for k in room.grid.near(q.x, q.z) {
                let b = boxes[Int(k)]
                if q.x > b.lo.x, q.x < b.hi.x, q.z > b.lo.z, q.z < b.hi.z { t = max(t ?? b.hi.y, b.hi.y) }
            }
            return t
        }

        // Furniture boxes: bounce off sides, land on tops. Repeated, because getting out of one
        // box can put a toy into its neighbor (a counter next to the fridge).
        for _ in 0..<3 {
            var touchedAny = false
            for k in room.grid.near(p.x, p.z) {
                let bb = boxes[Int(k)]
                let c = simd_clamp(p, bb.lo, bb.hi)
                let d = p - c
                let dist = simd_length(d)
                guard dist < r else { continue }
                var nrm: SIMD3<Float>
                if dist > 1e-5 {
                    nrm = d / dist
                    p = c + nrm * r
                } else if prev.y >= bb.hi.y - 1e-3 {
                    // The center got inside from above: it lands on top.
                    nrm = SIMD3(0, 1, 0)
                    p.y = bb.hi.y + r
                } else {
                    // Inside from the side: leave through the face it came in by (else the nearest face),
                    // but only to a spot that's in the room (furniture usually stands against a wall) and
                    // not inside the next piece of furniture (a counter beside the fridge would otherwise
                    // pass the toy back and forth forever). Nowhere free: it ends up on top.
                    let hx = room.half.x - r, hz = room.half.y - r
                    func free(_ q: SIMD3<Float>) -> Bool {
                        guard abs(q.x) <= hx + 1e-3, abs(q.z) <= hz + 1e-3 else { return false }
                        return !room.grid.near(q.x, q.z).contains { k in
                            let b = boxes[Int(k)]
                            return all(q .> b.lo - 1e-4) && all(q .< b.hi + 1e-4)
                        }
                    }
                    let exits: [(Float, SIMD3<Float>)] = [
                        (p.x - bb.lo.x, SIMD3(-1, 0, 0)), (bb.hi.x - p.x, SIMD3(1, 0, 0)),
                        (p.z - bb.lo.z, SIMD3(0, 0, -1)), (bb.hi.z - p.z, SIMD3(0, 0, 1)),
                    ]
                    let open = exits.filter { free(p + $0.1 * ($0.0 + r)) }
                    let fromSide = open.filter { e in
                        (e.1.x < 0 && prev.x < bb.lo.x) || (e.1.x > 0 && prev.x > bb.hi.x) ||
                        (e.1.z < 0 && prev.z < bb.lo.z) || (e.1.z > 0 && prev.z > bb.hi.z)
                    }
                    if let e = (fromSide.isEmpty ? open : fromSide).min(by: { $0.0 < $1.0 }) {
                        nrm = e.1
                        p += nrm * (e.0 + r)
                    } else {
                        nrm = SIMD3(0, 1, 0)
                        // On top of the tallest piece under it, so it doesn't land inside a neighbor.
                        p.y = min(kWallHeight - r, max(bb.hi.y, tallest(p) ?? bb.hi.y) + r)
                    }
                }
                let vn = simd_dot(v, nrm)
                if vn < 0 {
                    v -= (1 + ph.restitution) * vn * nrm
                    if nrm.y > 0.7 && v.y < 0.5 { v.y = 0 }
                }
                if nrm.y > 0.7 && ph.buoyancy == 0 { supported = true }
                touchedAny = true
            }
            if !touchedAny { break }
        }
        // Squeezed between pieces that keep passing it back: it ends up on top of the tallest.
        let inside = room.grid.near(p.x, p.z).contains { k in all(p .> boxes[Int(k)].lo) && all(p .< boxes[Int(k)].hi) }
        if inside, let t = tallest(p) {
            p.y = min(kWallHeight - r, t + r)
            if v.y < 0 { v.y = 0 }
            if ph.buoyancy == 0 { supported = true }
        }

        // Room walls last: nothing ends up outside the room.
        let hx = room.half.x - r, hz = room.half.y - r
        if p.x < -hx { p.x = -hx; v.x = abs(v.x) * ph.restitution } else if p.x > hx { p.x = hx; v.x = -abs(v.x) * ph.restitution }
        if p.z < -hz { p.z = -hz; v.z = abs(v.z) * ph.restitution } else if p.z > hz { p.z = hz; v.z = -abs(v.z) * ph.restitution }

        let speed = simd_length(v)
        if !speed.isFinite { v = .zero } else if speed > maxSpeed { v *= maxSpeed / speed }

        if supported {
            let f = max(0, 1 - ph.friction * dt)
            v.x *= f; v.z *= f
        }
        return supported && simd_length(v) < 0.06
    }
}

// MARK: - Drones

/// Laid out exactly like `SimDrone` in the GPU kernel (80 bytes), so a whole swarm moves between
/// the CPU and the GPU without being converted.
struct SimDrone {
    var pos: SIMD3<Float>
    var vel: SIMD3<Float>
    var id: UInt32
    var owner: UInt32
    var age: Float
    var cooldown: Float          // seconds until it can bump someone again
    var stuck: Float = 0         // time spent pushing against a wall
    var hit: UInt32 = 0          // who it bumped this tick (person index + 1)
    var hitDir: SIMD2<Float> = .zero
    var pad: SIMD4<Float> = .zero

    init(id: UInt32, owner: UInt32, pos: SIMD3<Float>, vel: SIMD3<Float>) {
        self.id = id; self.owner = owner; self.pos = pos; self.vel = vel
        age = 0
        cooldown = 0.5
    }
}

enum DroneSim {
    static let radius: Float = 0.22

    /// Drones chase the nearest person who isn't their owner (or the owner, once they've been
    /// flying a while with nobody else around), buzz around obstacles, climb over walls they get
    /// stuck on, and bounce off whoever they bump. (GPUSim has the same thing as a kernel; the
    /// feature test checks that they agree.)
    static func step(_ d: inout SimDrone, _ dt: Float, room: SimRoom) {
        d.age += dt
        d.cooldown -= dt
        var best: (index: Int, point: SIMD3<Float>, dist: Float)?
        var own: (index: Int, point: SIMD3<Float>, dist: Float)?
        for (k, p) in room.people.enumerated() {
            let head = SIMD3(p.pose.x, p.pose.y + 1.15, p.pose.z)
            let dist = simd_distance(head, d.pos)
            if p.id == d.owner { own = (k, head, dist) } else if best == nil || dist < best!.dist { best = (k, head, dist) }
        }
        if best == nil, d.age >= 2.5 { best = own }   // only come back for the owner after a while
        let seed = Float(d.id % 1000)
        var desired = SIMD3<Float>(0, 0.3 * sin(d.age * 2 + seed), 0)
        if let b = best { desired = (b.point - d.pos) / max(b.dist, 1e-3) * 4.2 }
        // Wobble, so they buzz around instead of gliding.
        desired += SIMD3(sin(d.age * 7.3 + seed), 0.6 * sin(d.age * 5.1 + seed * 1.7), cos(d.age * 6.7 + seed * 0.9)) * 0.9
        if d.stuck > 0.25 { desired.y = 3 }   // stuck behind a wall: go over it (maze walls stop short of the ceiling)
        d.vel += (desired - d.vel) * min(1, 2.8 * dt)
        let before = d.pos
        d.pos += d.vel * dt

        let r = radius
        let hx = room.half.x - r, hz = room.half.y - r
        if d.pos.x < -hx { d.pos.x = -hx; d.vel.x = abs(d.vel.x) * 0.6 } else if d.pos.x > hx { d.pos.x = hx; d.vel.x = -abs(d.vel.x) * 0.6 }
        if d.pos.z < -hz { d.pos.z = -hz; d.vel.z = abs(d.vel.z) * 0.6 } else if d.pos.z > hz { d.pos.z = hz; d.vel.z = -abs(d.vel.z) * 0.6 }
        if d.pos.y < 0.35 { d.pos.y = 0.35; d.vel.y = abs(d.vel.y) * 0.6 } else if d.pos.y > kWallHeight - r { d.pos.y = kWallHeight - r; d.vel.y = -abs(d.vel.y) * 0.4 }
        for k in room.grid.near(d.pos.x, d.pos.z) {
            let bb = room.grid.boxes[Int(k)]
            let c = simd_clamp(d.pos, bb.lo, bb.hi)
            let off = d.pos - c
            let dist = simd_length(off)
            guard dist < r else { continue }
            let nrm: SIMD3<Float> = dist > 1e-5 ? off / dist : SIMD3(0, 1, 0)
            d.pos = (dist > 1e-5 ? c : SIMD3(d.pos.x, bb.hi.y, d.pos.z)) + nrm * r
            let vn = simd_dot(d.vel, nrm)
            if vn < 0 { d.vel -= 1.5 * vn * nrm }
        }
        let wanted = simd_length(SIMD2(desired.x, desired.z))
        let moved = simd_length(SIMD2(d.pos.x - before.x, d.pos.z - before.z)) / max(dt, 1e-4)
        if wanted > 2 && moved < 1.0 { d.stuck += dt } else { d.stuck = max(0, d.stuck - dt * 0.5) }

        if let b = best, d.cooldown <= 0, simd_distance(d.pos, b.point) < 0.5 {
            var dir = SIMD2(b.point.x - d.pos.x, b.point.z - d.pos.z)
            dir = simd_length(dir) > 1e-3 ? simd_normalize(dir) : SIMD2(1, 0)
            d.vel = SIMD3(-dir.x * 3.5, 2, -dir.y * 3.5)
            d.cooldown = 1.0
            d.hit = UInt32(b.index + 1)
            d.hitDir = dir
        }
    }

    /// One 33 ms tick for a whole swarm on the CPU, all cores.
    static func tickCPU(_ drones: inout [SimDrone], room: SimRoom) {
        drones.withUnsafeMutableBufferPointer { buf in
            let base = UnsafeSendableBox(buf.baseAddress)
            Par.chunks(buf.count, grain: 64) { _, range in
                guard let d = base.value else { return }
                for i in range {
                    d[i].hit = 0
                    step(&d[i], 1.0 / 60, room: room)
                    step(&d[i], 1.0 / 60, room: room)
                }
            }
        }
    }

    private static var choice = FasterPath()

    /// Small swarms are done before a GPU would have woken up. For big ones this times both and
    /// keeps using whichever is quicker on this Mac.
    static func tick(_ drones: inout [SimDrone], room: SimRoom) {
        let n = drones.count
        guard n > 0 else { return }
        guard n >= GPUSim.worthwhile, let gpu = GPUSim.shared else { tickCPU(&drones, room: room); return }
        let useGPU = choice.pickB()
        let t = ProcessInfo.processInfo.systemUptime
        if useGPU {
            if !gpu.tick(&drones, room: room) { tickCPU(&drones, room: room) }
        } else {
            tickCPU(&drones, room: room)
        }
        choice.record(usedB: useGPU, secondsPerItem: (ProcessInfo.processInfo.systemUptime - t) / Double(n))
    }
}
