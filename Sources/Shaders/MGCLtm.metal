#include <metal_stdlib>
using namespace metal;

// ---------------------------------------------------------------------------
// Tono local (LTM) de libgcam MGC 6.1, port de RunHdrAndLcaRaw y sus kernels
// Halide (da6900, db3414, dc0a34, db131c, dbbbb0), cada uno verificado contra la
// lib ejecutada en un emulador (gcam-ios/MAPA_PIPELINE.md §5.13–5.13.4).
//
// Unidades: como en la lib, valores de 0..4095 (blanco de la captura = 4095).
// Las texturas de la pirámide guardan valor/4096 para quedar en rango de half.
// ---------------------------------------------------------------------------

struct MGCParams {
    uint nexp;   // exposiciones sintéticas (1..3)
    uint usa;    // nivel con lcf_lerp_map (lado mayor 84..1349 px)
    uint var;    // nivel con la variante de compresión (lado mayor 10,5..675 px)
    float lcf;   // valor del mapa si no hay mapa (255 sin caras)
    uint mapW;   // lcf_lerp_map de FinishRaw (lado mayor 64); 0 = usar lcf
    uint mapH;
};

// lcf del píxel: el mapa se lleva al tamaño del nivel por vecino más cercano (FUN_00cd49b4):
// src = mín((n/2 + i·m)/n, m − 1).
static inline float mgcLcfAt(constant MGCParams &p, device const uchar *map, int x, int y, int nw, int nh) {
    if (p.mapW == 0) return p.lcf;
    int mw = int(p.mapW), mh = int(p.mapH);
    int sx = min((nw / 2 + x * mw) / nw, mw - 1);
    int sy = min((nh / 2 + y * mh) / nh, mh - 1);
    return float(map[sy * mw + sx]);
}

static inline int2 mgcClamp(int2 p, int w, int h) {
    return clamp(p, int2(0), int2(w - 1, h - 1));
}

// Índice de la lib: (3·máx + mín) / 4 en 0..4095.
static inline float mgcIndex(float3 c) {
    float mx = max(max(c.r, c.g), c.b), mn = min(min(c.r, c.g), c.b);
    return (3.0f * mx + mn) * 0.25f;
}

// LUT de 64 nodos (nodo j = curva[mín(65·j, 4095)]) con interpolación lineal en
// pasos de 64; el índice se recorta a 63·64 como en la lib.
static inline float mgcLut(device const float *nodes, int curve, float x) {
    x = clamp(x, 0.0f, 4032.0f);
    int j = min(int(x) >> 6, 63);
    int j1 = min(j + 1, 63);
    float f = (x - float(j * 64)) / 64.0f;
    return mix(nodes[curve * 64 + j], nodes[curve * 64 + j1], f);
}

// Tonos (0..4095) y pesos (suma 1; el último = 1 − Σ) de las exposiciones sintéticas.
static inline void mgcToneWeight(float x, uint nexp, device const float *nodes,
                                 thread float3 &t, thread float3 &w) {
    t = 0.0f;
    w = 0.0f;
    float ws = 0.0f;
    for (uint k = 0; k < nexp; k++) {
        t[k] = mgcLut(nodes, int(k), x);
        if (k + 1 < nexp) {
            w[k] = mgcLut(nodes, 3 + int(k), x) / 4096.0f;
            ws += w[k];
        } else {
            w[k] = 1.0f - ws;
        }
    }
}

// Ampliación de la lib: par 2g → ¾G(g) + ¼G(g−1); impar 2g+1 → ¾G(g) + ¼G(g+1).
static inline float4 mgcUp(texture2d<float, access::read> g, int x, int y) {
    int w2 = g.get_width(), h2 = g.get_height();
    int gx0 = x >> 1, gy0 = y >> 1;
    int gx1 = (x & 1) == 0 ? gx0 - 1 : gx0 + 1;
    int gy1 = (y & 1) == 0 ? gy0 - 1 : gy0 + 1;
    gx0 = clamp(gx0, 0, w2 - 1); gx1 = clamp(gx1, 0, w2 - 1);
    gy0 = clamp(gy0, 0, h2 - 1); gy1 = clamp(gy1, 0, h2 - 1);
    float4 a = 0.75f * g.read(uint2(gx0, gy0)) + 0.25f * g.read(uint2(gx1, gy0));
    float4 b = 0.75f * g.read(uint2(gx0, gy1)) + 0.25f * g.read(uint2(gx1, gy1));
    return 0.75f * a + 0.25f * b;
}

// Ajuste del Laplaciano fusionado según el nivel (medido en db3414, §5.13.4):
// lcf realza (+20 % con 255) o suaviza (−4 % con 0) el detalle chico (|L| < 290);
// la variante comprime el detalle grande (|L| > 400) a 0,84.
static inline float mgcPost(float L, constant MGCParams &p, float lcf) {
    float a = fabs(L);
    if (p.usa != 0) {
        float k = -0.04f + 0.24f * lcf / 255.0f;
        float t = clamp((290.0f - a) / 132.0f, 0.0f, 1.0f);
        a = a + a * k * t;
    }
    if (p.var != 0 && a > 400.0f) {
        a = max(0.84f * a, 400.0f + (0.84f * 550.0f - 400.0f) / 150.0f * (a - 400.0f));
    }
    return L < 0.0f ? -a : a;
}

constant float kMGCK[4][4] = { { 2, 4, 4, 2 }, { 4, 6, 6, 4 }, { 4, 6, 6, 4 }, { 2, 4, 4, 2 } };

// Imagen (lineal de la captura, blanco = 1) → nivel 1: tonos y pesos reducidos con el
// núcleo 4×4 no separable de la lib sobre los píxeles 2g−1..2g+2 (bordes repetidos).
kernel void mgc_down0(texture2d<half, access::read> src [[texture(0)]],
                      texture2d<float, access::write> gt [[texture(1)]],
                      texture2d<float, access::write> gw [[texture(2)]],
                      constant MGCParams &p [[buffer(0)]],
                      device const float *nodes [[buffer(1)]],
                      uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= gt.get_width() || gid.y >= gt.get_height()) return;
    int w = src.get_width(), h = src.get_height();
    int2 base = int2(gid) * 2 - 1;
    float3 ts = 0.0f, ws = 0.0f;
    for (int dy = 0; dy < 4; dy++) {
        for (int dx = 0; dx < 4; dx++) {
            float3 c = max(float3(src.read(uint2(mgcClamp(base + int2(dx, dy), w, h))).rgb), 0.0f) * 4095.0f;
            float3 t, wv;
            mgcToneWeight(mgcIndex(c), p.nexp, nodes, t, wv);
            float k = kMGCK[dy][dx] / 64.0f;
            ts += k * t;
            ws += k * wv;
        }
    }
    gt.write(float4(ts / 4096.0f, 0.0f), gid);
    gw.write(float4(ws, 0.0f), gid);
}

// Nivel l → l+1 (db3414, parte G).
kernel void mgc_down(texture2d<float, access::read> src [[texture(0)]],
                     texture2d<float, access::write> dst [[texture(1)]],
                     uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    int w = src.get_width(), h = src.get_height();
    int2 base = int2(gid) * 2 - 1;
    float4 acc = 0.0f;
    for (int dy = 0; dy < 4; dy++)
        for (int dx = 0; dx < 4; dx++)
            acc += (kMGCK[dy][dx] / 64.0f) * src.read(uint2(mgcClamp(base + int2(dx, dy), w, h)));
    dst.write(acc, gid);
}

// Tope (dc0a34): F = Σ w·t.
kernel void mgc_top(texture2d<float, access::read> gt [[texture(0)]],
                    texture2d<float, access::read> gw [[texture(1)]],
                    texture2d<float, access::write> c [[texture(2)]],
                    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= c.get_width() || gid.y >= c.get_height()) return;
    c.write(float4(dot(gw.read(gid).rgb, gt.read(gid).rgb)), gid);
}

// Nivel l ≥ 1 hacia arriba (db3414 parte L + db131c):
// C_l = post(Σ_k W_k·(T_k − U(T_l+1,k))) + U(C_l+1).
kernel void mgc_level(texture2d<float, access::read> gt [[texture(0)]],
                      texture2d<float, access::read> gw [[texture(1)]],
                      texture2d<float, access::read> gtUp [[texture(2)]],
                      texture2d<float, access::read> cUp [[texture(3)]],
                      texture2d<float, access::write> c [[texture(4)]],
                      constant MGCParams &p [[buffer(0)]],
                      device const uchar *lcfMap [[buffer(4)]],
                      uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= c.get_width() || gid.y >= c.get_height()) return;
    int x = int(gid.x), y = int(gid.y);
    float3 t = gt.read(gid).rgb * 4096.0f;
    float3 wv = gw.read(gid).rgb;
    float3 ut = mgcUp(gtUp, x, y).rgb * 4096.0f;
    float L = mgcPost(dot(wv, t - ut), p, mgcLcfAt(p, lcfMap, x, y, int(c.get_width()), int(c.get_height())));
    c.write(float4(L / 4096.0f + mgcUp(cUp, x, y).r), gid);
}

// Nivel 0 + salida (da6900 parte L + dbbbb0):
// Y = post(L0) + U(C1); ganancia = máx(1, T(Y)/índice) con T de la curva raw inversa;
// salida = mín(4095, entrada·ganancia), codificada con la curva raw directa.
kernel void mgc_final(texture2d<half, access::read> src [[texture(0)]],
                      texture2d<float, access::read> gt1 [[texture(1)]],
                      texture2d<float, access::read> c1 [[texture(2)]],
                      texture2d<half, access::write> dst [[texture(3)]],
                      constant MGCParams &p [[buffer(0)]],
                      device const float *nodes [[buffer(1)]],
                      device const float *invT [[buffer(2)]],
                      device const float *fwd [[buffer(3)]],
                      device const uchar *lcfMap [[buffer(4)]],
                      uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    int x = int(gid.x), y = int(gid.y);
    float3 c = max(float3(src.read(gid).rgb), 0.0f) * 4095.0f;
    float xi = mgcIndex(c);
    float3 t, wv;
    mgcToneWeight(xi, p.nexp, nodes, t, wv);
    float3 ut = mgcUp(gt1, x, y).rgb * 4096.0f;
    float Y = mgcPost(dot(wv, t - ut), p, mgcLcfAt(p, lcfMap, x, y, int(dst.get_width()), int(dst.get_height()))) + mgcUp(c1, x, y).r * 4096.0f;

    // Tabla T de 4501 entradas (curva inversa extendida hasta 8192).
    float yc = clamp(Y, 0.0f, 4499.999f);
    int i0 = int(yc);
    float tv = mix(invT[i0], invT[i0 + 1], yc - float(i0));
    float gain = xi < 1.0f ? 1.0f : max(1.0f, tv / xi);
    float3 o = min(c * gain, 4095.0f);

    // Curva raw directa por canal (lineal → codificado).
    float3 e;
    for (int k = 0; k < 3; k++) {
        float v = o[k];
        int j = min(int(v), 4094);
        e[k] = mix(fwd[j], fwd[j + 1], v - float(j)) / 4095.0f;
    }
    dst.write(half4(half3(e), 1.0h), gid);
}

// Igual que mgc_final pero deja la salida lineal del LTM (0..4095, entera) para el
// acabado de FinishRawHalide (MGCFinish.metal), que aplica dehaze y la curva raw él mismo.
kernel void mgc_final_lin(texture2d<half, access::read> src [[texture(0)]],
                          texture2d<float, access::read> gt1 [[texture(1)]],
                          texture2d<float, access::read> c1 [[texture(2)]],
                          texture2d<ushort, access::write> dst [[texture(3)]],
                          constant MGCParams &p [[buffer(0)]],
                          device const float *nodes [[buffer(1)]],
                          device const float *invT [[buffer(2)]],
                          device const uchar *lcfMap [[buffer(4)]],
                          uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    int x = int(gid.x), y = int(gid.y);
    float3 c = max(float3(src.read(gid).rgb), 0.0f) * 4095.0f;
    float xi = mgcIndex(c);
    float3 t, wv;
    mgcToneWeight(xi, p.nexp, nodes, t, wv);
    float3 ut = mgcUp(gt1, x, y).rgb * 4096.0f;
    float Y = mgcPost(dot(wv, t - ut), p, mgcLcfAt(p, lcfMap, x, y, int(dst.get_width()), int(dst.get_height()))) + mgcUp(c1, x, y).r * 4096.0f;
    float yc = clamp(Y, 0.0f, 4499.999f);
    int i0 = int(yc);
    float tv = mix(invT[i0], invT[i0 + 1], yc - float(i0));
    float gain = xi < 1.0f ? 1.0f : max(1.0f, tv / xi);
    float3 o = min(c * gain, 4095.0f);
    dst.write(ushort4(ushort3(rint(o)), 0), gid);
}
