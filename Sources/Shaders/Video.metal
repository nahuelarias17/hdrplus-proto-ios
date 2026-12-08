#include <metal_stdlib>
using namespace metal;

// Video nocturno, panorama y photo sphere.

constant float3 kLumaV = float3(0.2126f, 0.7152f, 0.0722f);
constexpr sampler kLin(coord::normalized, filter::linear, address::clamp_to_edge);

static inline float3 dec3(float3 c) { return pow(max(c, 0.0f), 2.2f); }
static inline float3 enc3(float3 c) { return pow(clamp(c, 0.0f, 1.0f), 1.0f / 2.2f); }

// ---------------------------------------------------------------------------
// Video nocturno: denoise temporal recursivo con detección de movimiento,
// denoise espacial suave y ganancia + tono para levantar la escena.
// ---------------------------------------------------------------------------
struct NightVideoParams {
    float temporal;   // peso máximo del historial (0..0.95)
    float gain;       // ganancia lineal
    float noise;      // umbral de movimiento (diferencia en sRGB)
    uint first;       // 1 en el primer frame
};

kernel void night_video(texture2d<half, access::read> cur [[texture(0)]],
                        texture2d<half, access::read> hist [[texture(1)]],
                        texture2d<half, access::write> histOut [[texture(2)]],
                        texture2d<half, access::write> outFrame [[texture(3)]],
                        constant NightVideoParams &p [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
    uint w = cur.get_width(), h = cur.get_height();
    if (gid.x >= w || gid.y >= h) return;
    // Promedio 3x3 del frame actual (denoise espacial leve) para comparar con el historial.
    float3 c = float3(cur.read(gid).rgb);
    float3 avg = 0.0f;
    for (int dy = -1; dy <= 1; dy++)
        for (int dx = -1; dx <= 1; dx++) {
            uint2 q = uint2(clamp(int2(gid) + int2(dx, dy), int2(0), int2(w - 1, h - 1)));
            avg += float3(cur.read(q).rgb);
        }
    avg /= 9.0f;
    float3 cs = mix(c, avg, 0.5f);
    float3 hv = float3(hist.read(gid).rgb);
    float d = abs(dot(avg - hv, kLumaV));
    float a = p.first != 0 ? 0.0f : p.temporal * exp(-d * d / (2.0f * p.noise * p.noise));
    float3 acc = mix(cs, hv, a);
    histOut.write(half4(half3(acc), 1.0h), gid);

    float3 lin = dec3(acc) * p.gain;
    float y = dot(lin, kLumaV);
    float yt = y / (1.0f + y * 0.6f) * 1.6f;     // hombro suave
    float3 o = y > 1e-6f ? lin * (yt / y) : lin;
    outFrame.write(half4(half3(enc3(o)), 1.0h), gid);
}

// ---------------------------------------------------------------------------
// Panorama / Photo Sphere
// ---------------------------------------------------------------------------

// Guarda un frame de cámara (cualquier tamaño) en una capa del arreglo de keyframes.
kernel void stitch_store(texture2d<float, access::sample> src [[texture(0)]],
                         texture2d_array<half, access::write> dst [[texture(1)]],
                         constant uint &slice [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
    uint w = dst.get_width(), h = dst.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float2 uv = (float2(gid) + 0.5f) / float2(w, h);
    dst.write(half4(src.sample(kLin, uv)), gid, slice);
}

struct StitchParams {
    uint mode;          // 0 = cilíndrico (panorama), 1 = equirectangular (photo sphere)
    uint frameCount;
    float focal;        // en píxeles del keyframe
    float thetaMin;     // panorama: ángulo del borde izquierdo
    float3 right;       // base del mundo (referencia CoreMotion)
    float3 up;
    float3 fwd;
};

struct FrameRotation {
    float3 r0;          // filas: ejes del dispositivo expresados en la referencia
    float3 r1;
    float3 r2;
};

kernel void stitch_render(texture2d_array<float, access::sample> frames [[texture(0)]],
                          texture2d<half, access::write> dst [[texture(1)]],
                          constant StitchParams &p [[buffer(0)]],
                          constant FrameRotation *rot [[buffer(1)]],
                          uint2 gid [[thread_position_in_grid]]) {
    uint W = dst.get_width(), H = dst.get_height();
    if (gid.x >= W || gid.y >= H) return;
    float fw = float(frames.get_width()), fh = float(frames.get_height());
    float3 d;
    if (p.mode == 0) {
        float th = p.thetaMin + (float(gid.x) + 0.5f) / p.focal;
        float hh = (float(H) * 0.5f - (float(gid.y) + 0.5f)) / p.focal;
        d = normalize(sin(th) * p.right + hh * p.up + cos(th) * p.fwd);
    } else {
        float lon = ((float(gid.x) + 0.5f) / float(W)) * 2.0f * M_PI_F - M_PI_F;
        float lat = M_PI_2_F - ((float(gid.y) + 0.5f) / float(H)) * M_PI_F;
        d = cos(lat) * sin(lon) * p.right + sin(lat) * p.up + cos(lat) * cos(lon) * p.fwd;
    }
    float3 acc = 0.0f;
    float ws = 0.0f;
    for (uint i = 0; i < p.frameCount; i++) {
        FrameRotation r = rot[i];
        float3 v = float3(dot(r.r0, d), dot(r.r1, d), dot(r.r2, d));
        float z = -v.z;                       // la cámara mira hacia -z del dispositivo
        if (z < 0.05f) continue;
        float px = p.focal * v.x / z + fw * 0.5f;
        float py = fh * 0.5f - p.focal * v.y / z;
        if (px < 0.0f || py < 0.0f || px >= fw || py >= fh) continue;
        float edge = min(min(px, fw - px), min(py, fh - py)) / (0.2f * min(fw, fh));
        float wgt = clamp(edge, 0.0f, 1.0f);
        wgt = wgt * wgt + 1e-4f;
        acc += wgt * frames.sample(kLin, float2(px / fw, py / fh), i).rgb;
        ws += wgt;
    }
    float3 o = ws > 0.0f ? acc / ws : float3(0.0f);
    dst.write(half4(half3(o), 1.0h), gid);
}

// ---------------------------------------------------------------------------
// Zoom mágico: recorte central 1/zoom de un cuadro YUV 4:2:0 (rango de video,
// BT.709) y reescalado a la salida en RGB. 2×2 muestras bilineales por píxel de
// salida: antialiasing al reducir 4K → 1080p y escala sub-píxel (fluido).
// ---------------------------------------------------------------------------
struct DollyParams {
    float zoom;
    uint flip;     // 1 = girar 180° (teléfono horizontal hacia el otro lado)
    float band;    // alto visible (franjas de cine 2.39:1); 1 = sin franjas
    float2 center; // centro del recorte en la imagen orientada (0…1, y hacia abajo)
};

kernel void dolly_yuv(texture2d<float, access::sample> lumaTex [[texture(0)]],
                      texture2d<float, access::sample> chromaTex [[texture(1)]],
                      texture2d<float, access::write> dst [[texture(2)]],
                      constant DollyParams &p [[buffer(0)]],
                      uint2 gid [[thread_position_in_grid]]) {
    uint w = dst.get_width(), h = dst.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float2 uv = (float2(gid) + 0.5f) / float2(w, h);
    if (abs(uv.y - 0.5f) > p.band * 0.5f) {
        dst.write(float4(0.0f, 0.0f, 0.0f, 1.0f), gid);
        return;
    }
    float2 c = p.center + (uv - 0.5f) / p.zoom;
    if (p.flip != 0) c = 1.0f - c;
    float2 step = (1.0f / float2(w, h)) / p.zoom;
    float Y = 0.0f;
    float2 C = 0.0f;
    for (int j = 0; j < 2; j++) {
        for (int i = 0; i < 2; i++) {
            float2 q = c + step * (float2(i, j) * 0.5f - 0.25f);
            Y += lumaTex.sample(kLin, q).r;
            C += chromaTex.sample(kLin, q).rg;
        }
    }
    Y *= 0.25f;
    C *= 0.25f;
    float yy = (Y - 16.0f / 255.0f) * (255.0f / 219.0f);
    float cb = (C.x - 0.5f) * (255.0f / 224.0f);
    float cr = (C.y - 0.5f) * (255.0f / 224.0f);
    float3 rgb = float3(yy + 1.5748f * cr,
                        yy - 0.1873f * cb - 0.4681f * cr,
                        yy + 1.8556f * cb);
    dst.write(float4(clamp(rgb, 0.0f, 1.0f), 1.0f), gid);
}

// ---------------------------------------------------------------------------
// Video HDR Pixel: Apple Log (iPhone 15 Pro+) → HLG con la curva de Pixel.
// 1. Y'CbCr BT.2020 10 bits rango video → R'G'B' Apple Log.
// 2. Apple Log → lineal de escena (curva publicada por Apple, 18 % gris = 0.18).
// 3. Lineal → HLG (BT.2100), blanco difuso 1.0 → E = 0.2646 (señal 0.75, BT.2408).
// 4. Curva global post-LTM del video HLG de Pixel 10 (129 puntos, por canal), mezclada por BV.
// 5. R'G'B' → Y'CbCr BT.2020 10 bits rango video.
// ---------------------------------------------------------------------------
struct PixelHDRParams {
    float bvMix;    // 0 = curva de BV bajo (≤ −1), 1 = BV alto (≥ 5)
    uint hasCurve;  // 0 = sin pack: solo Apple Log → HLG
};

static inline float appleLogToLinear(float p) {
    const float R0 = -0.05641088f, Rt = 0.01f, c = 47.28711236f;
    const float b = 0.00964052f, g = 0.08550479f, d = 0.69336945f;
    const float Pt = c * (Rt - R0) * (Rt - R0);
    if (p >= Pt) return exp2((p - d) / g) - b;
    if (p > 0.0f) return sqrt(p / c) + R0;
    return R0;
}

static inline float hlgOETF(float e) {
    e = clamp(e, 0.0f, 1.0f);
    const float a = 0.17883277f, b = 0.28466892f, c = 0.55991073f;
    return e <= 1.0f / 12.0f ? sqrt(3.0f * e) : a * log(12.0f * e - b) + c;
}

static inline float pixelCurve(float x, constant float *lut, float mix_) {
    float t = clamp(x, 0.0f, 1.0f) * 128.0f;
    int i = min(int(t), 127);
    float f = t - float(i);
    float lo = mix(lut[i], lut[i + 1], f);                 // BV bajo, relación 1–8
    float hi = mix(lut[258 + i], lut[258 + i + 1], f);     // BV alto, relación 1–8
    return mix(lo, hi, mix_);
}

static inline float3 pixelHDRPixel(float y, float2 cbcr, constant PixelHDRParams &p, constant float *lut) {
    // Rango video 10 bits en unorm16: Y 64..940, C 64..960 (sobre 1023).
    float Y = (y * 65535.0f / 64.0f - 64.0f) / 876.0f;
    float2 C = (cbcr * 65535.0f / 64.0f - 512.0f) / 896.0f;
    float3 rgb = float3(Y + 1.4746f * C.y,
                        Y - 0.16455f * C.x - 0.57135f * C.y,
                        Y + 1.8814f * C.x);
    float3 o;
    for (int k = 0; k < 3; k++) {
        float lin = max(appleLogToLinear(rgb[k]), 0.0f);
        float h = hlgOETF(lin * 0.2646f);
        o[k] = p.hasCurve != 0 ? pixelCurve(h, lut, p.bvMix) : h;
    }
    return o;
}

kernel void pixel_hdr_video(texture2d<float, access::read> srcY [[texture(0)]],
                            texture2d<float, access::read> srcC [[texture(1)]],
                            texture2d<float, access::write> dstY [[texture(2)]],
                            texture2d<float, access::write> dstC [[texture(3)]],
                            constant PixelHDRParams &p [[buffer(0)]],
                            constant float *lut [[buffer(1)]],
                            uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= srcC.get_width() || gid.y >= srcC.get_height()) return;
    float2 cbcr = srcC.read(gid).rg;
    float3 sum = 0.0f;
    for (uint dy = 0; dy < 2; dy++)
        for (uint dx = 0; dx < 2; dx++) {
            uint2 q = gid * 2 + uint2(dx, dy);
            if (q.x >= srcY.get_width() || q.y >= srcY.get_height()) continue;
            float3 rgb = pixelHDRPixel(srcY.read(q).r, cbcr, p, lut);
            float Yo = 0.2627f * rgb.r + 0.6780f * rgb.g + 0.0593f * rgb.b;
            dstY.write(float4((clamp(Yo, 0.0f, 1.0f) * 876.0f + 64.0f) * 64.0f / 65535.0f), q);
            sum += rgb;
        }
    float3 m = sum * 0.25f;
    float Ym = 0.2627f * m.r + 0.6780f * m.g + 0.0593f * m.b;
    float Cb = (m.b - Ym) / 1.8814f, Cr = (m.r - Ym) / 1.4746f;
    float2 co = (clamp(float2(Cb, Cr), -0.5f, 0.5f) * 896.0f + 512.0f) * 64.0f / 65535.0f;
    dstC.write(float4(co, 0.0f, 0.0f), gid);
}

// ---------------------------------------------------------------------------
// Estabilización de Pixel (lib_eis): warp por homografía de cámara virtual.
// G lleva el píxel de salida al píxel de la entrada (PixelEIS.warp).
// ---------------------------------------------------------------------------
kernel void pixel_eis_warp(texture2d<float, access::sample> src [[texture(0)]],
                           texture2d<float, access::write> dst [[texture(1)]],
                           constant float3x3 &G [[buffer(0)]],
                           uint2 gid [[thread_position_in_grid]]) {
    uint w = dst.get_width(), h = dst.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float3 q = G * float3(float(gid.x) + 0.5f, float(gid.y) + 0.5f, 1.0f);
    float2 uv = (q.xy / q.z) / float2(src.get_width(), src.get_height());
    dst.write(src.sample(kLin, uv), gid);
}

// ---------------------------------------------------------------------------
// Desenfoque de video de Pixel (real_time_bokeh, gather): cada píxel junta las
// muestras vecinas cuyo radio (tabla de 256 por nivel de profundidad) lo alcanza.
// Lo de atrás no tapa a lo de adelante: su radio se limita al del píxel central.
// ---------------------------------------------------------------------------
struct PixelBokehParams {
    float maxRadius;   // px
    uint samples;
};

static inline float bokehRadius(constant float *lut, float level) {
    int i = clamp(int(level + 0.5f), 0, 255);
    return abs(lut[i]);
}

kernel void pixel_bokeh_gather(texture2d<float, access::sample> src [[texture(0)]],
                               texture2d<float, access::sample> levels [[texture(1)]],
                               texture2d<float, access::write> dst [[texture(2)]],
                               constant PixelBokehParams &p [[buffer(0)]],
                               constant float *lut [[buffer(1)]],
                               uint2 gid [[thread_position_in_grid]]) {
    uint w = dst.get_width(), h = dst.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float2 size = float2(w, h);
    float2 uv = (float2(gid) + 0.5f) / size;
    float lc = levels.sample(kLin, uv).r;
    float rc = bokehRadius(lut, lc);
    float4 c0 = src.sample(kLin, uv);
    if (rc < 0.5f && p.maxRadius < 0.5f) { dst.write(c0, gid); return; }
    float wc = 1.0f / max(rc * rc, 1.0f);
    float3 acc = dec3(c0.rgb) * wc;
    float wsum = wc;
    const float golden = 2.39996323f;
    for (uint i = 0; i < p.samples; i++) {
        float rho = p.maxRadius * sqrt((float(i) + 0.5f) / float(p.samples));
        float a = float(i) * golden;
        float2 o = float2(cos(a), sin(a)) * rho;
        float2 suv = uv + o / size;
        float ls = levels.sample(kLin, suv).r;
        float rs = bokehRadius(lut, ls);
        float r = ls < lc ? min(rs, rc) : rs;
        float cover = clamp(r - rho + 1.0f, 0.0f, 1.0f);
        if (cover <= 0.0f) continue;
        float wt = cover / max(r * r, 1.0f);
        acc += dec3(src.sample(kLin, suv).rgb) * wt;
        wsum += wt;
    }
    dst.write(float4(enc3(acc / wsum), 1.0f), gid);
}

// ---------------------------------------------------------------------------
// Video nocturno de Pixel (LLV, lib_llv_node): pirámide de 3 niveles con filtro
// temporal tipo Wiener por banda. Defaults de Pixel 10 (FUN_00bcb6c8):
// noise_var 1024 (escala de 10 bits), noise_factor = min + delta·ganancia
// (min 0.35/0.15/0.1, delta 0.65/0.35/0.4), noise_factor_uv 0.25,
// min_current_weight 0.3 (uv 0.2), contrast_boost 1.15 × (1, 0.95, 0.875).
// ---------------------------------------------------------------------------
struct LLVLevelParams {
    float sigma2;      // varianza de ruido de luma de la banda (0..1)
    float sigma2uv;    // varianza de croma
    float minCur;      // peso mínimo del cuadro actual (luma)
    float minCurUV;
    float boost;       // realce de contraste de la banda
    uint first;
};

kernel void llv_to_ycc(texture2d<float, access::read> src [[texture(0)]],
                       texture2d<float, access::write> dst [[texture(1)]],
                       uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    float3 c = src.read(gid).rgb;
    float y = dot(c, float3(0.299f, 0.587f, 0.114f));
    dst.write(float4(y, c.b - y, c.r - y, 1.0f), gid);
}

kernel void llv_down(texture2d<float, access::sample> src [[texture(0)]],
                     texture2d<float, access::write> dst [[texture(1)]],
                     uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    float2 inv = 1.0f / float2(src.get_width(), src.get_height());
    float2 c = (float2(gid) * 2.0f + 1.0f) * inv;
    // 4 muestras bilineales = filtro 4×4 separable [1 3 3 1].
    float4 s = src.sample(kLin, c + float2(-0.5f, -0.5f) * inv) + src.sample(kLin, c + float2(0.5f, -0.5f) * inv)
             + src.sample(kLin, c + float2(-0.5f, 0.5f) * inv) + src.sample(kLin, c + float2(0.5f, 0.5f) * inv);
    dst.write(s * 0.25f, gid);
}

static inline float4 llvWiener(float4 cur, float4 prev, constant LLVLevelParams &p) {
    float4 d = cur - prev;
    float wy = max(d.x * d.x / (d.x * d.x + p.sigma2), p.minCur);
    float duv = 0.5f * (d.y * d.y + d.z * d.z);
    float wuv = max(duv / (duv + p.sigma2uv), p.minCurUV);
    return float4(mix(prev.x, cur.x, wy), mix(prev.yz, cur.yz, wuv), 1.0f);
}

// Nivel más grueso: solo filtro temporal.
kernel void llv_base(texture2d<float, access::read> cur [[texture(0)]],
                     texture2d<float, access::read> prev [[texture(1)]],
                     texture2d<float, access::write> out [[texture(2)]],
                     constant LLVLevelParams &p [[buffer(0)]],
                     uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
    float4 c = cur.read(gid);
    out.write(p.first != 0 ? c : llvWiener(c, prev.read(gid), p), gid);
}

// Nivel l: banda = G_l − sube(G_{l+1}); se filtra contra la banda del resultado anterior
// y se suma al nivel grueso ya filtrado, con el realce de contraste de Pixel.
kernel void llv_level(texture2d<float, access::read> cur [[texture(0)]],
                      texture2d<float, access::sample> curCoarse [[texture(1)]],
                      texture2d<float, access::read> prev [[texture(2)]],
                      texture2d<float, access::sample> prevCoarse [[texture(3)]],
                      texture2d<float, access::sample> outCoarse [[texture(4)]],
                      texture2d<float, access::write> out [[texture(5)]],
                      constant LLVLevelParams &p [[buffer(0)]],
                      uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
    float2 uv = (float2(gid) + 0.5f) / float2(out.get_width(), out.get_height());
    float4 bc = cur.read(gid) - curCoarse.sample(kLin, uv);
    float4 band = bc;
    if (p.first == 0) {
        float4 bp = prev.read(gid) - prevCoarse.sample(kLin, uv);
        band = llvWiener(bc, bp, p);
    }
    float4 o = outCoarse.sample(kLin, uv);
    out.write(float4(o.xyz + band.xyz * p.boost, 1.0f), gid);
}

struct LLVOutParams { float gain; };

kernel void llv_out(texture2d<float, access::read> src [[texture(0)]],
                    texture2d<float, access::write> dst [[texture(1)]],
                    constant LLVOutParams &p [[buffer(0)]],
                    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    float4 v = src.read(gid);
    float y = v.x;
    float3 c = float3(v.z + y, 0.0f, v.y + y);
    c.g = (y - 0.299f * c.r - 0.114f * c.b) / 0.587f;   // y = 0.299 r + 0.587 g + 0.114 b
    // Ganancia en lineal y vuelta a la codificación del cuadro.
    c = enc3(dec3(c) * p.gain);
    dst.write(float4(c, 1.0f), gid);
}

// ---------------------------------------------------------------------------
// Modos de Xiaomi (MIUI Camera): Exposición prolongada (AmbilightEngine), Obturador
// lento, Exposición retardada, Mundo paralelo, Congelar tiempo y Clon. Los algoritmos
// de Xiaomi son nativos del sistema (libcamera_mialgo_ambilight, FenShenCam); acá van
// las mismas operaciones por escena sobre los cuadros del visor, en lineal.
// ---------------------------------------------------------------------------
struct XMParams {
    float a;      // peso / paso / ganancia según el kernel
    float b;
    uint n;       // cuadros acumulados (1 = el primero)
    uint mode;    // escena (AmbilightEngine.SCENE_MODE_*) o variante
};

// Obturador lento: promedio exponencial (estela de movimiento).
kernel void xm_ema(texture2d<half, access::read> cur [[texture(0)]],
                   texture2d<float, access::read> prev [[texture(1)]],
                   texture2d<float, access::write> next [[texture(2)]],
                   texture2d<half, access::write> outT [[texture(3)]],
                   constant XMParams &p [[buffer(0)]],
                   uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= cur.get_width() || gid.y >= cur.get_height()) return;
    float3 c = dec3(float3(cur.read(gid).rgb));
    float3 v = p.n <= 1 ? c : mix(prev.read(gid).rgb, c, p.a);
    next.write(float4(v, 1), gid);
    outT.write(half4(half3(enc3(v)), 1), gid);
}

// Exposición prolongada / retardada: media, máximo (aclarar) y mediana aproximada
// (paso hacia el valor nuevo: lo que pasa de largo no la mueve).
kernel void xm_accum(texture2d<half, access::read> cur [[texture(0)]],
                     texture2d<float, access::read> meanP [[texture(1)]],
                     texture2d<float, access::read> maxP [[texture(2)]],
                     texture2d<float, access::read> medP [[texture(3)]],
                     texture2d<float, access::write> meanN [[texture(4)]],
                     texture2d<float, access::write> maxN [[texture(5)]],
                     texture2d<float, access::write> medN [[texture(6)]],
                     constant XMParams &p [[buffer(0)]],
                     uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= cur.get_width() || gid.y >= cur.get_height()) return;
    float3 c = dec3(float3(cur.read(gid).rgb));
    if (p.n <= 1) {
        meanN.write(float4(c, 1), gid); maxN.write(float4(c, 1), gid); medN.write(float4(c, 1), gid);
        return;
    }
    float3 m = meanP.read(gid).rgb;
    meanN.write(float4(m + (c - m) / float(p.n), 1), gid);
    maxN.write(float4(max(maxP.read(gid).rgb, c), 1), gid);
    float3 md = medP.read(gid).rgb;
    medN.write(float4(md + p.a * sign(c - md), 1), gid);
}

// Resultado por escena: 0 tráfico, 1 agua sedosa, 2 estelas de luz, 3 rastro de
// estrellas, 4 gente en movimiento, 5 cielo mágico. a = ganancia.
kernel void xm_ambi_out(texture2d<float, access::read> meanT [[texture(0)]],
                        texture2d<float, access::read> maxT [[texture(1)]],
                        texture2d<float, access::read> medT [[texture(2)]],
                        texture2d<half, access::write> outT [[texture(3)]],
                        constant XMParams &p [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outT.get_width() || gid.y >= outT.get_height()) return;
    float3 mean = meanT.read(gid).rgb, mx = maxT.read(gid).rgb;
    float3 v;
    switch (p.mode) {
        case 0: {   // el fondo promediado y las luces que pasan, enteras
            float w = smoothstep(0.35f, 0.8f, dot(mx, kLumaV));
            v = mix(mean, max(mean, mx), w);
            break;
        }
        case 2: case 3: v = max(mean, mx); break;
        case 4: v = medT.read(gid).rgb; break;
        case 5: v = mean * p.a; break;
        default: v = mean; break;
    }
    outT.write(half4(half3(enc3(v)), 1), gid);
}

// Mundo paralelo: la mitad de arriba (o la izquierda) reflejada en la otra.
kernel void xm_mirror(texture2d<half, access::read> src [[texture(0)]],
                      texture2d<half, access::write> outT [[texture(1)]],
                      constant XMParams &p [[buffer(0)]],
                      uint2 gid [[thread_position_in_grid]]) {
    uint w = src.get_width(), h = src.get_height();
    if (gid.x >= w || gid.y >= h) return;
    uint2 s = gid;
    if (p.mode == 0) { if (gid.y >= h / 2) s.y = h - 1 - gid.y; }
    else { if (gid.x >= w / 2) s.x = w - 1 - gid.x; }
    outT.write(src.read(s), gid);
}

// Capa recortada por la silueta: out = mezcla(base, capa, máscara). La máscara de Vision
// es más chica: se muestrea normalizada.
kernel void xm_layer(texture2d<half, access::read> base [[texture(0)]],
                     texture2d<half, access::sample> layer [[texture(1)]],
                     texture2d<half, access::sample> mask [[texture(2)]],
                     texture2d<half, access::write> outT [[texture(3)]],
                     uint2 gid [[thread_position_in_grid]]) {
    uint w = outT.get_width(), h = outT.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float2 uv = (float2(gid) + 0.5f) / float2(w, h);
    half m = mask.sample(kLin, uv).r;
    outT.write(mix(base.read(gid), layer.sample(kLin, uv), m), gid);
}

// Copia escalada (los cuadros que el Clon de video guarda para repetir, a media resolución).
kernel void xm_scale(texture2d<half, access::sample> src [[texture(0)]],
                     texture2d<half, access::write> dst [[texture(1)]],
                     uint2 gid [[thread_position_in_grid]]) {
    uint w = dst.get_width(), h = dst.get_height();
    if (gid.x >= w || gid.y >= h) return;
    dst.write(src.sample(kLin, (float2(gid) + 0.5f) / float2(w, h)), gid);
}
