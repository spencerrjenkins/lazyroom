/// Metal shaders, compiled once at launch (the offline `metal` compiler ships
/// only with full Xcode; runtime compilation takes a few milliseconds).
let kShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct Vertex   { float3 p; float3 n; };
struct Instance { float4x4 model; float4 n0; float4 n1; float4 n2; float4 color; };
struct FrameU   { float4x4 viewProj; float4 lightDir; float4 sky; float4 ground; float4 sun; float4 camRight; float4 camUp; };

// ---- Lit, flat-shaded geometry -------------------------------------------
// All lighting is done per vertex. Each triangle has its own flat normal, so the
// result is identical to per-pixel lighting while the fragment shader does
// nothing but write a color: the cheapest possible pixel work.

struct LitOut { float4 pos [[position]]; half3 color [[flat]]; };

vertex LitOut lit_vs(uint vid [[vertex_id]], uint iid [[instance_id]],
                     const device Vertex*   verts [[buffer(0)]],
                     const device Instance* insts [[buffer(1)]],
                     constant FrameU& f            [[buffer(2)]]) {
    const device Instance& I = insts[iid];
    Vertex V = verts[vid];
    float4 wp = I.model * float4(V.p, 1.0);
    float3 n = normalize(float3x3(I.n0.xyz, I.n1.xyz, I.n2.xyz) * V.n);
    float ndl = max(dot(n, f.lightDir.xyz), 0.0);
    float3 amb = mix(f.ground.rgb, f.sky.rgb, n.y * 0.5 + 0.5);
    float3 c = I.color.rgb * (amb + f.sun.rgb * ndl);
    c = mix(c, I.color.rgb, I.color.a);          // alpha = self-illumination (screens, lamps)
    LitOut o;
    o.pos = f.viewProj * wp;
    o.color = half3(c);
    return o;
}

fragment half4 lit_fs(LitOut in [[stage_in]]) { return half4(in.color, 1.0h); }

// ---- Blob shadows under avatars -------------------------------------------

constant float2 kQuad[6] = { float2(-1,-1), float2(1,-1), float2(1,1), float2(-1,-1), float2(1,1), float2(-1,1) };

struct ShadowOut { float4 pos [[position]]; float2 uv; float a [[flat]]; };

vertex ShadowOut shadow_vs(uint vid [[vertex_id]], uint iid [[instance_id]],
                           const device float4* s [[buffer(1)]],
                           constant FrameU& f      [[buffer(2)]]) {
    float2 q = kQuad[vid];
    float4 S = s[iid];                            // x, z, radius, alpha
    float3 wp = float3(S.x + q.x * S.z, 0.035, S.y + q.y * S.z);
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

fragment half4 label_fs(LabelOut in [[stage_in]], texture2d<half> tex [[texture(0)]]) {
    constexpr sampler s(filter::linear, mip_filter::linear, address::clamp_to_edge);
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
"""
