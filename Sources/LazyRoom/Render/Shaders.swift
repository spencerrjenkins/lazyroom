/// Metal shaders, compiled once at launch (the offline `metal` compiler ships
/// only with full Xcode; runtime compilation takes a few milliseconds).
let kShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct Vertex   { float3 p; float3 n; };
struct Instance { float4 r0; float4 r1; float4 r2; float4 color; };     // a 3x4 matrix, by rows; color.a = self-illumination
struct FrameU   {
    float4x4 viewProj; float4x4 sunVP;
    float4 lightDir; float4 sky; float4 ground; float4 sun; float4 camRight; float4 camUp; float4 camForward;
    float4 eye;        // w = fog density
    float4 fog;
    float4 params;     // x = shadow normal offset (m), y = shadow map size, z = point lights, w = time
    float4 proj;       // depth = proj.y / (z + proj.x); zw = x and y scale
};
struct PointLight { float4 posR; float4 color; };

constant int  kFX      [[function_constant(0)]];   // 0 = flat and cheap, 1 = sun shadows, 2 = everything
constant bool kShadowed = kFX > 0;
constant bool kOccluded [[function_constant(1)]];  // labels hide behind things

static float3 place(Instance I, float3 p) {
    float4 q = float4(p, 1);
    return float3(dot(I.r0, q), dot(I.r1, q), dot(I.r2, q));
}
// Normals go through the cofactor matrix: right for any stretching, and no inverse to upload.
static float3 turn(Instance I, float3 n) {
    float3 a = float3(I.r0.x, I.r1.x, I.r2.x), b = float3(I.r0.y, I.r1.y, I.r2.y), c = float3(I.r0.z, I.r1.z, I.r2.z);
    return normalize(cross(b, c) * n.x + cross(c, a) * n.y + cross(a, b) * n.z);
}
static float fogAt(float3 wp, constant FrameU& f) {
    float d = distance(wp, f.eye.xyz) * f.eye.w;
    return 1.0 - exp(-d * d);
}

// ---- Lit, flat-shaded geometry -------------------------------------------
// Each triangle has its own flat normal, so ambient light is worked out per vertex. Sun shadows
// and lamps are per pixel (effects on); with effects off the pixel shader just writes a color.

struct LitOut {
    float4 pos [[position]];
    float3 wp;
    half3 color [[flat]];      // lit by ambient light (effects off: by everything)
    half4 base [[flat]];       // own color, self-illumination
    half3 n [[flat]];
    half fog;
};

vertex LitOut lit_vs(uint vid [[vertex_id]], uint iid [[instance_id]],
                     const device Vertex*   verts [[buffer(0)]],
                     const device Instance* insts [[buffer(1)]],
                     constant FrameU& f            [[buffer(2)]],
                     const device uint* visible    [[buffer(3)]]) {
    Instance I = insts[visible[iid]];
    Vertex V = verts[vid];
    float3 wp = place(I, V.p);
    float3 n = turn(I, V.n);
    float3 amb = mix(f.ground.rgb, f.sky.rgb, n.y * 0.5 + 0.5);
    LitOut o;
    if (kFX == 0) amb += f.sun.rgb * max(dot(n, f.lightDir.xyz), 0.0);
    float3 c = I.color.rgb * amb;
    if (kFX == 0) c = mix(c, I.color.rgb, I.color.a);
    o.pos = f.viewProj * float4(wp, 1.0);
    o.wp = wp;
    o.color = half3(c);
    o.base = half4(I.color);
    o.n = half3(n);
    o.fog = f.eye.w > 0 && kFX == 0 ? half(fogAt(wp, f)) : 0.0h;
    return o;
}

static float sunlight(float3 wp, float3 n, constant FrameU& f, depth2d<float> still, depth2d<float> moving) {
    constexpr sampler cmp(filter::linear, address::clamp_to_edge, compare_func::less_equal);
    float3 c = (f.sunVP * float4(wp + n * f.params.x, 1)).xyz;
    float2 uv = c.xy * float2(0.5, -0.5) + 0.5;
    if (any(uv < 0.002) || any(uv > 0.998)) return 1;
    float texel = 1.0 / f.params.y, sum = 0;
    int n1 = kFX == 2 ? 4 : 2;
    float step = kFX == 2 ? 1.5 : 1.2, start = -0.5 * step * float(n1 - 1);
    for (int j = 0; j < n1; ++j) for (int i = 0; i < n1; ++i) {
        float2 p = uv + (start + step * float2(i, j)) * texel;
        sum += min(still.sample_compare(cmp, p, c.z), moving.sample_compare(cmp, p, c.z));
    }
    return sum / float(n1 * n1);
}

fragment half4 lit_fs(LitOut in [[stage_in]],
                      constant FrameU& f                [[buffer(0)]],
                      constant PointLight* lights       [[buffer(1)]],
                      depth2d<float> still              [[texture(0), function_constant(kShadowed)]],
                      depth2d<float> moving             [[texture(1), function_constant(kShadowed)]]) {
    half3 c = in.color;
    if (kFX == 0) {
        if (f.eye.w > 0) c = mix(c, half3(f.fog.rgb), in.fog);
        return half4(c, 1.0h);
    }
    float3 n = float3(in.n);
    float3 light = 0;
    float ndl = dot(n, f.lightDir.xyz);
    if (ndl > 0.0 && in.base.a < 0.98h) light += f.sun.rgb * (ndl * (kShadowed ? sunlight(in.wp, n, f, still, moving) : 1.0));
    if (kFX == 2) {
        for (int i = 0; i < int(f.params.z); ++i) {
            float3 d = lights[i].posR.xyz - in.wp;
            float r2 = lights[i].posR.w * lights[i].posR.w, d2 = dot(d, d);
            if (d2 >= r2) continue;
            float fall = 1.0 - d2 / r2;
            light += lights[i].color.rgb * (fall * fall * saturate(dot(n, d) * rsqrt(d2 + 1e-4) * 0.8 + 0.2));
        }
    }
    c += in.base.rgb * half3(light);
    c = mix(c, in.base.rgb, saturate(in.base.a));
    if (f.eye.w > 0) c = mix(c, half3(f.fog.rgb), half(fogAt(in.wp, f)));
    return half4(c, saturate(in.base.a));
}

// The scene as the sun sees it: depth only.
vertex float4 caster_vs(uint vid [[vertex_id]], uint iid [[instance_id]],
                        const device Vertex*   verts [[buffer(0)]],
                        const device Instance* insts [[buffer(1)]],
                        constant FrameU& f            [[buffer(2)]]) {
    float4 p = f.sunVP * float4(place(insts[iid], verts[vid].p), 1.0);
    p.z = max(p.z, 0.0);
    return p;
}

// ---- Work the GPU does before drawing ---------------------------------------

struct DrawArgs { uint vertexCount; atomic_uint instanceCount; uint vertexStart; uint baseInstance; };
struct CullU { float4 planes[5]; float4 eye; float radius; float minSize; uint count; uint pad; };

// One thread per object: is any of it in the picture? Survivors are counted straight into the
// draw call's arguments, so the CPU never finds out (or waits).
kernel void cull_cs(const device Instance* insts [[buffer(0)]],
                    device uint* visible         [[buffer(1)]],
                    device DrawArgs& args        [[buffer(2)]],
                    constant CullU& u            [[buffer(3)]],
                    uint i [[thread_position_in_grid]]) {
    Instance I = insts[i];
    float3 c = float3(I.r0.w, I.r1.w, I.r2.w);
    float3 x = float3(I.r0.x, I.r1.x, I.r2.x), y = float3(I.r0.y, I.r1.y, I.r2.y), z = float3(I.r0.z, I.r1.z, I.r2.z);
    float r = u.radius * sqrt(dot(x, x) + dot(y, y) + dot(z, z));
    for (int k = 0; k < 5; ++k) if (dot(u.planes[k].xyz, c) + u.planes[k].w < -r) return;
    if (r < u.minSize * distance(c, u.eye.xyz)) return;      // smaller than a pixel
    visible[atomic_fetch_add_explicit(&args.instanceCount, 1, memory_order_relaxed)] = i;
}

// A drone is 13 little parts. The CPU uploads where it is; the GPU builds the parts.
struct DroneIn { float4 posYaw; float4 colorTilt; float4 misc; };
struct DroneU { uint count; uint spheres; uint cubes; uint cylinders; float spin; float pad0; float pad1; float pad2; };
struct M3x4 { float3 x; float3 y; float3 z; float3 t; };
static M3x4 mul(M3x4 a, M3x4 b) {
    float3x3 m = float3x3(a.x, a.y, a.z);
    M3x4 r; r.x = m * b.x; r.y = m * b.y; r.z = m * b.z; r.t = m * b.t + a.t; return r;
}
static M3x4 rotY(float a) { float c = cos(a), s = sin(a); M3x4 r; r.x = float3(c, 0, -s); r.y = float3(0, 1, 0); r.z = float3(s, 0, c); r.t = 0; return r; }
static M3x4 rotX(float a) { float c = cos(a), s = sin(a); M3x4 r; r.x = float3(1, 0, 0); r.y = float3(0, c, s); r.z = float3(0, -s, c); r.t = 0; return r; }
static Instance part(M3x4 m, float3 at, float3 size, float4 color) {
    float3 t = float3x3(m.x, m.y, m.z) * at + m.t;
    Instance I;
    I.r0 = float4(m.x.x * size.x, m.y.x * size.y, m.z.x * size.z, t.x);
    I.r1 = float4(m.x.y * size.x, m.y.y * size.y, m.z.y * size.z, t.y);
    I.r2 = float4(m.x.z * size.x, m.y.z * size.y, m.z.z * size.z, t.z);
    I.color = color;
    return I;
}
kernel void drone_build_cs(const device DroneIn* drones [[buffer(0)]],
                           device Instance* out         [[buffer(1)]],
                           constant DroneU& u           [[buffer(2)]],
                           uint i [[thread_position_in_grid]]) {
    DroneIn d = drones[i];
    M3x4 at = rotY(0); at.t = d.posYaw.xyz;
    M3x4 m = mul(mul(at, rotY(d.posYaw.w)), rotX(d.colorTilt.w));
    float4 c = float4(d.colorTilt.rgb, 0), dark = float4(0.16, 0.16, 0.18, 0);
    device Instance* s = out + u.spheres + i * 3;
    s[0] = part(m, 0, float3(0.3, 0.11, 0.3), c);
    s[1] = part(m, float3(0, 0.045, 0), float3(0.17, 0.1, 0.17), float4(min(c.rgb * 1.3, 1.0), 0));
    s[2] = part(m, float3(0, 0, 0.14), float3(0.075), float4(1, 0.22, 0.16, 1));
    device Instance* q = out + u.cubes + i * 6;
    q[0] = part(mul(m, rotY(M_PI_4_F)), 0, float3(0.62, 0.03, 0.05), dark);
    q[1] = part(mul(m, rotY(-M_PI_4_F)), 0, float3(0.62, 0.03, 0.05), dark);
    device Instance* y = out + u.cylinders + i * 4;
    for (int k = 0; k < 4; ++k) {
        float a = M_PI_4_F + float(k) * M_PI_2_F;
        float3 hub = float3(sin(a) * 0.29, 0.03, cos(a) * 0.29);
        y[k] = part(m, hub, float3(0.04, 0.05, 0.04), dark);
        M3x4 r = rotY(u.spin + float(k) + d.misc.x);
        M3x4 h = rotY(0); h.t = hub + float3(0, 0.03, 0);
        q[2 + k] = part(mul(mul(m, h), r), 0, float3(0.24, 0.008, 0.035), float4(0.85, 0.87, 0.9, 0));
    }
}

// ---- Sky (parkour) -------------------------------------------------------------

struct SkyOut { float4 pos [[position]]; float2 ndc; };
vertex SkyOut sky_vs(uint vid [[vertex_id]]) {
    float2 p = float2(vid == 1 ? 3 : -1, vid == 2 ? 3 : -1);
    SkyOut o; o.pos = float4(p, 1, 1); o.ndc = p; return o;
}
static float cellHash(float2 q) { return fract(sin(dot(q, float2(127.1, 311.7))) * 43758.547); }
static float noise21(float2 p) {
    float2 i = floor(p), f = fract(p);
    f = f * f * (3 - 2 * f);
    return mix(mix(cellHash(i), cellHash(i + float2(1, 0)), f.x), mix(cellHash(i + float2(0, 1)), cellHash(i + 1), f.x), f.y);
}
fragment half4 sky_fs(SkyOut in [[stage_in]], constant FrameU& f [[buffer(0)]]) {
    float3 d = normalize(f.camForward.xyz + f.camRight.xyz * (in.ndc.x / f.proj.z) + f.camUp.xyz * (in.ndc.y / f.proj.w));
    float3 c = mix(f.fog.rgb, float3(0.20, 0.42, 0.80), smoothstep(0.02, 0.75, d.y));
    if (d.y < 0) c = mix(f.fog.rgb, float3(0.72, 0.83, 0.94), smoothstep(0.0, 0.9, -d.y));
    if (kFX > 0) {
        float s = max(dot(d, f.lightDir.xyz), 0.0);
        c += float3(1.0, 0.9, 0.7) * (pow(s, 900.0) * 3.0 + pow(s, 24.0) * 0.12);
        // Clouds above, and a soft sea of them far below.
        float2 p = d.xz / max(abs(d.y), 0.03) * (d.y > 0 ? 1.3 : 2.2) + f.eye.xz * 0.006 + f.params.w * 0.008;
        float v = 0, a = 0.5;
        for (int k = 0; k < (kFX == 2 ? 5 : 3); ++k) { v += a * noise21(p); p = p * 2.03 + 17.0; a *= 0.5; }
        float cover = smoothstep(0.48, 0.78, v) * smoothstep(0.04, 0.3, abs(d.y)) * 0.75;
        c = mix(c, float3(0.98, 0.98, 1.0), cover);
    }
    return half4(half3(c), 0);
}

// ---- Blob shadows under avatars -------------------------------------------

constant float2 kQuad[6] = { float2(-1,-1), float2(1,-1), float2(1,1), float2(-1,-1), float2(1,1), float2(-1,1) };

struct ShadowOut { float4 pos [[position]]; float2 uv; float a [[flat]]; };

vertex ShadowOut shadow_vs(uint vid [[vertex_id]], uint iid [[instance_id]],
                           const device float4* s [[buffer(1)]],
                           constant FrameU& f      [[buffer(2)]]) {
    float2 q = kQuad[vid];
    float4 S = s[iid * 2];                        // x, z, radius, alpha
    float3 wp = float3(S.x + q.x * S.z, s[iid * 2 + 1].x, S.y + q.y * S.z);
    ShadowOut o;
    o.pos = f.viewProj * float4(wp, 1.0);
    o.uv = q;
    o.a = S.w;
    return o;
}

fragment half4 shadow_fs(ShadowOut in [[stage_in]]) {
    float d = length(in.uv);
    float a = (1.0 - smoothstep(0.25, 1.0, d)) * in.a;
    return half4(0.0h, 0.0h, 0.0h, half(a));
}

// ---- Camera-facing text labels (names, statuses, chat bubbles) --------------

struct LabelInst { float4 center; float4 size; };
struct LabelOut  { float4 pos [[position]]; float2 uv; };

vertex LabelOut label_vs(uint vid [[vertex_id]],
                         constant LabelInst& L [[buffer(1)]],
                         constant FrameU& f    [[buffer(2)]]) {
    float2 q = kQuad[vid];
    float up = q.y * 0.5 + 0.5;                   // anchored at bottom center
    float3 wp = L.center.xyz + f.camRight.xyz * (q.x * 0.5 * L.size.x) + f.camUp.xyz * (up * L.size.y);
    LabelOut o;
    o.pos = f.viewProj * float4(wp, 1.0);
    o.uv = float2(q.x * 0.5 + 0.5, 1.0 - up);
    return o;
}

fragment half4 label_fs(LabelOut in [[stage_in]], texture2d<half> tex [[texture(0)]],
                        depth2d<float> scene [[texture(1), function_constant(kOccluded)]],
                        constant float2& size [[buffer(0), function_constant(kOccluded)]]) {
    constexpr sampler s(filter::linear, mip_filter::linear, address::clamp_to_edge);
    if (kOccluded) {     // drawn after the picture is finished, so it compares depths itself
        constexpr sampler near(filter::nearest, address::clamp_to_edge);
        if (in.pos.z > scene.sample(near, in.pos.xy / size) + 1e-5) discard_fragment();
    }
    return tex.sample(s, in.uv);                  // premultiplied alpha
}

// ---- Particles ----------------------------------------------------------------
// Stateless GPU particles: each particle's position, size and color are a pure
// function of (time, emitter, particle index). The CPU uploads only a 64-byte
// description per emitter and never touches individual particles.

struct Emitter { float4 pos; float4 dir; float4 color; float4 misc; };   // pos.w = seed
struct PartU   { float time; uint perEmitter; uint type; uint pad; };
struct PartOut { float4 pos [[position]]; float2 uv; half4 color; float shape [[flat]]; };

static float hash1(uint n) {
    n = (n << 13U) ^ n;
    n = n * (n * n * 15731U + 789221U) + 1376312589U;
    return float(n & 0x7fffffffU) / float(0x7fffffff);
}
static float3 hash3(uint n) { return float3(hash1(n), hash1(n * 1664525u + 1013904223u), hash1(n * 22695477u + 7u)); }

vertex PartOut particle_vs(uint vid [[vertex_id]], uint iid [[instance_id]],
                           const device Emitter* em [[buffer(1)]],
                           constant FrameU& f       [[buffer(2)]],
                           constant PartU& P        [[buffer(3)]]) {
    uint ei = iid / P.perEmitter, i = iid % P.perEmitter;
    Emitter E = em[ei];
    uint seed = uint(E.pos.w);
    uint base = seed * 7919u + i * 131u + 17u;
    float3 o = E.pos.xyz, dir = E.dir.xyz;
    float t = P.time;

    float L = 1.0;
    switch (P.type) {
        case 0: L = 6.0; break;  case 1: L = 1.3; break;  case 2: L = 0.45; break;
        case 3: L = 5.0; break;  case 4: L = 5.0; break;  case 5: L = 0.8; break;  case 7: L = 1.6; break;
        default: L = 4.0; break;
    }
    // Confetti fires in bursts: all particles of one emitter share a cycle.
    float off = P.type == 4 ? hash1(seed) : hash1(base);
    float cyc = t / L + off;
    float age = fract(cyc) * L, u = age / L;
    float3 r = hash3(base ^ (uint(floor(cyc)) * 2654435761u));

    float3 c = o; float size = 0.05; float4 col = float4(1); float shape = 0;
    switch (P.type) {
    case 0: { // fog: billows out of the nozzle, slows, spreads, lingers near the floor
        float3 side = normalize(cross(dir, float3(0, 1, 0)) + 1e-4);
        float3 v0 = dir * (0.9 + 0.7 * r.x) + side * (r.y - 0.5) * 0.7;
        c = o + v0 * (1.0 - exp(-0.55 * age)) / 0.55 + float3(0, 0.05 * age, 0) + (r - 0.5) * 0.5 * u;
        size = mix(0.3, 1.9, sqrt(u));
        c.y = max(c.y, size * 0.25);
        float a = 0.26 * smoothstep(0.0, 0.12, u) * (1.0 - smoothstep(0.55, 1.0, u));
        col = float4(E.color.rgb * a, a);
        break; }
    case 1: { // spark fountain
        float3 v = float3((r.x - 0.5) * 1.3, 3.0 + 1.4 * r.y, (r.z - 0.5) * 1.3);
        c = o + v * age + float3(0, -3.2, 0) * age * age;
        size = c.y < 0.0 ? 0.0 : 0.05 * (1.0 - 0.6 * u);
        float3 hot = mix(float3(1.0, 0.95, 0.7), float3(1.0, 0.35, 0.08), u);
        col = float4(hot * (1.2 - u), 1);
        break; }
    case 2: { // handheld sparkler
        float3 d = normalize(r - 0.5 + 1e-4);
        c = o + d * (1.0 + 0.9 * r.x) * age + float3(0, -1.0, 0) * age * age;
        size = 0.028 * (1.0 - u);
        col = float4(float3(1.0, 0.92, 0.6) * (1.4 - u), 1);
        break; }
    case 3: { // bubbles drift up and wobble, then pop
        float3 v0 = dir * (0.35 + 0.35 * r.x) + float3((r.y - 0.5) * 0.4, 0, (r.z - 0.5) * 0.4);
        c = o + v0 * (1.0 - exp(-age)) + float3(0, (0.18 + 0.12 * r.z) * age, 0)
              + float3(sin(age * 3.0 + r.x * 6.28), 0, cos(age * 2.3 + r.y * 6.28)) * 0.06;
        size = 0.07 + 0.09 * r.z;
        float a = u > 0.96 ? 0.0 : 0.75;
        col = float4(float3(0.85, 0.93, 1.0) * a, a);
        shape = 1;
        break; }
    case 4: { // confetti burst: flies up, flutters down, rests on the floor, fades
        float3 v = float3((r.x - 0.5) * 3.0, 3.5 + 2.5 * r.y, (r.z - 0.5) * 3.0);
        float k = 1.8;
        float decay = (1.0 - exp(-k * age)) / k;
        c = o + float3(v.x * decay, v.y * decay - 0.75 * age, v.z * decay)
              + float3(sin(age * 6.0 + r.x * 20.0), 0, cos(age * 5.0 + r.z * 20.0)) * 0.06;
        c.y = max(c.y, 0.012);
        float flip = abs(sin(age * 9.0 + r.y * 10.0));
        size = 0.055 * (0.3 + 0.7 * flip);
        uint pick = uint(hash1(base) * 6.0);
        float3 pal[6] = { float3(1,0.3,0.4), float3(1,0.85,0.2), float3(0.3,0.8,1), float3(0.5,1,0.4), float3(0.8,0.45,1), float3(1,0.6,0.2) };
        float a = age < 3.6 ? 1.0 - smoothstep(3.0, 3.6, age) : 0.0;
        if (a <= 0.0) size = 0.0;
        col = float4(pal[min(pick, 5u)] * a, a);
        shape = 2;
        break; }
    case 5: { // flames
        float2 disk = (r.xz - 0.5) * 0.38;
        c = o + float3(disk.x * (1.0 - u), 1.1 * age, disk.y * (1.0 - u));
        size = 0.24 * (1.0 - u) + 0.04;
        float3 fl = mix(float3(1.0, 0.8, 0.3), float3(1.0, 0.25, 0.05), u);
        col = float4(fl * (1.0 - u) * 1.1, 1);
        break; }
    case 7: { // teleporter: sparks spiral up around the pad, in the pad's color
        float ang = r.x * 6.2832 + age * (2.4 + 1.6 * r.y);
        float rad = 0.42 * (1.0 - 0.45 * u) * (0.8 + 0.2 * r.z);
        c = o + float3(cos(ang) * rad, u * 1.9, sin(ang) * rad);
        size = 0.05 * (1.0 - u) + 0.012;
        col = float4(E.color.rgb * (1.3 - u), 1);
        break; }
    case 8: { // one-shot burst (misc.x = start time): sparks fly out and fall
        float ba = t - E.misc.x;
        float bu = ba / 0.8;
        float3 rr = hash3(base);
        float3 d = normalize(rr - 0.5 + 1e-4);
        c = o + d * (2.0 + 2.2 * rr.x) * ba + float3(0, -3.5, 0) * ba * ba;
        size = (ba < 0.0 || bu > 1.0) ? 0.0 : 0.055 * (1.0 - bu);
        col = float4(mix(float3(1.0, 0.95, 0.7), E.color.rgb, saturate(bu * 1.5)) * (1.6 - bu), 1);
        break; }
    default: { // smoke
        c = o + float3(sin(age * 0.9 + r.x * 6.0) * 0.15, 0.45 * age, cos(age * 0.7 + r.y * 6.0) * 0.15);
        size = 0.15 + 0.7 * u;
        float a = 0.2 * smoothstep(0.0, 0.2, u) * (1.0 - u);
        col = float4(float3(0.45) * a, a);
        break; }
    }

    float2 q = kQuad[vid];
    float3 wp = c + (f.camRight.xyz * q.x + f.camUp.xyz * q.y) * size;
    PartOut out;
    out.pos = f.viewProj * float4(wp, 1.0);
    out.uv = q;
    out.color = half4(col);
    out.shape = shape;
    return out;
}

fragment half4 particle_fs(PartOut in [[stage_in]]) {
    float d = length(in.uv);
    float a;
    if (in.shape < 0.5) {            // soft round puff / spark
        a = saturate(1.0 - d);
        a *= a;
    } else if (in.shape < 1.5) {     // bubble: thin rim + highlight
        float rim = smoothstep(0.7, 0.95, d);
        float hl = 1.0 - smoothstep(0.0, 0.28, length(in.uv - float2(-0.35, 0.35)));
        a = d > 1.0 ? 0.0 : min(rim * 0.85 + hl * 0.9 + 0.06, 1.0);
    } else {                         // confetti square
        a = 1.0;
    }
    return in.color * half(a);       // premultiplied
}

// ---- After drawing: ambient occlusion, bloom, depth of field -----------------------

struct PostU {
    float2 size;       // of the rendered picture
    float2 target;     // of the window
    float focus;       // meters
    float aperture;    // blur for things infinitely far away, as a fraction of the picture's height
    float nearGuard;   // first person: your own hands stay sharp
    float ao;          // 0 = none
    float bloom;
    float samples;
    float2 pad;
};
constexpr sampler kLinear(filter::linear, address::clamp_to_edge);
constexpr sampler kNearest(filter::nearest, address::clamp_to_edge);

static float metersAt(float z, constant FrameU& f) { return f.proj.y / (z + f.proj.x); }
static float ign(float2 p) { return fract(52.9829189 * fract(dot(p, float2(0.06711056, 0.00583715)))); }

static float3 viewPos(float2 at, depth2d<float> depth, constant FrameU& f) {
    float2 size = float2(depth.get_width(), depth.get_height());
    float2 px = clamp(floor(at * size), 0.0, size - 1);
    float2 uv = (px + 0.5) / size;                       // where that depth was measured, not where we asked
    float d = metersAt(min(depth.read(uint2(px)), 0.99999), f);
    float2 ndc = float2(uv.x * 2 - 1, 1 - uv.y * 2);
    return float3(ndc / f.proj.zw * d, -d);
}

// How closed-in is each spot? Corners and the undersides of things get a little darker.
kernel void ao_cs(depth2d<float> depth [[texture(0)]], texture2d<float, access::write> out [[texture(1)]],
                  constant FrameU& f [[buffer(0)]], constant PostU& p [[buffer(1)]], uint2 id [[thread_position_in_grid]]) {
    float2 px = 1.0 / p.size;
    float2 uv = (float2(id) * 2 + 0.5) * px;
    if (depth.sample(kNearest, uv) >= 1.0) { out.write(float4(1), id); return; }
    float3 P = viewPos(uv, depth, f);
    float3 l = P - viewPos(uv - float2(px.x, 0), depth, f), r = viewPos(uv + float2(px.x, 0), depth, f) - P;
    float3 u = P - viewPos(uv - float2(0, px.y), depth, f), d = viewPos(uv + float2(0, px.y), depth, f) - P;
    if (id.x == 0) l = float3(1e6);                      // off the picture: go by the other side
    if (id.y == 0) u = float3(1e6);
    if (uv.x + px.x > 1) r = float3(1e6);
    if (uv.y + px.y > 1) d = float3(1e6);
    float3 n = normalize(cross(abs(d.z) < abs(u.z) ? d : u, abs(r.z) < abs(l.z) ? r : l));
    const float R = 0.5;
    float reach = min(R * f.proj.w * 0.5 / -P.z, 0.18);         // in picture heights
    float2 aspect = float2(p.size.y / p.size.x, 1);
    int N = int(p.samples);
    float turnBy = ign(float2(id)) * 6.2832, sum = 0;
    for (int i = 0; i < N; ++i) {
        float a = (float(i) + 0.5) / float(N), ang = a * 6.2832 * 3 + turnBy;
        float3 v = viewPos(uv + float2(cos(ang), sin(ang)) * aspect * (a * reach), depth, f) - P;
        float vv = dot(v, v), g = max(R * R - vv, 0.0);
        sum += g * g * g * max((dot(v, n) - 0.012 - 0.0015 * -P.z) / (vv + 0.01), 0.0);
    }
    out.write(float4(max(0.0, 1.0 - sum * 5.0 * p.ao / (pow(R, 6.0) * float(N)) * 0.35)), id);
}

kernel void ao_blur_cs(texture2d<float> in [[texture(0)]], depth2d<float> depth [[texture(1)]], texture2d<float, access::write> out [[texture(2)]],
                       constant FrameU& f [[buffer(0)]], uint2 id [[thread_position_in_grid]]) {
    float2 px = 1.0 / float2(in.get_width(), in.get_height()), uv = (float2(id) + 0.5) * px;
    float d0 = metersAt(depth.sample(kNearest, uv), f), sum = 0, w = 0;
    for (int y = -2; y <= 1; ++y) for (int x = -2; x <= 1; ++x) {
        float2 q = uv + (float2(x, y) + 0.5) * px;
        float k = max(1e-3, 1 - abs(metersAt(depth.sample(kNearest, q), f) - d0) * 6 / max(d0 * 0.25, 1.0));
        sum += k * in.sample(kLinear, q).r; w += k;
    }
    out.write(float4(sum / w), id);
}

// Light that spills: whatever glows, shrunk and blurred a few times, then added back.
kernel void bloom_first_cs(texture2d<float> in [[texture(0)]], texture2d<float, access::write> out [[texture(1)]], uint2 id [[thread_position_in_grid]]) {
    float2 uv = (float2(id) + 0.5) / float2(out.get_width(), out.get_height());
    float4 c = in.sample(kLinear, uv);
    out.write(float4(min(max(c.rgb - 1, 0) + c.rgb * smoothstep(0.55, 1.0, c.a) * 0.55, 4.0), 1), id);
}
kernel void bloom_down_cs(texture2d<float> in [[texture(0)]], texture2d<float, access::write> out [[texture(1)]], uint2 id [[thread_position_in_grid]]) {
    float2 px = 1.0 / float2(in.get_width(), in.get_height()), uv = (float2(id) + 0.5) / float2(out.get_width(), out.get_height());
    float3 c = in.sample(kLinear, uv).rgb * 4;
    for (int k = 0; k < 4; ++k) c += in.sample(kLinear, uv + (float2(k & 1, k >> 1) * 2 - 1) * px).rgb;
    out.write(float4(c / 8, 1), id);
}
kernel void bloom_up_cs(texture2d<float> small [[texture(0)]], texture2d<float> same [[texture(1)]], texture2d<float, access::write> out [[texture(2)]], uint2 id [[thread_position_in_grid]]) {
    float2 px = 1.0 / float2(small.get_width(), small.get_height()), uv = (float2(id) + 0.5) / float2(out.get_width(), out.get_height());
    float3 c = 0;
    for (int y = -1; y <= 1; ++y) for (int x = -1; x <= 1; ++x) c += small.sample(kLinear, uv + float2(x, y) * px).rgb * float((2 - abs(x)) * (2 - abs(y)));
    out.write(float4(same.sample(kNearest, uv).rgb * 0.6 + c / 16 * 0.7, 1), id);
}

// Depth of field. Signed blur radius as a fraction of the picture's height: + behind the focus, - in front.
static float blurAt(float z, constant FrameU& f, constant PostU& p) {
    float d = metersAt(min(z, 0.99999), f);
    float x = clamp(1.0 - p.focus / max(d, 0.02), -1.0, 1.0);
    x = sign(x) * max(abs(x) - 0.04, 0.0);                        // a little depth that's simply sharp
    if (x < 0) x *= mix(1.0, smoothstep(0.75, 1.3, d), p.nearGuard);
    return x * p.aperture;
}
kernel void dof_pre_cs(texture2d<float> color [[texture(0)]], depth2d<float> depth [[texture(1)]], texture2d<float> ao [[texture(2)]],
                       texture2d<float, access::write> out [[texture(3)]],
                       constant FrameU& f [[buffer(0)]], constant PostU& p [[buffer(1)]], uint2 id [[thread_position_in_grid]]) {
    float2 uv = (float2(id) + 0.5) / float2(out.get_width(), out.get_height());
    float4 c = color.sample(kLinear, uv);
    if (p.ao > 0) c.rgb *= mix(ao.sample(kLinear, uv).r, 1.0, c.a);
    out.write(float4(min(c.rgb, 3.0), blurAt(depth.sample(kNearest, uv), f, p)), id);
}
// Every pixel collects light from a disk of neighbors, but only from those blurry enough to reach it.
kernel void dof_cs(texture2d<float> in [[texture(0)]], texture2d<float, access::write> out [[texture(1)]],
                   constant PostU& p [[buffer(1)]], uint2 id [[thread_position_in_grid]]) {
    float2 size = float2(in.get_width(), in.get_height()), uv = (float2(id) + 0.5) / size;
    float4 c0 = in.sample(kNearest, uv);
    float r0 = abs(c0.a) * size.y, maxR = p.aperture * size.y;
    float3 sum = c0.rgb; float total = 1, spill = 0;
    int N = int(p.samples) * 4;
    float turnBy = ign(float2(id)) * 6.2832;
    for (int i = 0; i < N; ++i) {
        float a = sqrt((float(i) + 0.5) / float(N)), r = a * maxR, ang = float(i) * 2.39996 + turnBy;
        float4 s = in.sample(kLinear, uv + float2(cos(ang), sin(ang)) * r / size);
        float rs = abs(s.a) * size.y;
        if (s.a > c0.a) rs = min(rs, r0 * 2);                     // what's behind doesn't smear over what's in front
        float m = smoothstep(r - 1.0, r + 1.0, rs);
        sum += mix(sum / total, s.rgb, m); total += 1;
        if (s.a < 0) spill += m;
    }
    out.write(float4(sum / total, saturate(spill / float(N) * 3)), id);
}

struct FinalOut { float4 pos [[position]]; float2 uv; };
vertex FinalOut final_vs(uint vid [[vertex_id]]) {
    float2 q = float2(vid == 1 ? 3 : -1, vid == 2 ? 3 : -1);
    FinalOut o; o.pos = float4(q, 0, 1); o.uv = float2(q.x * 0.5 + 0.5, 0.5 - q.y * 0.5); return o;
}
fragment half4 final_fs(FinalOut in [[stage_in]], constant FrameU& f [[buffer(0)]], constant PostU& p [[buffer(1)]],
                        texture2d<float> color [[texture(0)]], depth2d<float> depth [[texture(1)]], texture2d<float> ao [[texture(2)]],
                        texture2d<float> bloom [[texture(3)]], texture2d<float> dof [[texture(4)]]) {
    float4 s = color.sample(kLinear, in.uv);
    float3 c = s.rgb;
    if (p.size.y < p.target.y * 0.99) {        // enlarging: put back some of the crispness that costs
        float2 px = 1.0 / p.size;
        float3 a = color.sample(kLinear, in.uv + float2(px.x, 0)).rgb, b = color.sample(kLinear, in.uv - float2(px.x, 0)).rgb;
        float3 d = color.sample(kLinear, in.uv + float2(0, px.y)).rgb, e = color.sample(kLinear, in.uv - float2(0, px.y)).rgb;
        float3 lo = min(c, min(min(a, b), min(d, e))), hi = max(c, max(max(a, b), max(d, e)));
        c = clamp(c + (c - (a + b + d + e) * 0.25) * 0.5, lo, hi);
    }
    if (p.ao > 0) c *= mix(ao.sample(kLinear, in.uv).r, 1.0, s.a);
    if (p.aperture > 0) {
        // A 4×4 average: exactly one tile of the pattern the samples were turned by, so no grain.
        float2 hp = 1.0 / float2(dof.get_width(), dof.get_height());
        float4 b = 0;
        for (int y = -1; y <= 1; y += 2) for (int x = -1; x <= 1; x += 2) b += dof.sample(kLinear, in.uv + float2(x, y) * hp) * 0.25;
        float r = abs(blurAt(depth.sample(kNearest, in.uv), f, p)) * p.size.y;
        c = mix(c, b.rgb, max(smoothstep(0.5, 2.5, r), b.a));
    }
    if (p.bloom > 0) c += bloom.sample(kLinear, in.uv).rgb * p.bloom;
    c = select(c, 0.85 + 0.15 * (1 - exp(-(c - 0.85) / 0.15)), c > 0.85);     // bright things glow instead of clipping
    c += (ign(in.pos.xy) - 0.5) / 255.0;                                       // no banding
    return half4(half3(c), 1);
}
"""
