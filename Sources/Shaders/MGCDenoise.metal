#include <metal_stdlib>
using namespace metal;

// ---------------------------------------------------------------------------
// Etapas 1-2 de FinishRawHalide (libgcam MGC 6.1, c864e8 + c88654): yuv en 15 bits y
// pirámide de denoise bilateral de 3 niveles (luma blf0/blfL, croma cruzada blfC),
// reconstrucción y vuelta a RGB de 12 bits. Port entero, verificado contra la lib
// emulada (MAPA_PIPELINE.md §5.17.y–z, §5.19; analisis_rn8p/Etapa2.cs, Etapa2E.cs).
//
// La entrada de iCam ya viene con balance y matriz de color de Apple, así que las
// ganancias y la CCM de la lib quedan en identidad (RGB lineal × 4095 = "gained").
// Dominio extendido como Halide: solo la entrada se replica. Márgenes: 48 (completa),
// 24 (media), 12 (cuarto); la pirámide está centrada en los píxeles pares.
// ---------------------------------------------------------------------------

constant int MD_P0 = 48;
constant int MD_P1 = 24;
constant int MD_P2 = 12;

struct MDParams {
    int w, h;
    int k[15];   // A0 B0 cu cv rev0 rev1 rev2 Ac1 Bc1 AL1 BL1 Ac2 Bc2 AL2 BL2 (Ruido2.cs)
};

static inline long mdMinL(long a, long b) { return a < b ? a : b; }
static inline int mdS16(long v) { return int(v < -32768 ? -32768 : (v > 32767 ? 32767 : v)); }
static inline int mdSat32(long v) { return int(v < -2147483648L ? -2147483648L : (v > 2147483647L ? 2147483647L : v)); }
static inline int mdSrh(int a, int b) { return (a + b + 1) >> 1; }
static inline int mdRec(int n) { return n <= 1 ? 32768 : int(rint(32768.0f / float(n))); }
static inline int mdLerp(int res, int c, int r) {
    long ru = long(ushort(short(res)) ^ 0x8000), cu = long(ushort(short(c)) ^ 0x8000);
    long t = ru * (65535 - r) + cu * r + 0x8000;
    return int(short(ushort((((t + (t >> 16)) >> 16) & 0xffff) ^ 0x8000)));
}
static inline short4 mdRd(texture2d<short, access::read> t, int x, int y) {
    int w = int(t.get_width()), h = int(t.get_height());
    return t.read(uint2(clamp(x, 0, w - 1), clamp(y, 0, h - 1)));
}

// gained (× 4095, tope 4095) → yuv 15 bits (Etapa1.Yuv), con la imagen replicada en los bordes.
kernel void md_yuv(texture2d<half, access::read> src [[texture(0)]],
                   texture2d<short, access::write> F [[texture(1)]],
                   constant MDParams &p [[buffer(0)]],
                   uint2 gid [[thread_position_in_grid]]) {
    if (int(gid.x) >= p.w + 2 * MD_P0 || int(gid.y) >= p.h + 2 * MD_P0) return;
    int2 s = clamp(int2(gid) - MD_P0, int2(0), int2(p.w - 1, p.h - 1));
    float3 v = float3(src.read(uint2(s)).rgb);
    int3 g = int3(clamp(rint(v * 4095.0f), 0.0f, 4095.0f));
    int r = (g.r << 3) & 0xffff, gg = (g.g << 3) & 0xffff, b = (g.b << 3) & 0xffff;
    int Y = int(mdMinL((long(gg) * 0xb715 + long(b) * 0x127b + long(r) * 0x3670 + 0x8000) >> 16, 0x7fffL));
    int U = max(mdS16(long(Y) - r), -32767), V = max(mdS16(long(Y) - b), -32767);
    F.write(short4(short(Y), short(U), short(V), 0), gid);
}

// blf_luma nivel 0: 3×3 por pares simétricos (filas y±1 peso 2, fila y peso 1), revert rev0.
kernel void md_blf0(texture2d<short, access::read> F [[texture(0)]],
                    texture2d<short, access::write> L0 [[texture(1)]],
                    constant MDParams &p [[buffer(0)]],
                    uint2 gid [[thread_position_in_grid]]) {
    int w = int(F.get_width()), h = int(F.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    int x = int(gid.x), y = int(gid.y);
    int C = mdRd(F, x, y).r;
    long T = mdSat32(long(p.k[1]) + ((long(C) * p.k[0]) >> 8));
    int wn = 0, ww = 0; long sn = 0, sw = 0;
    for (int it = 0; it < 2; it++) {
        int ya = it == 0 ? y - 1 : y, yb = it == 0 ? y + 1 : y, wt = it == 0 ? 2 : 1;
        for (int dx = -1; dx <= 1; dx++) {
            int a = mdRd(F, x + dx, ya).r, b = mdRd(F, x - dx, yb).r;
            int m = mdSrh(a, b);
            long d = abs(C - m), d2 = d * d;
            if (d2 <= T) { wn += wt; sn += long(wt) * m; }
            if ((d2 >> 2) <= T) { ww += wt; sw += long(wt) * m; }
        }
    }
    int n = wn > 2 ? wn : ww; long s = wn > 2 ? sn : sw;
    n = min(n, 9);
    int res = mdS16((s * mdRec(n) + 0x4000) >> 15);
    L0.write(short4(short(mdLerp(res, C, p.k[4]))), gid);
}

// Bajar 2× (3 taps srhadd, centro par): canal 0 desde A.r, canales 1-2 desde B.gb (o A.gb si B es A).
kernel void md_down(texture2d<short, access::read> A [[texture(0)]],
                    texture2d<short, access::read> B [[texture(1)]],
                    texture2d<short, access::write> O [[texture(2)]],
                    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= O.get_width() || gid.y >= O.get_height()) return;
    int cy = 2 * int(gid.y), cx = 2 * int(gid.x);
    int o[3];
    for (int ch = 0; ch < 3; ch++) {
        int v[3];
        for (int i = 0; i < 3; i++) {
            int x = cx + (i == 0 ? -1 : (i == 1 ? 1 : 0));
            int t, u, m;
            if (ch == 0) { t = mdRd(A, x, cy - 1).r; u = mdRd(A, x, cy + 1).r; m = mdRd(A, x, cy).r; }
            else { t = mdRd(B, x, cy - 1)[ch]; u = mdRd(B, x, cy + 1)[ch]; m = mdRd(B, x, cy)[ch]; }
            v[i] = mdSrh(mdSrh(t, u), m);
        }
        o[ch] = mdSrh(mdSrh(v[0], v[1]), v[2]);
    }
    O.write(short4(short(o[0]), short(o[1]), short(o[2]), 0), gid);
}

// blf_luma de los niveles 1 y 2: pares (a = (r+dy, k+dx), b = (r−dy, k−dx)), peso 1.
static inline int mdBlfL(texture2d<short, access::read> D, int x, int y, int A, int B, int rv, int R, int umbral, int nmax) {
    int C = mdRd(D, x, y).r;
    int T = mdSat32(long(B) + ((long(C) * A) >> 8));
    int wn = 0, ww = 0; long sn = 0, sw = 0;
    for (int dy = -R; dy <= R; dy++) for (int dx = -R; dx <= R; dx++) {
        int a = mdRd(D, x + dx, y + dy).r, b = mdRd(D, x - dx, y - dy).r;
        int m = a + (int(short(mdSrh(a, b) - a)) >> 1);
        long d = abs(C - m); uint d2 = uint(d * d);
        if (T >= int(d2)) { wn++; sn += m; }
        if (T >= int(d2 >> 2)) { ww++; sw += m; }
    }
    int n = wn > umbral ? wn : ww; long s = wn > umbral ? sn : sw;
    n = min(n, nmax);
    int res = mdS16((s * mdRec(n) + 0x4000) >> 15);
    return mdLerp(res, C, rv);
}

// blf_chroma: bilateral cruzado con paso dil, distancia por Y, U·cu y V·cv.
static inline int2 mdBlfC(texture2d<short, access::read> D, int x, int y, int A, int B, int cu, int cv,
                          int dil, int ry, int rx, int umbral, int nmax) {
    short4 c = mdRd(D, x, y);
    int Yc = c.r, Uc = c.g, Vc = c.b;
    int T = mdSat32(long(B) + ((long(Yc) * A) >> 8));
    int nn = 0, nw = 0; long un = 0, vn = 0, uw = 0, vw = 0;
    for (int dy = -ry; dy <= ry; dy++) for (int dx = -rx; dx <= rx; dx++) {
        short4 q = mdRd(D, x + dil * dx, y + dil * dy);
        int Yn = q.r, Un = q.g, Vn = q.b;
        long du = mdMinL(mdMinL((long(abs(Uc - Un)) * cu) >> 8, 65535L), 37837L);
        long dv = mdMinL(mdMinL((long(abs(Vc - Vn)) * cv) >> 8, 65535L), 37837L);
        long dyy = mdMinL(long(ushort(short(Yc - Yn)) == 0 ? 0 : abs(Yc - Yn)), 37837L);
        uint dist = uint(du * du + dyy * dyy + dv * dv);
        if (T >= int(dist)) { nn++; un += Un; vn += Vn; }
        if (T >= int(dist >> 2)) { nw++; uw += Un; vw += Vn; }
    }
    int n = nn > umbral ? nn : nw; long su = nn > umbral ? un : uw, sv = nn > umbral ? vn : vw;
    n = min(n, nmax);
    int rec = mdRec(n);
    return int2(mdS16((su * rec + 0x4000) >> 15), mdS16((sv * rec + 0x4000) >> 15));
}

// Nivel 1 (S1) o 2 (F2): luma con blfL y croma con blfC sobre el nivel bajado D.
kernel void md_blf(texture2d<short, access::read> D [[texture(0)]],
                   texture2d<short, access::write> O [[texture(1)]],
                   constant MDParams &p [[buffer(0)]],
                   constant int &nivel [[buffer(1)]],
                   uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= O.get_width() || gid.y >= O.get_height()) return;
    int x = int(gid.x), y = int(gid.y);
    int L; int2 c;
    if (nivel == 1) {
        L = mdBlfL(D, x, y, p.k[9], p.k[10], p.k[5], 2, 3, 25);
        c = mdBlfC(D, x, y, p.k[7], p.k[8], p.k[2], p.k[3], 2, 1, 2, 1, 15);
    } else {
        L = mdBlfL(D, x, y, p.k[13], p.k[14], p.k[6], 3, 4, 49);
        c = mdBlfC(D, x, y, p.k[11], p.k[12], p.k[2], p.k[3], 2, 2, 4, 2, 45);
    }
    O.write(short4(short(L), short(c.x), short(c.y), 0), gid);
}

// Subida 2× de la diferencia (Etapa2.Recon): par → nodo, impar → srhadd de vecinos.
// Coordenadas de imagen; 'off' = margen del nivel grueso en su textura.
static inline int mdDif(texture2d<short, access::read> G1, texture2d<short, access::read> G2, int ch, int R, int J, int off, bool soloG1) {
    int a = mdRd(G1, J + off, R + off)[ch];
    if (soloG1) return a;
    return mdS16(long(a) - mdRd(G2, J + off, R + off)[ch]);
}
static inline int mdUp(texture2d<short, access::read> G1, texture2d<short, access::read> G2, int ch, int x, int y, int off, bool soloG1) {
    int x2 = x >> 1, y2 = y >> 1;
    if ((y & 1) == 0) {
        return (x & 1) == 0 ? mdDif(G1, G2, ch, y2, x2, off, soloG1)
                            : mdSrh(mdDif(G1, G2, ch, y2, x2, off, soloG1), mdDif(G1, G2, ch, y2, x2 + 1, off, soloG1));
    }
    if ((x & 1) == 0) return mdSrh(mdDif(G1, G2, ch, y2, x2, off, soloG1), mdDif(G1, G2, ch, y2 + 1, x2, off, soloG1));
    int h0 = mdSrh(mdDif(G1, G2, ch, y2, x2, off, soloG1), mdDif(G1, G2, ch, y2, x2 + 1, off, soloG1));
    int h1 = mdSrh(mdDif(G1, G2, ch, y2 + 1, x2, off, soloG1), mdDif(G1, G2, ch, y2 + 1, x2 + 1, off, soloG1));
    return mdSrh(h0, h1);
}

// N1 (media resolución) = S1 + subir(F2 − D2).
kernel void md_n1(texture2d<short, access::read> S1 [[texture(0)]],
                  texture2d<short, access::read> F2 [[texture(1)]],
                  texture2d<short, access::read> D2 [[texture(2)]],
                  texture2d<short, access::write> O [[texture(3)]],
                  uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= O.get_width() || gid.y >= O.get_height()) return;
    int x = int(gid.x) - MD_P1, y = int(gid.y) - MD_P1;
    short4 s = S1.read(gid);
    int o[3];
    for (int ch = 0; ch < 3; ch++) o[ch] = mdS16(long(s[ch]) + mdUp(F2, D2, ch, x, y, MD_P2, false));
    O.write(short4(short(o[0]), short(o[1]), short(o[2]), 0), gid);
}

// Salida: Y = L0 + subir(N1 − Dm); U, V = subir(N1); RGB 12 bits (CCM identidad) → textura lineal 0..1.
kernel void md_final(texture2d<short, access::read> L0 [[texture(0)]],
                     texture2d<short, access::read> N1 [[texture(1)]],
                     texture2d<short, access::read> Dm [[texture(2)]],
                     texture2d<half, access::write> dst [[texture(3)]],
                     constant MDParams &p [[buffer(0)]],
                     uint2 gid [[thread_position_in_grid]]) {
    int x = int(gid.x), y = int(gid.y);
    if (x >= p.w || y >= p.h) return;
    int l0 = L0.read(uint2(gid) + uint2(MD_P0)).r;
    int Y = mdS16(long(l0) + mdUp(N1, Dm, 0, x, y, MD_P1, false));
    int U = mdS16(long(mdUp(N1, Dm, 1, x, y, MD_P1, true)));
    int V = mdS16(long(mdUp(N1, Dm, 2, x, y, MD_P1, true)));
    int R = max(mdS16(long(Y) - U), 0);
    int B = max(mdS16(long(Y) - V), 0);
    int t = mdS16((long(U) * 0x260f + long(V) * 0xcec + 0x4000) >> 15);
    int G = max(mdS16(long(Y) + t), 0);
    // gain map 1,0 ((v·4096 + 0x800) >> 12) y CCM identidad en Q9: (512·v + 0x800) >> 12, tope 0..4095.
    int3 c = int3(R, G, B);
    float3 o;
    for (int i = 0; i < 3; i++) {
        int v = min(int((long(c[i]) * 4096 + 0x800) >> 12), 0x7fff);
        o[i] = float(clamp(int((long(v) * 512 + 0x800) >> 12), 0, 4095)) / 4095.0f;
    }
    dst.write(half4(half3(o), 1.0h), gid);
}
