#include <metal_stdlib>
using namespace metal;

// ---------------------------------------------------------------------------
// Acabado final de libgcam MGC 6.1 (FinishRawHalide, closure c8f684): dehaze,
// curva raw, nitidez de 3 bandas, corrección de aberración cromática, chroma_lut
// (identidad), subida de croma, saturación por luminosidad y dither a 8 bits.
// Port entero (mismas operaciones que la lib), verificado contra la lib emulada:
// 36864/36864 bytes iguales (gcam-ios/MAPA_PIPELINE.md §5.18.z, analisis_rn8p/Etapa3.cs).
//
// Bordes como Halide: solo la entrada se replica y los filtros se calculan en un
// dominio extendido. E: margen 8 px (nitidez: radios 1+2+4); D/C: margen 4 (CA 7×7).
// ---------------------------------------------------------------------------

constant int MF_PE = 8;
constant int MF_PB = 4;

struct MFParams {
    int w, h;           // imagen
    int dw, dh;         // croma a media resolución ((w+1)/2, (h+1)/2)
    int band[3][8];     // por banda: umbral1, umbral2, pend0..2 (Q8), off0..2
    int caK, caMult, caThr;
    int satHi, satLo;   // highlight/shadow_saturation × 4096
};

static inline int mfSrh(int a, int b) { return (a + b + 1) >> 1; }

static inline int2 mfClampT(int2 p, int w, int h) { return clamp(p, int2(0), int2(w - 1, h - 1)); }

// Salida del LTM (0..4095) → histograma de dehaze: cada 4 px y 4 filas, (R+G+B)>>1 tope 255.
kernel void mf_hist(texture2d<ushort, access::read> src [[texture(0)]],
                    device atomic_uint *hist [[buffer(0)]],
                    uint2 gid [[thread_position_in_grid]]) {
    uint2 p = gid * 4;
    if (p.x >= src.get_width() || p.y >= src.get_height()) return;
    uint3 c = uint3(src.read(p).rgb);
    uint v = min(((c.r + c.g + c.b) >> 1) & 0x7fff, 255u);
    atomic_fetch_add_explicit(&hist[v], 1, memory_order_relaxed);
}

// Tono (LUT de dehaze por media) + curva 808, luma/croma. Escribe E (Y0, c1, c2) con margen 8.
static inline int mfMedia(int R, int G, int B) {
    short s = short(R + G + B + 1);
    int sg = int(s) >> 15;
    int a = int(ushort(short(int(s) ^ sg)));
    int q = int((uint(a) * 0x5556u) >> 16);
    short m = short(q ^ sg);
    return min(int(m), 600);
}

kernel void mf_tone(texture2d<ushort, access::read> src [[texture(0)]],
                    texture2d<short, access::write> E [[texture(1)]],
                    constant MFParams &p [[buffer(0)]],
                    device const short *dehaze [[buffer(1)]],
                    device const short *curva [[buffer(2)]],
                    uint2 gid [[thread_position_in_grid]]) {
    if (int(gid.x) >= p.w + 2 * MF_PE || int(gid.y) >= p.h + 2 * MF_PE) return;
    int2 s = mfClampT(int2(gid) - MF_PE, p.w, p.h);
    int3 c = int3(src.read(uint2(s)).rgb);
    int g = dehaze[10923 + mfMedia(c.r, c.g, c.b)];
    int3 o;
    for (int k = 0; k < 3; k++) {
        int v = int(short((c[k] * g + 0x2000) >> 14));
        v = min(v, 4095);
        o[k] = curva[0x8000 + v];
    }
    int Y = min(o.g, 4095);
    int c1 = clamp(o.g - o.r, -4095, 4095), c2 = clamp(o.g - o.b, -4095, 4095);
    E.write(short4(short(Y), short(c1), short(c2), 0), gid);
}

// Desenfoque 1-2-1 con paso s (srhadd), vertical o horizontal, en todo el dominio extendido.
kernel void mf_blur(texture2d<short, access::read> P [[texture(0)]],
                    texture2d<short, access::write> O [[texture(1)]],
                    constant int2 &step [[buffer(0)]],
                    uint2 gid [[thread_position_in_grid]]) {
    int w = int(P.get_width()), h = int(P.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    int2 q = int2(gid);
    int a = P.read(uint2(mfClampT(q - step, w, h))).r;
    int b = P.read(uint2(mfClampT(q + step, w, h))).r;
    int c = P.read(gid).r;
    O.write(short4(short(mfSrh(mfSrh(a, b), c))), gid);
}

// Bajar croma 2×2 (3 taps srhadd, centro 2k) y máximo 2×2 de la luma. D: (c1d, c2d, M2) con margen 4.
kernel void mf_down(texture2d<short, access::read> E [[texture(0)]],
                    texture2d<short, access::write> D [[texture(1)]],
                    constant MFParams &p [[buffer(0)]],
                    uint2 gid [[thread_position_in_grid]]) {
    if (int(gid.x) >= p.dw + 2 * MF_PB || int(gid.y) >= p.dh + 2 * MF_PB) return;
    int ew = p.w + 2 * MF_PE, eh = p.h + 2 * MF_PE;
    int cy = 2 * (int(gid.y) - MF_PB) + MF_PE, cx = 2 * (int(gid.x) - MF_PB) + MF_PE;
    int out[2];
    for (int ch = 0; ch < 2; ch++) {
        int v[3];
        for (int i = 0; i < 3; i++) {
            int x = cx + (i == 0 ? -1 : (i == 1 ? 1 : 0));
            int t = E.read(uint2(mfClampT(int2(x, cy - 1), ew, eh)))[1 + ch];
            int u = E.read(uint2(mfClampT(int2(x, cy + 1), ew, eh)))[1 + ch];
            int m = E.read(uint2(mfClampT(int2(x, cy), ew, eh)))[1 + ch];
            v[i] = mfSrh(mfSrh(t, u), m);
        }
        out[ch] = mfSrh(mfSrh(v[0], v[1]), v[2]);
    }
    // Máximo 2×2 de Y0 (filas 2k, 2k+1), con la luma replicada en los bordes.
    int m2 = -32768;
    for (int a = 0; a < 2; a++) for (int b = 0; b < 2; b++) {
        int2 s = clamp(int2(cx - MF_PE + b, cy - MF_PE + a), int2(0), int2(p.w - 1, p.h - 1)) + MF_PE;
        m2 = max(m2, int(E.read(uint2(s)).r));
    }
    D.write(short4(short(out[0]), short(out[1]), short(m2), 0), gid);
}

static inline int mfLerp16(int sel, int cur, int w) {
    uint a = uint(sel ^ 0x8000) & 0xffff, b = uint(cur ^ 0x8000) & 0xffff;
    uint t = a * uint(w) + b * uint(65535 - w) + 0x8000u;
    return int(short(ushort(((t + (t >> 16)) >> 16) & 0xffff) ^ 0x8000));
}

constant int mfNodo[9] = { -4095, -3071, -2048, -1024, 0, 1024, 2048, 3071, 4095 };

// chroma_lut por defecto (identidad, nodos u/4): interpolación por luma (l == 0: extremo bajo = la croma) y croma.
static inline int mfLut(int c, int m2) {
    int i = c >> 10, f = c - (i << 10);
    int ic = clamp(i, -4, 4);
    int lo = mfNodo[ic + 4], hi = mfNodo[min(4, ic + 1) + 4];
    int l = m2 >> 10, lf = m2 - (l << 10);
    int A = lo, B = hi;
    if (l == 0) { A = c + ((lf * (lo - c)) >> 10); B = c + ((lf * (hi - c)) >> 10); }
    return int(short(A + ((f * (B - A)) >> 10)));
}

// Aberración cromática (ventana 7×7, argmin de M2 → croma menos saturada) + chroma_lut. C: (c1', c2').
kernel void mf_ca(texture2d<short, access::read> D [[texture(0)]],
                  texture2d<short, access::write> C [[texture(1)]],
                  constant MFParams &p [[buffer(0)]],
                  uint2 gid [[thread_position_in_grid]]) {
    int w = int(D.get_width()), h = int(D.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    int y = int(gid.y), x = int(gid.x);
    int best = 0x7fffffff, b1 = 0, b2 = 0, dm = -0x7fffffff;
    for (int yy = y - 3; yy <= y + 3; yy++) {
        int rb = 0x7fffffff, s1 = 0, s2 = 0;
        for (int xx = x - 3; xx <= x + 3; xx++) {
            short4 d = D.read(uint2(mfClampT(int2(xx, yy), w, h)));
            int a = d.b;
            dm = max(dm, a);
            if (a < rb) { rb = a; s1 = d.r; s2 = d.g; }
        }
        if (rb < best) { best = rb; b1 = s1; b2 = s2; }
    }
    short4 d0 = D.read(gid);
    int c1 = d0.r, c2 = d0.g, m2 = d0.b;
    int Mg = abs(c1) + abs(c2), S = abs(b1) + abs(b2);
    int wgt = min(65535, p.caMult * max(dm - m2 - p.caK, 0));
    bool mask = uint(ushort(Mg)) > uint(ushort(S)) && p.caThr > int(short(Mg));
    int o1 = mfLerp16(mask ? b1 : c1, c1, wgt), o2 = mfLerp16(mask ? b2 : c2, c2, wgt);
    C.write(short4(short(mfLut(o1, m2)), short(mfLut(o2, m2)), 0, 0), gid);
}

static inline int mfBanda(constant int *b, int d) {
    int a = abs(d);
    int k = a < b[0] ? 0 : (a < b[1] ? 1 : 2);
    int v = clamp((b[2 + k] * a) >> 8, -32768, 32767) + b[5 + k];
    return d < 0 ? -v : v;
}

// Nitidez, croma subida 2×, RGB, saturación por luminosidad y dither → 8 bits (en una textura float /255).
kernel void mf_final(texture2d<short, access::read> E [[texture(0)]],
                     texture2d<short, access::read> L1 [[texture(1)]],
                     texture2d<short, access::read> L2 [[texture(2)]],
                     texture2d<short, access::read> L3 [[texture(3)]],
                     texture2d<short, access::read> C [[texture(4)]],
                     texture2d<half, access::write> dst [[texture(5)]],
                     constant MFParams &p [[buffer(0)]],
                     device const uchar *dither [[buffer(1)]],
                     uint2 gid [[thread_position_in_grid]]) {
    int x = int(gid.x), y = int(gid.y);
    if (x >= p.w || y >= p.h) return;
    uint2 e = uint2(gid) + uint2(MF_PE);
    int y0 = E.read(e).r, l1 = L1.read(e).r, l2 = L2.read(e).r, l3 = L3.read(e).r;
    int Ys = clamp(l3 + mfBanda(p.band[0], y0 - l1) + mfBanda(p.band[1], l1 - l2) + mfBanda(p.band[2], l2 - l3), 0, 4095);

    int cw = int(C.get_width()), ch = int(C.get_height());
    int m = (y >> 1) + MF_PB, k = (x >> 1) + MF_PB;
    int2 u[2];
    for (int i = 0; i < 2; i++) {
        int kk = k + i;
        int2 a = int2(C.read(uint2(mfClampT(int2(kk, m), cw, ch))).rg);
        if (y & 1) {
            int2 b = int2(C.read(uint2(mfClampT(int2(kk, m + 1), cw, ch))).rg);
            a = (a + b + 1) >> 1;
        }
        u[i] = a;
    }
    int2 uc = (x & 1) == 0 ? u[0] : int2(mfSrh(u[0].x, u[1].x), mfSrh(u[0].y, u[1].y));

    int3 c = int3(clamp(Ys - uc.x, 0, 4095), min(Ys, 4095), clamp(Ys - uc.y, 0, 4095));
    int mx = max(max(c.r, c.g), c.b), mn = min(min(c.r, c.g), c.b);
    int mid = (mx + mn) >> 1;
    int q = ((4095 - mid) * (4095 - mid) * 16) >> 16;
    int f = p.satHi + ((q * (p.satLo - p.satHi)) >> 12);
    int t = dither[(y & 15) * 128 + (x & 127)];
    half3 o;
    for (int i = 0; i < 3; i++) {
        int v = max(((f * (c[i] - mid)) >> 12) + mid, 0);
        o[i] = half(float(min((v + t) >> 4, 255)) / 255.0f);
    }
    dst.write(half4(o, 1.0h), gid);
}
