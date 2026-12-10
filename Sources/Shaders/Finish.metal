#include <metal_stdlib>
using namespace metal;

// Etapas de terminado de la v2: tono local (exposure fusion), píxeles calientes
// (noche/astro) y retrato. Implementación propia; el comportamiento sigue lo
// documentado en gcam-ios/MAPA_PIPELINE.md (secciones 5.10 y 5.11).

constant float3 kLumaF = float3(0.2126f, 0.7152f, 0.0722f);

// Probabilidad de piel (0…1) en sRGB: zona de piel en Cb/Cr (todas las pieles,
// también con luz cálida), sin negros ni blancos.
static inline float skinLikelihood(float3 c) {
    float y = dot(c, kLumaF);
    float cb = (c.b - y) * 0.564f, cr = (c.r - y) * 0.713f;
    float d = (cr - 0.095f) * (cr - 0.095f) / (0.065f * 0.065f) + (cb + 0.085f) * (cb + 0.085f) / (0.07f * 0.07f);
    return exp(-0.5f * d) * smoothstep(0.08f, 0.2f, y) * (1.0f - smoothstep(0.9f, 0.98f, y));
}
constexpr sampler kLinear(coord::normalized, filter::linear, address::clamp_to_edge);

static inline int2 clampXY(int2 p, int w, int h) {
    return clamp(p, int2(0), int2(w - 1, h - 1));
}

static inline float srgbEnc(float x) {
    x = clamp(x, 0.0f, 1.0f);
    return x <= 0.0031308f ? 12.92f * x : 1.055f * pow(x, 1.0f / 2.4f) - 0.055f;
}

static inline float srgbDec(float x) {
    x = clamp(x, 0.0f, 1.0f);
    return x <= 0.04045f ? x / 12.92f : pow((x + 0.055f) / 1.055f, 2.4f);
}

// ---------------------------------------------------------------------------
// Píxeles calientes (noche / astro)
// ---------------------------------------------------------------------------
// Misma regla que el shader de GCam: un canal es "caliente" si supera al
// SEGUNDO máximo de sus vecinos del mismo color por scale·x + offset; se
// reemplaza por la mediana de los 4 vecinos en cruz. Acá corre sobre RGB
// demosaicado (CIRAWFilter), así que los vecinos son los 8 del 3x3 más los 4
// en cruz a distancia 2, por canal.

struct HotPixelParams {
    float scale;
    float offset;
};

static inline float median4(float4 v) {
    float a = min(v.x, v.y), b = max(v.x, v.y);
    float c = min(v.z, v.w), d = max(v.z, v.w);
    // mediana = promedio de los dos del medio
    float lo = max(a, c), hi = min(b, d);
    return 0.5f * (lo + hi);
}

kernel void hot_pixels(texture2d<half, access::read> src [[texture(0)]],
                       texture2d<half, access::write> dst [[texture(1)]],
                       constant HotPixelParams &p [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
    int w = src.get_width(), h = src.get_height();
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    int2 c = int2(gid);
    const int2 offs[12] = { int2(-1,-1), int2(0,-1), int2(1,-1), int2(-1,0), int2(1,0),
                            int2(-1,1), int2(0,1), int2(1,1),
                            int2(0,-2), int2(-2,0), int2(2,0), int2(0,2) };
    float3 n[12];
    for (int i = 0; i < 12; i++) n[i] = float3(src.read(uint2(clampXY(c + offs[i], w, h))).rgb);
    float3 center = float3(src.read(gid).rgb);
    float3 outc = center;
    for (int ch = 0; ch < 3; ch++) {
        float m1 = -100.0f, m2 = -100.0f;
        for (int i = 0; i < 12; i++) {
            float v = n[i][ch];
            if (v > m1) { m2 = m1; m1 = v; }
            else if (v > m2) { m2 = v; }
        }
        if (center[ch] > m2 * p.scale + p.offset) {
            outc[ch] = median4(float4(n[1][ch], n[3][ch], n[4][ch], n[6][ch]));
        }
    }
    dst.write(half4(half3(outc), 1.0h), gid);
}

// ---------------------------------------------------------------------------
// Tono local: exposure fusion con 3 exposiciones sintéticas (hdr_raw.cc)
// ---------------------------------------------------------------------------
// GCam arma exposiciones sintéticas a partir de la imagen fusionada (lineal),
// las tonifica con una curva, calcula un peso por exposición y las fusiona con
// pirámides laplacianas ("LTM using %d synthetic exposures"). Acá: 3 exposiciones
// (ev0 < ev1 < ev2) empaquetadas en .rgb, pesos en .rgb de otra textura.
// El nivel 0 nunca se guarda: se recalcula desde la imagen para no gastar memoria.

struct FusionParams {
    float gain;        // ganancia para volver a la exposición del visor
    float ev0;         // exposición sintética corta (protege luces)
    float ev1;         // media
    float ev2;         // larga (abre sombras)
    float sigma;       // ancho de la campana de "bien expuesto"
    float saturation;
    float blackLevel;  // oscurece un poco el negro (noche/astro)
    float contrast;    // mezcla con una curva S global al final
    uint useLUT;       // 1 = curvas de tono y peso reales de MGC (buffer 1)
};

static inline float softClip(float e) {
    // lineal hasta 0.8, después hombro exponencial hacia 1
    return e < 0.8f ? e : 0.8f + 0.2f * (1.0f - exp(-(e - 0.8f) / 0.2f));
}

static inline float3 synthTones(float y, constant FusionParams &p) {
    float3 e = y * p.gain * exp2(float3(p.ev0, p.ev1, p.ev2));
    return float3(srgbEnc(softClip(e.x)), srgbEnc(softClip(e.y)), srgbEnc(softClip(e.z)));
}

static inline float3 synthWeights(float3 t, constant FusionParams &p) {
    float3 d = t - 0.5f;
    float3 wv = exp(-d * d / (2.0f * p.sigma * p.sigma)) + 1e-4f;
    return wv / (wv.x + wv.y + wv.z);
}

// Curvas de tono y peso reales de libgcam (MGC 6.1): 4096 entradas indexadas por
// la luma lineal de la captura (blanco = 1). lut[i] = tonos, lut[4096 + i] = pesos.
static inline void mgcLookup(float y, device const float4 *lut, thread float3 &t, thread float3 &w) {
    float x = clamp(y, 0.0f, 1.0f) * 4095.0f;
    int i0 = min(int(x), 4095), i1 = min(i0 + 1, 4095);
    float f = x - float(i0);
    t = mix(lut[i0].xyz, lut[i1].xyz, f);
    w = mix(lut[4096 + i0].xyz, lut[4096 + i1].xyz, f);
}

static inline void toneAndWeight(float y, constant FusionParams &p, device const float4 *lut,
                                 thread float3 &t, thread float3 &w) {
    if (p.useLUT != 0) {
        mgcLookup(y, lut, t, w);
    } else {
        t = synthTones(y, p);
        w = synthWeights(t, p);
    }
}

// Imagen lineal (completa) -> nivel 1 de las pirámides de exposiciones y pesos.
// Filtro binomial 4x4 [1 3 3 1]/8 separable.
kernel void fusion_down0(texture2d<half, access::read> src [[texture(0)]],
                         texture2d<float, access::write> e1 [[texture(1)]],
                         texture2d<float, access::write> w1 [[texture(2)]],
                         constant FusionParams &p [[buffer(0)]],
                         device const float4 *lut [[buffer(1)]],
                         uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= e1.get_width() || gid.y >= e1.get_height()) return;
    int w = src.get_width(), h = src.get_height();
    const float k[4] = { 1.0f, 3.0f, 3.0f, 1.0f };
    float3 es = 0.0f, ws = 0.0f;
    int2 base = int2(gid) * 2 - 1;
    for (int dy = 0; dy < 4; dy++) {
        for (int dx = 0; dx < 4; dx++) {
            float kk = k[dx] * k[dy] / 64.0f;
            float y = dot(float3(src.read(uint2(clampXY(base + int2(dx, dy), w, h))).rgb), kLumaF);
            float3 t, wv;
            toneAndWeight(max(y, 0.0f), p, lut, t, wv);
            es += kk * t;
            ws += kk * wv;
        }
    }
    e1.write(float4(es, 0.0f), gid);
    w1.write(float4(ws, 0.0f), gid);
}

kernel void pyr_down(texture2d<float, access::read> src [[texture(0)]],
                     texture2d<float, access::write> dst [[texture(1)]],
                     uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    int w = src.get_width(), h = src.get_height();
    const float k[4] = { 1.0f, 3.0f, 3.0f, 1.0f };
    float4 acc = 0.0f;
    int2 base = int2(gid) * 2 - 1;
    for (int dy = 0; dy < 4; dy++)
        for (int dx = 0; dx < 4; dx++)
            acc += (k[dx] * k[dy] / 64.0f) * src.read(uint2(clampXY(base + int2(dx, dy), w, h)));
    dst.write(acc, gid);
}

// Un nivel i >= 1 de la fusión, de arriba hacia abajo:
// C_i = Σ_k W_i,k · (E_i,k − up(E_i+1,k)) + up(C_i+1). En el tope, C = Σ W·E.
struct FusionLevelParams {
    uint isTop;
};

kernel void fusion_level(texture2d<float, access::read> ei [[texture(0)]],
                         texture2d<float, access::read> wi [[texture(1)]],
                         texture2d<float, access::sample> eUp [[texture(2)]],
                         texture2d<float, access::sample> cUp [[texture(3)]],
                         texture2d<float, access::write> ci [[texture(4)]],
                         constant FusionLevelParams &lp [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
    uint w = ci.get_width(), h = ci.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float3 e = ei.read(gid).rgb;
    float3 wv = wi.read(gid).rgb;
    float c;
    if (lp.isTop != 0) {
        c = dot(wv, e);
    } else {
        float2 uv = (float2(gid) + 0.5f) / float2(w, h);
        float3 lap = e - eUp.sample(kLinear, uv).rgb;
        c = dot(wv, lap) + cUp.sample(kLinear, uv).r;
    }
    ci.write(float4(c), gid);
}

// Nivel 0 + aplicar: luma fusionada (en espacio sRGB) → ganancia por píxel
// sobre el color lineal, saturación, recorte suave y codificación sRGB.
kernel void fusion_apply(texture2d<half, access::read> src [[texture(0)]],
                         texture2d<float, access::sample> e1 [[texture(1)]],
                         texture2d<float, access::sample> c1 [[texture(2)]],
                         texture2d<half, access::write> dst [[texture(3)]],
                         constant FusionParams &p [[buffer(0)]],
                         device const float4 *lut [[buffer(1)]],
                         uint2 gid [[thread_position_in_grid]]) {
    uint w = dst.get_width(), h = dst.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float3 lin = max(float3(src.read(gid).rgb), 0.0f) * p.gain;
    float y = dot(lin, kLumaF);
    float3 t, wv;
    toneAndWeight(y / p.gain, p, lut, t, wv);
    float2 uv = (float2(gid) + 0.5f) / float2(w, h);
    float3 lap = t - e1.sample(kLinear, uv).rgb;
    float yf = clamp(dot(wv, lap) + c1.sample(kLinear, uv).r, 0.0f, 1.0f);

    // Contraste global suave (curva S en espacio sRGB) y negro.
    float s = yf * yf * (3.0f - 2.0f * yf);
    yf = mix(yf, s, p.contrast);
    yf = max(yf - p.blackLevel, 0.0f) / (1.0f - p.blackLevel);

    float target = srgbDec(yf);
    float ratio = y > 1e-6f ? target / y : 0.0f;
    float3 o = lin * ratio;
    float yo = dot(o, kLumaF);
    o = mix(float3(yo), o, p.saturation);
    float m = max(max(o.r, o.g), o.b);
    if (m > 1.0f) {
        float tt = clamp((m - 1.0f) / max(m - yo, 1e-6f), 0.0f, 1.0f);
        o = mix(o, float3(yo), tt);
    }
    dst.write(half4(float4(srgbEnc(o.r), srgbEnc(o.g), srgbEnc(o.b), 1.0f)), gid);
}

// ---------------------------------------------------------------------------
// Cielo nocturno (sky_optimization.cc + sky_luma_denoise de GCam)
// ---------------------------------------------------------------------------
// Dentro del cielo: denoise de luma más fuerte que no borra estrellas (rango
// chico: lo que sobresale mucho del entorno se conserva), quita ruido de color
// y oscurece un poco el fondo para que el cielo quede negro-azulado y no gris.

struct SkyParams {
    float darken;      // 0..1, cuánto oscurecer el fondo del cielo
    float denoise;     // sigma de rango del denoise (en valores sRGB)
    float desaturate;  // 0..1, cuánto croma quitar en el cielo
    float pad;
};

kernel void sky_finish(texture2d<half, access::read> src [[texture(0)]],
                       texture2d<float, access::sample> sky [[texture(1)]],
                       texture2d<half, access::write> dst [[texture(2)]],
                       constant SkyParams &p [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
    int w = dst.get_width(), h = dst.get_height();
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    float3 c = float3(src.read(gid).rgb);
    float m = smoothstep(0.3f, 0.7f, sky.sample(kLinear, (float2(gid) + 0.5f) / float2(w, h)).r);
    if (m < 0.01f) { dst.write(half4(half3(c), 1.0h), gid); return; }

    float y0 = dot(c, kLumaF);
    float ys = 0.0f, ws = 0.0f;
    for (int dy = -3; dy <= 3; dy++) {
        for (int dx = -3; dx <= 3; dx++) {
            float3 s = float3(src.read(uint2(clampXY(int2(gid) + int2(dx, dy), w, h))).rgb);
            float ys1 = dot(s, kLumaF);
            float d = ys1 - y0;
            float wgt = exp(-0.5f * float(dx * dx + dy * dy) / 4.0f) * exp(-0.5f * d * d / (p.denoise * p.denoise));
            ys += wgt * ys1;
            ws += wgt;
        }
    }
    float yd = ys / max(ws, 1e-6f);
    // Estrellas: si el píxel sobresale mucho del promedio local, no se toca su luma.
    float star = smoothstep(2.0f * p.denoise, 4.0f * p.denoise, y0 - yd);
    float yo = mix(yd, y0, star);
    // Oscurecer el fondo (más en lo oscuro, nada en las estrellas).
    yo = yo * (1.0f - p.darken * (1.0f - star) * (1.0f - smoothstep(0.2f, 0.6f, yo)));
    float3 chroma = (c - y0) * (1.0f - p.desaturate);
    float3 o = max(yo + chroma, 0.0f);
    dst.write(half4(half3(mix(c, o, m)), 1.0h), gid);
}

// ---------------------------------------------------------------------------
// Retrato: bokeh de disco + realce de caras (PortraitBrightening)
// ---------------------------------------------------------------------------

struct PortraitParams {
    float maxRadius;      // radio máximo del desenfoque, en píxeles
    float brighten;       // realce de caras (0 = nada)
    uint faceCount;       // hasta 4
    float minBlur;        // desenfoque mínimo del fondo (0…1) cuando hay matte de persona
    float4 faces[4];      // centro x, centro y, radio x, radio y (normalizados, origen arriba-izq.)
};

// matte: 1 = sujeto nítido (alta resolución). amount: cuánto se desenfoca (profundidad).
kernel void portrait_finish(texture2d<half, access::read> src [[texture(0)]],
                            texture2d<float, access::sample> matte [[texture(1)]],
                            texture2d<float, access::sample> amount [[texture(2)]],
                            texture2d<half, access::write> dst [[texture(3)]],
                            constant PortraitParams &p [[buffer(0)]],
                            uint2 gid [[thread_position_in_grid]]) {
    int w = dst.get_width(), h = dst.get_height();
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    float2 size = float2(w, h);
    float2 uv = (float2(gid) + 0.5f) / size;
    float fg = clamp(matte.sample(kLinear, uv).r, 0.0f, 1.0f);
    float3 c = float3(src.read(gid).rgb);

    // Realce de caras: ganancia suave dentro de una elipse algo más grande que la
    // cara, solo sobre el sujeto (si no, ilumina el fondo pegado a la cabeza).
    float boost = 0.0f;
    for (uint i = 0; i < min(p.faceCount, 4u); i++) {
        float4 f = p.faces[i];
        float2 d = (uv - f.xy) / max(f.zw * 1.6f, float2(1e-4f));
        float r = length(d);
        boost = max(boost, 1.0f - smoothstep(0.55f, 1.0f, r));
    }
    boost *= fg;
    // No empujar lo que ya está cerca del blanco (piel con sol directo).
    boost *= 1.0f - smoothstep(0.55f, 0.9f, max(max(c.r, c.g), c.b));
    if (boost > 0.0f && p.brighten > 0.0f) {
        float3 l = float3(srgbDec(c.r), srgbDec(c.g), srgbDec(c.b)) * (1.0f + p.brighten * boost);
        c = float3(srgbEnc(l.r), srgbEnc(l.g), srgbEnc(l.b));
    }

    float bg = 1.0f - fg;
    float amt = max(clamp(amount.sample(kLinear, uv).r, 0.0f, 1.0f), p.minBlur);
    float radius = p.maxRadius * amt;
    if (bg < 0.02f || radius < 0.75f) {
        dst.write(half4(half3(c), 1.0h), gid);
        return;
    }
    // Desenfoque de disco en lineal, con espiral de ángulo dorado. Las muestras que
    // caen sobre el sujeto no cuentan (peso bg³): así el sujeto no se derrama sobre
    // el fondo y no queda un halo claro alrededor. Las altas luces pesan más (bokeh).
    float3 cl = float3(srgbDec(c.r), srgbDec(c.g), srgbDec(c.b));
    float3 acc = cl * (bg * bg * bg);
    float wsum = bg * bg * bg;
    const int N = 72;
    for (int i = 0; i < N; i++) {
        float rr = radius * sqrt((float(i) + 0.5f) / float(N));
        float a = float(i) * 2.39996323f;
        int2 q = clampXY(int2(float2(gid) + rr * float2(cos(a), sin(a))), w, h);
        float sbg = 1.0f - clamp(matte.sample(kLinear, (float2(q) + 0.5f) / size).r, 0.0f, 1.0f);
        float wb = sbg * sbg * sbg;
        if (wb < 1e-4f) continue;
        float3 s = float3(src.read(uint2(q)).rgb);
        float3 sl = float3(srgbDec(s.r), srgbDec(s.g), srgbDec(s.b));
        float lum = dot(sl, kLumaF);
        float wgt = wb * (1.0f + 6.0f * max(lum - 0.7f, 0.0f));
        acc += wgt * sl;
        wsum += wgt;
    }
    float3 blur = wsum > 1e-5f ? acc / wsum : cl;
    float3 o = mix(cl, blur, smoothstep(0.0f, 1.0f, bg));
    dst.write(half4(half3(float3(srgbEnc(o.r), srgbEnc(o.g), srgbEnc(o.b))), 1.0h), gid);
}

// ---------------------------------------------------------------------------
// Look de GCam: contraste local (claridad) y saturación por luminancia, en sRGB.
// ---------------------------------------------------------------------------

struct LookParams {
    float satShadows;     // saturación en sombras
    float satHighlights;  // saturación en luces
    float vibrance;       // 0 = igual para todo; 1 = casi no toca lo ya saturado
    float clarity;        // contraste local en medios tonos
    float4 gains;         // R, G, B × exposición; w = 1 si hay curva
    float4 hueSatA;       // saturación por color: rojo, amarillo, verde, cian
    float4 hueSatB;       // azul, magenta
    float4 hueShiftA;     // tono por color en grados
    float4 hueShiftB;
    float4 extra;         // x = viñeta 0…1, y = vibrance −1…1
};

static float3 rgb2hsv(float3 c) {
    float mx = max(max(c.r, c.g), c.b), mn = min(min(c.r, c.g), c.b), d = mx - mn;
    float h = 0.0f;
    if (d > 1e-5f) {
        if (mx == c.r) h = fmod((c.g - c.b) / d + 6.0f, 6.0f);
        else if (mx == c.g) h = (c.b - c.r) / d + 2.0f;
        else h = (c.r - c.g) / d + 4.0f;
    }
    return float3(h, mx > 1e-5f ? d / mx : 0.0f, mx);
}

static float3 hsv2rgb(float3 hsv) {
    float h = fmod(hsv.x + 6.0f, 6.0f), s = hsv.y, v = hsv.z;
    float3 k = clamp(abs(fmod(h + float3(0.0f, 4.0f, 2.0f), 6.0f) - 3.0f) - 1.0f, 0.0f, 1.0f);
    return v * mix(float3(1.0f), k, s);
}

static float curve33(constant float *curve, float x) {
    float f = clamp(x, 0.0f, 1.0f) * 32.0f;
    int i = min(int(f), 31);
    return mix(curve[i], curve[i + 1], f - float(i));
}

kernel void look(texture2d<half, access::read> src [[texture(0)]],
                 texture2d<float, access::sample> blur [[texture(1)]],
                 texture2d<half, access::write> dst [[texture(2)]],
                 constant LookParams &p [[buffer(0)]],
                 constant float *curve [[buffer(1)]],
                 uint2 gid [[thread_position_in_grid]]) {
    uint w = dst.get_width(), h = dst.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float3 c = clamp(float3(src.read(gid).rgb) * p.gains.rgb, 0.0f, 1.0f);
    if (p.gains.w > 0.5f) {
        c = float3(curve33(curve, c.r), curve33(curve, c.g), curve33(curve, c.b));
    }
    // Saturación y tono por color (los 6 de GCam), con mezcla suave entre vecinos.
    float3 hsv = rgb2hsv(c);
    if (hsv.y > 1e-3f) {
        float sats[6] = { p.hueSatA.x, p.hueSatA.y, p.hueSatA.z, p.hueSatA.w, p.hueSatB.x, p.hueSatB.y };
        float shifts[6] = { p.hueShiftA.x, p.hueShiftA.y, p.hueShiftA.z, p.hueShiftA.w, p.hueShiftB.x, p.hueShiftB.y };
        int i0 = int(floor(hsv.x)) % 6, i1 = (i0 + 1) % 6;
        float t = hsv.x - floor(hsv.x);
        float sm = mix(sats[i0], sats[i1], t), sh = mix(shifts[i0], shifts[i1], t);
        // Vibrance (como CIVibrance): sube más lo poco saturado y casi no toca
        // lo que ya está saturado, así no se queman los colores fuertes.
        float vib = p.extra.y;
        if (abs(sm - 1.0f) > 1e-3f || abs(sh) > 1e-3f || abs(vib) > 1e-3f) {
            hsv.x += sh / 60.0f;
            float s2 = hsv.y * sm;
            s2 *= 1.0f + vib * (1.0f - s2);
            hsv.y = clamp(s2, 0.0f, 1.0f);
            c = hsv2rgb(hsv);
        }
    }
    // Viñeta (modo Leica): caída suave desde el centro, respetando el formato.
    if (p.extra.x > 1e-3f) {
        float2 d = (float2(gid) + 0.5f) / float2(w, h) - 0.5f;
        d.x *= float(w) / float(max(w, h));
        d.y *= float(h) / float(max(w, h));
        float r = length(d) * 1.41421f;
        c *= 1.0f - p.extra.x * smoothstep(0.35f, 1.05f, r);
    }
    float y = dot(c, kLumaF);
    float2 uv = (float2(gid) + 0.5f) / float2(w, h);
    float yb = dot(blur.sample(kLinear, uv).rgb, kLumaF);
    float mid = 4.0f * y * (1.0f - y);
    // Piel protegida (como GCam): menos contraste local y sin saturación extra.
    float sk = skinLikelihood(c);
    float yn = clamp(y + p.clarity * (1.0f - 0.65f * sk) * mid * (y - yb), 0.0f, 1.0f);
    c += yn - y;

    float mx = max(max(c.r, c.g), c.b), mn = min(min(c.r, c.g), c.b);
    float s = mx > 1e-4f ? (mx - mn) / mx : 0.0f;
    float sat = mix(p.satShadows, p.satHighlights, smoothstep(0.2f, 0.8f, yn));
    sat = 1.0f + (sat - 1.0f) * (1.0f - p.vibrance * s);
    sat = mix(sat, min(sat, 1.0f), 0.85f * sk);
    float y2 = dot(c, kLumaF);
    c = clamp(mix(float3(y2), c, sat), 0.0f, 1.0f);
    dst.write(half4(half3(c), 1.0h), gid);
}

// Zoom digital: recorte central 1/zoom y vuelta al tamaño completo (bilineal).
// El RAW Bayer siempre llega con el campo completo del sensor, sin el zoom del visor.
struct ZoomParams { float zoom; };

kernel void zoom_crop(texture2d<half, access::sample> src [[texture(0)]],
                      texture2d<half, access::write> dst [[texture(1)]],
                      constant ZoomParams &p [[buffer(0)]],
                      uint2 gid [[thread_position_in_grid]]) {
    uint w = dst.get_width(), h = dst.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float2 uv = (float2(gid) + 0.5f) / float2(w, h);
    uv = 0.5f + (uv - 0.5f) / p.zoom;
    dst.write(src.sample(kLinear, uv), gid);
}

// Look RN8P (retrato): tono, blancos, color de piel y saturación hacia lo medido
// en los retratos de MGC 6.1. Trabaja en sRGB con Y/Cb/Cr como el analizador.
struct RN8PParams {
    float toneK;
    float whiteCb, whiteCr;
    float skinCb, skinCr;
    float satGlobal, satSkin;
};

kernel void rn8p_match(texture2d<half, access::read> src [[texture(0)]],
                       texture2d<half, access::write> dst [[texture(1)]],
                       constant RN8PParams& p [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    half4 h = src.read(gid);
    float3 c = clamp(float3(h.rgb), 0.0f, 1.0f);
    float sk = skinLikelihood(c);
    float y = dot(c, kLumaF);
    float cb = (c.b - y) * 0.564f, cr = (c.r - y) * 0.713f;
    // Blancos: corrimiento que crece con la luma (los negros quedan negros).
    float wy = clamp(y / 0.83f, 0.0f, 1.0f);
    cb += p.whiteCb * wy;
    cr += p.whiteCr * wy;
    // Piel.
    cb += p.skinCb * sk;
    cr += p.skinCr * sk;
    // Saturación (croma).
    float s = mix(p.satGlobal, p.satSkin, sk);
    cb *= s; cr *= s;
    // Tono sobre la luma.
    float yn = pow(max(y, 0.0f), p.toneK);
    float r = yn + cr / 0.713f;
    float b = yn + cb / 0.564f;
    float g = (yn - 0.2126f * r - 0.0722f * b) / 0.7152f;
    dst.write(half4(half3(clamp(float3(r, g, b), 0.0f, 1.0f)), h.a), gid);
}


// Baja solo la saturación de los colores muy saturados (k = 0…0,5); grises, piel y
// colores suaves casi no cambian. Se usa de día con ganancia alta (ver HDRPlusPipeline).
kernel void chroma_tame(texture2d<half, access::read_write> t [[texture(0)]],
                        constant float &k [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= t.get_width() || gid.y >= t.get_height()) return;
    float4 c = float4(t.read(gid));
    float y = dot(c.rgb, float3(0.299f, 0.587f, 0.114f));
    float3 d = c.rgb - y;
    float C = max(max(fabs(d.r), fabs(d.g)), fabs(d.b));
    float s = 1.0f - k * smoothstep(0.08f, 0.35f, C);
    t.write(half4(half3(y + d * s), half(c.a)), gid);
}

// Sube las sombras del RAW fusionado (lineal) antes del tono local: ganancia 2^p.x
// hasta la luma 2^p.y y se apaga en p.z pasos hacia arriba (p.z ≥ 1,6·p.x: curva
// siempre creciente). Mismo factor en R, G y B: no cambia el color.
kernel void shadow_lift(texture2d<half, access::read_write> t [[texture(0)]],
                        constant float4 &p [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= t.get_width() || gid.y >= t.get_height()) return;
    float4 c = float4(t.read(gid));
    float y = max(dot(c.rgb, float3(0.2126f, 0.7152f, 0.0722f)), 1e-6f);
    float s = smoothstep(0.0f, 1.0f, (log2(y) - p.y) / p.z);
    float g = exp2(p.x * (1.0f - s));
    // Lo que se sube viene casi del negro: ahí un error chico por canal (negro, balance
    // de blancos) se vuelve un tinte azul fuerte. Se le baja el color en proporción a
    // cuánto se subió (subida entera de 2 pasos o más → 30 % del color).
    float lift = (1.0f - s) * min(p.x / 2.0f, 1.0f);
    float3 rgb = c.rgb * g;
    float yl = y * g;
    rgb = yl + (rgb - yl) * (1.0f - 0.35f * lift);
    t.write(half4(half3(max(rgb, 0.0f)), half(c.a)), gid);
}
