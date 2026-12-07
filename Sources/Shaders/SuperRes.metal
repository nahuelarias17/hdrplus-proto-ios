#include <metal_stdlib>
using namespace metal;

// ---------------------------------------------------------------------------
// Zoom por superresolución (el "Super Res Zoom"/SABRE de GCam), con el método publicado
// en Wronski et al. 2019, "Handheld Multi-Frame Super-Resolution": en vez de
// demosaicar cada foto y ampliar, cada píxel Bayer de cada foto de la ráfaga se
// deposita en su posición exacta (con el temblor de la mano como desplazamiento
// subpíxel) sobre la grilla ya ampliada, con un núcleo que se estira a lo largo de
// los bordes. Parámetros de la tabla SABRE de libgcam MGC 6.1 (MAPA_PIPELINE.md §5.14).
// Verificado en CPU con una ráfaga sintética (analisis_rn8p/Srz.cs).
//
// Unidades: los valores Bayer se normalizan a 0..1 (negro → 0, blanco → 1) y se
// multiplican por la ganancia de balance de su canal; los mapas de estructura y
// de robustez trabajan en la raíz de esos valores × 1023 (DN de 10 bits, como GCam).
// ---------------------------------------------------------------------------

struct SRParams {
    float4 black;      // negro por posición del patrón 2×2: (0,0) (1,0) (0,1) (1,1)
    float4 gain;       // ganancia de canal por posición / (blanco − negro)
    int4   chan;       // canal (0 R, 1 G, 2 B) por posición
    uint   sw, sh;     // sensor
    uint   qw, qh;     // grilla de cuadros 2×2
    uint   ow, oh;     // salida (orientación del sensor)
    float2 center;     // posición del sensor que va al centro de la salida
    float  zoom;
    uint   tile;       // tile de alineado (en cuadros)
    uint   gridW, gridH;
    float  frameWeight;
    uint   isBase;
    float  blurThreshold, blurScale;
    // núcleo: (shrink, stretch, clip, base) y (blurred, 1/transition)
    float4 cov1;
    float2 cov2;
    float  greenImpact;
    float  shot, read;  // varianza normalizada = shot·x + read
    float  rejMul, rejThr;
};

constant float kDN = 1023.0f;

static inline float srRaw(texture2d<ushort, access::read> bayer, constant SRParams &p, int x, int y) {
    x = clamp(x, 0, int(p.sw) - 1);
    y = clamp(y, 0, int(p.sh) - 1);
    uint k = uint((y & 1) * 2 + (x & 1));
    return (float(bayer.read(uint2(x, y)).r) - p.black[k]) * p.gain[k];
}

// Varianza del ruido en el dominio raíz de DN, al nivel v (DN).
static inline float srVarSqrt(constant SRParams &p, float vDN) {
    float v = max(vDN, 1.0f);
    float varDN = (p.shot * (v / kDN) + p.read) * kDN * kDN;
    return varDN / (4.0f * v);
}

// Bayer → cuadros: (R, G1, G2, B) en DN·ganancia, y gris (raíz) para alinear.
kernel void sr_quads(texture2d<ushort, access::read> bayer [[texture(0)]],
                     texture2d<float, access::write> quads [[texture(1)]],
                     texture2d<float, access::write> grey [[texture(2)]],
                     constant SRParams &p [[buffer(0)]],
                     uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.qw || gid.y >= p.qh) return;
    float4 rggb = 0.0f;
    float gs = 0.0f;
    bool first = true;
    for (int k = 0; k < 4; k++) {
        int x = int(gid.x) * 2 + (k & 1), y = int(gid.y) * 2 + (k >> 1);
        float v = max(srRaw(bayer, p, x, y), 0.0f) * kDN;
        int c = p.chan[k];
        if (c == 0) rggb.x = v;
        else if (c == 2) rggb.w = v;
        else if (first) { rggb.y = v; first = false; }
        else rggb.z = v;
        gs += sqrt(v);
    }
    quads.write(rggb, gid);
    grey.write(float4(0.25f * gs), gid);
}

constant float kWG[3] = { 0.25f, 0.5f, 0.25f };

// Cuadros → covarianza del núcleo (xx, yy, xy) y guía de color (Y, Co, Cg, desvío).
kernel void sr_maps(texture2d<float, access::read> quads [[texture(0)]],
                    texture2d<float, access::write> cov [[texture(1)]],
                    texture2d<float, access::write> guide [[texture(2)]],
                    constant SRParams &p [[buffer(0)]],
                    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.qw || gid.y >= p.qh) return;
    float sums[9];
    float3 avg = 0.0f, m0 = 0.0f, m1 = 0.0f;
    float gd = 0.0f;
    for (int y = -1; y <= 1; y++) {
        for (int x = -1; x <= 1; x++) {
            int2 q = clamp(int2(gid) + int2(x, y), int2(0), int2(int(p.qw) - 1, int(p.qh) - 1));
            float4 r = sqrt(max(quads.read(uint2(q)), 0.0f));
            float3 rgb = float3(r.x, r.y + r.z, r.w);
            sums[(y + 1) * 3 + x + 1] = 0.25f * (rgb.x + rgb.y + rgb.z);
            float w = kWG[x + 1] * kWG[y + 1];
            avg += rgb * w;
            m0 += rgb;
            m1 += rgb * rgb;
            gd += fabs(r.y - r.z) * w;
        }
    }
    m0 /= 9.0f;
    m1 /= 9.0f;
    float my = 0.25f * (avg.x + avg.y + avg.z);
    float3 mean = float3(my, 0.25f * (-avg.x + avg.y - avg.z), 0.5f * (avg.x - avg.z));
    float sd = sqrt(max(dot(m1 - m0 * m0, float3(1.0f / 9.0f)), 0.0f));
    sd = max(sd, gd);
    float imp = min(p.greenImpact * gd, 1.0f);
    float3 ref = mix(mean, float3(0.5f * avg.y, 0.0f, 0.0f), imp);
    guide.write(float4(ref, sd), gid);

    // Ruido esperado al nivel de la media (raíz de DN).
    float vs = srVarSqrt(p, my * my);
    float nGreen = 0.8f * sqrt(2.0f * vs);
    float nEig = 0.25f * vs;
    gd *= gd / (gd + nGreen);

    float dxx = 0.0f, dyy = 0.0f, dxy = 0.0f;
    for (int y = 0; y < 2; y++) {
        for (int x = 0; x < 2; x++) {
            float dx = sums[(y + 1) * 3 + x + 1] - sums[y * 3 + x];
            float dy = sums[y * 3 + x + 1] - sums[(y + 1) * 3 + x];
            dxx += dx * dx; dyy += dy * dy; dxy += dx * dy;
        }
    }
    dxx *= 0.125f; dyy *= 0.125f; dxy *= 0.125f;
    // Las diferencias son diagonales: se rota 45°.
    float c0 = 0.5f * (dxx + dyy), c1 = 0.5f * (dyy - dxx);
    float sxx = c0 + dxy, syy = c0 - dxy, sxy = c1;
    float tr = sxx + syy, df = sxx - syy;
    float sq = sqrt(max(df * df + 4.0f * sxy * sxy, 0.0f));
    float l1 = 0.5f * (tr + sq), l2 = 0.5f * (tr - sq);
    float2 e1 = float2(1, 0), e2 = float2(0, 1);
    if (fabs(sxy) > 0.0001f) {
        e1 = normalize(float2(sxy, l1 - sxx)) * -sign(sxy);
        e2 = float2(-e1.y, e1.x);
    } else if (sxx < syy) {
        e1 = float2(0, 1); e2 = float2(1, 0);
    }
    float s1 = sqrt(max(l1, 0.0f)), s2 = sqrt(max(l2, 0.0f));
    float l1d = l1 * l1 / (l1 + nEig + 1e-12f);
    float coh = (s1 - s2) / (s1 + s2 + 1e-6f);
    float str = sqrt(max(l1d, 0.0f));

    float blur = clamp(1.0f - (max(str, gd) - p.cov1.z) * p.cov2.y, 0.0f, 1.0f);
    float base = p.cov1.w;
    float sv1 = mix(mix(base, p.cov1.x, min(coh, str * 5.0f)), p.cov2.x, blur);
    float sv2 = mix(mix(base, p.cov1.y, coh), p.cov2.x, blur);
    float a = sv1 * sv1, b = sv2 * sv2;
    float xx = e1.x * e1.x * a + e1.y * e1.y * b;
    float yy = e2.x * e2.x * a + e2.y * e2.y * b;
    float xy = e1.x * e2.x * a + e1.y * e2.y * b;
    cov.write(float4(xx, yy, xy, 0.0f), gid);
}

// Refinado subpíxel del alineado: parábola sobre el costo L2 en ±1 cuadro.
kernel void sr_refine(texture2d<float, access::read> refT [[texture(0)]],
                      texture2d<float, access::read> altT [[texture(1)]],
                      device const int2 *offs [[buffer(0)]],
                      device float2 *flow [[buffer(1)]],
                      constant SRParams &p [[buffer(2)]],
                      uint2 t [[thread_position_in_grid]]) {
    if (t.x >= p.gridW || t.y >= p.gridH) return;
    int w = int(p.qw), h = int(p.qh), ts = int(p.tile);
    int2 o = offs[t.y * p.gridW + t.x];
    float c[3][3];
    for (int dy = -1; dy <= 1; dy++) {
        for (int dx = -1; dx <= 1; dx++) {
            float s = 0.0f;
            for (int y = 0; y < ts; y++) {
                for (int x = 0; x < ts; x++) {
                    int2 a = clamp(int2(t) * ts + int2(x, y), int2(0), int2(w - 1, h - 1));
                    int2 b = clamp(a + o + int2(dx, dy), int2(0), int2(w - 1, h - 1));
                    float d = refT.read(uint2(a)).r - altT.read(uint2(b)).r;
                    s += d * d;
                }
            }
            c[dy + 1][dx + 1] = s;
        }
    }
    float fx = 0.0f, fy = 0.0f;
    float ddx = c[1][0] - 2.0f * c[1][1] + c[1][2];
    float ddy = c[0][1] - 2.0f * c[1][1] + c[2][1];
    if (ddx > 1e-9f) fx = clamp((c[1][0] - c[1][2]) / (2.0f * ddx), -0.5f, 0.5f);
    if (ddy > 1e-9f) fy = clamp((c[0][1] - c[2][1]) / (2.0f * ddy), -0.5f, 0.5f);
    // Píxeles del sensor.
    flow[t.y * p.gridW + t.x] = 2.0f * (float2(o) + float2(fx, fy));
}

// Flujo (píxeles del sensor) en una posición del sensor: bilineal entre centros de tile.
static inline float2 srFlow(device const float2 *flow, constant SRParams &p, float2 s) {
    float2 t = s / (2.0f * float(p.tile)) - 0.5f;
    t = clamp(t, float2(0.0f), float2(float(p.gridW) - 1.001f, float(p.gridH) - 1.001f));
    int2 i0 = int2(t);
    int2 i1 = min(i0 + 1, int2(int(p.gridW) - 1, int(p.gridH) - 1));
    float2 f = t - float2(i0);
    float2 a = mix(flow[i0.y * p.gridW + i0.x], flow[i0.y * p.gridW + i1.x], f.x);
    float2 b = mix(flow[i1.y * p.gridW + i0.x], flow[i1.y * p.gridW + i1.x], f.x);
    return mix(a, b, f.y);
}

// Lectura bilineal de un mapa por cuadros en coordenadas de cuadro (centros en i + 0,5).
static inline float4 srQuadSample(texture2d<float, access::read> t, float2 q) {
    float2 c = clamp(q - 0.5f, float2(0.0f), float2(float(t.get_width()) - 1.001f, float(t.get_height()) - 1.001f));
    uint2 i0 = uint2(c);
    uint2 i1 = min(i0 + 1, uint2(t.get_width() - 1, t.get_height() - 1));
    float2 f = c - float2(i0);
    float4 a = mix(t.read(i0), t.read(uint2(i1.x, i0.y)), f.x);
    float4 b = mix(t.read(uint2(i0.x, i1.y)), t.read(i1), f.x);
    return mix(a, b, f.y);
}

static inline float srMirror(float v, float lo, float hi) {
    if (v < lo) v = 2.0f * lo - v;
    if (v > hi) v = 2.0f * hi - v;
    return clamp(v, lo, hi);
}

// Robustez: compara la guía del base con la del cuadro alineado (filtrado tipo Wiener
// de la diferencia con el ruido esperado). Escribe 1 − peso (se dilata después).
kernel void sr_robust(texture2d<float, access::read> refG [[texture(0)]],
                      texture2d<float, access::read> altG [[texture(1)]],
                      texture2d<float, access::write> rej [[texture(2)]],
                      device const float2 *flow [[buffer(0)]],
                      constant SRParams &p [[buffer(1)]],
                      uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.qw || gid.y >= p.qh) return;
    float2 s = float2(gid) * 2.0f + 1.0f;
    float2 ps = s + srFlow(flow, p, s);
    ps.x = srMirror(ps.x, 1.0f, float(p.sw) - 1.0f);
    ps.y = srMirror(ps.y, 1.0f, float(p.sh) - 1.0f);
    float4 r = refG.read(gid);
    float4 a = srQuadSample(altG, ps * 0.5f);
    float vs = srVarSqrt(p, r.x * r.x);
    float sd = max(min(r.w, a.w), sqrt(0.25f * vs));
    float3 nv = 2.0f * 0.140625f * vs * float3(0.25f, 0.25f, 0.5f);
    float3 d2 = (a.xyz - r.xyz) * (a.xyz - r.xyz);
    d2 *= d2 / (d2 + nv);
    float dist = (d2.x + d2.y + d2.z) / (sd * sd) * p.rejMul;
    float w = exp2(min(-dist + p.rejThr, 0.0f));
    rej.write(float4(1.0f - w), gid);
}

// Dilatación del rechazo (12 vecinos / 3, como GCam) → peso del cuadro.
constant int2 kTaps[12] = { int2(-1, -1), int2(0, -1), int2(1, -1), int2(-1, 0), int2(0, 0), int2(1, 0),
                            int2(-1, 1), int2(0, 1), int2(1, 1), int2(2, 0), int2(0, 2), int2(2, 1) };

kernel void sr_dilate(texture2d<float, access::read> rej [[texture(0)]],
                      texture2d<float, access::write> wgt [[texture(1)]],
                      constant SRParams &p [[buffer(0)]],
                      uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.qw || gid.y >= p.qh) return;
    float s = 0.0f;
    for (int k = 0; k < 12; k++) {
        int2 q = clamp(int2(gid) + kTaps[k], int2(0), int2(int(p.qw) - 1, int(p.qh) - 1));
        s += rej.read(uint2(q)).r;
    }
    wgt.write(float4(clamp(1.0f - s / 3.0f, 0.0f, 1.0f)), gid);
}

// Acumulación de un cuadro sobre la grilla ampliada: cada píxel Bayer a ±1,5 px de la
// posición pedida suma con el núcleo anisótropo exp2(−½ dᵀ C d).
kernel void sr_accum(texture2d<ushort, access::read> bayer [[texture(0)]],
                     texture2d<float, access::read> cov [[texture(1)]],
                     texture2d<float, access::read> wgt [[texture(2)]],
                     device float4 *accC [[buffer(0)]],
                     device float4 *accW [[buffer(1)]],
                     device const float2 *flow [[buffer(2)]],
                     constant SRParams &p [[buffer(3)]],
                     uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.ow || gid.y >= p.oh) return;
    uint idx = gid.y * p.ow + gid.x;
    float2 z = p.center + (float2(gid) + 0.5f - 0.5f * float2(p.ow, p.oh)) / p.zoom;
    float fw = p.frameWeight;
    float2 ps = z;
    if (p.isBase == 0) {
        ps += srFlow(flow, p, z);
        fw *= srQuadSample(wgt, z * 0.5f).r;
    }
    ps.x = srMirror(ps.x, 1.0f, float(p.sw) - 1.0f);
    ps.y = srMirror(ps.y, 1.0f, float(p.sh) - 1.0f);
    float3 C = srQuadSample(cov, ps * 0.5f).xyz;
    float4 prevW = accW[idx];
    if (p.isBase != 0 && prevW.y < p.blurThreshold) C *= p.blurScale;
    if (fw <= 0.0f) return;

    float3 sc = 0.0f, sw = 0.0f;
    int i0 = int(floor(ps.x - 2.0f)), j0 = int(floor(ps.y - 2.0f));
    for (int j = j0; j <= j0 + 4; j++) {
        for (int i = i0; i <= i0 + 4; i++) {
            if (i < 0 || j < 0 || i >= int(p.sw) || j >= int(p.sh)) continue;
            float2 d = float2(i, j) + 0.5f - ps;
            if (max(fabs(d.x), fabs(d.y)) > 1.5f) continue;
            float dist = d.x * d.x * C.x + d.y * d.y * C.y + 2.0f * C.z * d.x * d.y;
            float w = exp2(-0.5f * dist) + 0.00005f;
            uint k = uint((j & 1) * 2 + (i & 1));
            int c = p.chan[k];
            float v = srRaw(bayer, p, i, j);
            if (c == 0) { sc.x += w * v; sw.x += w; }
            else if (c == 1) { sc.y += w * v; sw.y += w; }
            else { sc.z += w * v; sw.z += w; }
        }
    }
    accC[idx] += float4(sc * fw, 0.0f);
    accW[idx] = prevW + float4(sw * fw, 0.0f);
}

// Normalización → imagen (RGB de cámara con balance, 1 = blanco del canal verde).
kernel void sr_normalize(device const float4 *accC [[buffer(0)]],
                         device const float4 *accW [[buffer(1)]],
                         texture2d<float, access::write> dst [[texture(0)]],
                         constant SRParams &p [[buffer(2)]],
                         uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.ow || gid.y >= p.oh) return;
    uint idx = gid.y * p.ow + gid.x;
    float3 c = accC[idx].xyz, w = accW[idx].xyz;
    float3 o = c / max(w, float3(1e-8f));
    float ok = min(min(w.x, w.y), w.z) > 1e-6f ? 1.0f : 0.0f;
    dst.write(float4(o, ok), gid);
}

// ---- colocación en la imagen final (orientación y color de iCam) ----
struct SRPlace {
    float4 m0, m1, m2;   // color: salida_c = dot(m_c.xyz, rgb) + m_c.w
    int2 r0, r1;         // vector en la salida = (dot(r0, s), dot(r1, s)) con s en ejes del sensor
    uint W, H;           // imagen final
    uint sw, sh;         // grilla S (ejes del sensor)
    float zoom;
    float3 clip;         // valor de saturación por canal en S
    uint blocks;         // pares: lado de la grilla de bloques
};

// Pasa un vector de la salida a ejes del sensor (R es una rotación/espejo entera: R⁻¹ = Rᵀ).
static inline float2 srToSensor(constant SRPlace &q, float2 v) {
    return float2(float(q.r0.x) * v.x + float(q.r1.x) * v.y, float(q.r0.y) * v.x + float(q.r1.y) * v.y);
}

static inline float4 srSampleS(texture2d<float, access::read> S, float2 pos) {
    float2 c = clamp(pos - 0.5f, float2(0.0f), float2(float(S.get_width()) - 1.001f, float(S.get_height()) - 1.001f));
    uint2 i0 = uint2(c);
    uint2 i1 = min(i0 + 1, uint2(S.get_width() - 1, S.get_height() - 1));
    float2 f = c - float2(i0);
    return mix(mix(S.read(i0), S.read(uint2(i1.x, i0.y)), f.x), mix(S.read(uint2(i0.x, i1.y)), S.read(i1), f.x), f.y);
}

constexpr sampler kSRLinear(coord::normalized, address::clamp_to_edge, filter::linear);

// Pares (S, referencia) promediados por bloque para ajustar el color.
kernel void sr_pairs(texture2d<float, access::read> S [[texture(0)]],
                     texture2d<half, access::sample> ref [[texture(1)]],
                     device float4 *out [[buffer(0)]],
                     constant SRPlace &q [[buffer(1)]],
                     uint2 gid [[thread_position_in_grid]]) {
    uint n = q.blocks;
    if (gid.x >= n || gid.y >= n) return;
    float3 ss = 0.0f, rs = 0.0f;
    float bad = 0.0f;
    for (int y = 0; y < 4; y++) {
        for (int x = 0; x < 4; x++) {
            float2 o = (float2(gid) + (float2(x, y) + 0.5f) / 4.0f) / float(n) * float2(q.W, q.H);
            float2 v = o - 0.5f * float2(q.W, q.H);
            float4 s = srSampleS(S, srToSensor(q, v) + 0.5f * float2(q.sw, q.sh));
            float2 uv = (0.5f * float2(q.W, q.H) + v / q.zoom) / float2(q.W, q.H);
            float3 r = float3(ref.sample(kSRLinear, uv).rgb);
            if (s.w < 0.5f || any(s.xyz > 0.92f * q.clip) || any(r > 0.95f)) bad = 1.0f;
            ss += s.xyz;
            rs += r;
        }
    }
    uint i = gid.y * n + gid.x;
    out[i * 2] = float4(ss / 16.0f, bad);
    out[i * 2 + 1] = float4(rs / 16.0f, 0.0f);
}

kernel void sr_place(texture2d<float, access::read> S [[texture(0)]],
                     texture2d<half, access::sample> ref [[texture(1)]],
                     texture2d<half, access::write> dst [[texture(2)]],
                     constant SRPlace &q [[buffer(0)]],
                     uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= q.W || gid.y >= q.H) return;
    float2 v = float2(gid) + 0.5f - 0.5f * float2(q.W, q.H);
    float4 s = srSampleS(S, srToSensor(q, v) + 0.5f * float2(q.sw, q.sh));
    float3 rgb = float3(dot(q.m0.xyz, s.xyz) + q.m0.w, dot(q.m1.xyz, s.xyz) + q.m1.w, dot(q.m2.xyz, s.xyz) + q.m2.w);
    float2 uv = (0.5f * float2(q.W, q.H) + v / q.zoom) / float2(q.W, q.H);
    float3 r = float3(ref.sample(kSRLinear, uv).rgb);
    // Luces saturadas (o sin muestras): ahí manda la referencia de Apple, que las reconstruye.
    float sat = max(max(s.x / q.clip.x, s.y / q.clip.y), s.z / q.clip.z);
    float t = s.w < 0.5f ? 1.0f : smoothstep(0.88f, 0.97f, sat);
    dst.write(half4(half3(mix(max(rgb, 0.0f), r, t)), 1.0h), gid);
}
