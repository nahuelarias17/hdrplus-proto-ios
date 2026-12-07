#include <metal_stdlib>
using namespace metal;

// Implementación propia, escrita a partir de los papers públicos de HDR+ (2016)
// y de los parámetros documentados en gcam-ios/MAPA_PIPELINE.md.

constant float3 kLuma = float3(0.2126f, 0.7152f, 0.0722f);

// Probabilidad de piel (0…1) en sRGB: zona de piel en Cb/Cr (todas las pieles,
// también con luz cálida), sin negros ni blancos.
static inline float skinLikelihood(float3 c) {
    float y = dot(c, kLuma);
    float cb = (c.b - y) * 0.564f, cr = (c.r - y) * 0.713f;
    float d = (cr - 0.095f) * (cr - 0.095f) / (0.065f * 0.065f) + (cb + 0.085f) * (cb + 0.085f) / (0.07f * 0.07f);
    return exp(-0.5f * d) * smoothstep(0.08f, 0.2f, y) * (1.0f - smoothstep(0.9f, 0.98f, y));
}

static inline int2 clampCoord(int2 p, int w, int h) {
    return clamp(p, int2(0), int2(w - 1, h - 1));
}

// ---------------------------------------------------------------------------
// Pirámide para el alineado
// ---------------------------------------------------------------------------

// RGB lineal (resolución completa) -> luma a media resolución (promedio 2x2).
// Se guarda sqrt(luma): estabiliza la varianza del ruido de disparo, así el
// costo del alineado pesa parecido en sombras y en luces.
kernel void luma_half(texture2d<half, access::read> src [[texture(0)]],
                      texture2d<float, access::write> dst [[texture(1)]],
                      uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    int w = src.get_width(), h = src.get_height();
    int2 s = int2(gid) * 2;
    float acc = 0.0f;
    for (int dy = 0; dy < 2; dy++) {
        for (int dx = 0; dx < 2; dx++) {
            int2 p = clampCoord(s + int2(dx, dy), w, h);
            acc += dot(float3(src.read(uint2(p)).rgb), kLuma);
        }
    }
    dst.write(float4(sqrt(max(acc * 0.25f, 0.0f))), gid);
}

// Reduce por `factor` promediando bloques factor x factor.
kernel void downsample_box(texture2d<float, access::read> src [[texture(0)]],
                           texture2d<float, access::write> dst [[texture(1)]],
                           constant uint &factor [[buffer(0)]],
                           uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    int w = src.get_width(), h = src.get_height();
    int f = int(factor);
    int2 s = int2(gid) * f;
    float acc = 0.0f;
    for (int dy = 0; dy < f; dy++) {
        for (int dx = 0; dx < f; dx++) {
            acc += src.read(uint2(clampCoord(s + int2(dx, dy), w, h))).r;
        }
    }
    dst.write(float4(acc / float(f * f)), gid);
}

// ---------------------------------------------------------------------------
// Alineado por tiles (búsqueda exhaustiva, de grueso a fino)
// ---------------------------------------------------------------------------

struct AlignParams {
    uint tileSize;
    int  radius;
    uint gridW;
    uint gridH;
    uint prevGridW;
    uint prevGridH;
    uint scale;      // factor entre el nivel anterior (más grueso) y este
    uint useL2;      // 1 = distancia L2 (niveles gruesos), 0 = L1 (nivel fino)
    uint hasPrev;
};

kernel void align_tiles(texture2d<float, access::read> refT [[texture(0)]],
                        texture2d<float, access::read> altT [[texture(1)]],
                        device const int2 *prev [[buffer(0)]],
                        device int2 *out [[buffer(1)]],
                        constant AlignParams &p [[buffer(2)]],
                        uint2 tile [[thread_position_in_grid]]) {
    if (tile.x >= p.gridW || tile.y >= p.gridH) return;
    int w = refT.get_width(), h = refT.get_height();
    int ts = int(p.tileSize);

    int2 init = int2(0);
    if (p.hasPrev != 0) {
        // Centro del tile, llevado al nivel grueso, para leer su desplazamiento.
        int2 center = int2(tile) * ts + ts / 2;
        int2 coarse = center / int(p.scale);
        int2 pt = clamp(coarse / ts, int2(0), int2(int(p.prevGridW) - 1, int(p.prevGridH) - 1));
        init = prev[pt.y * int(p.prevGridW) + pt.x] * int(p.scale);
    }

    int2 origin = int2(tile) * ts;
    float best = INFINITY;
    int2 bestOff = init;
    for (int dy = -p.radius; dy <= p.radius; dy++) {
        for (int dx = -p.radius; dx <= p.radius; dx++) {
            int2 off = init + int2(dx, dy);
            float cost = 0.0f;
            for (int y = 0; y < ts; y++) {
                for (int x = 0; x < ts; x++) {
                    int2 a = clampCoord(origin + int2(x, y), w, h);
                    int2 b = clampCoord(origin + int2(x, y) + off, w, h);
                    float d = refT.read(uint2(a)).r - altT.read(uint2(b)).r;
                    cost += (p.useL2 != 0) ? d * d : fabs(d);
                }
            }
            // Desempate leve hacia el desplazamiento inicial (menos ruido en zonas planas).
            cost *= 1.0f + 0.002f * float(dx * dx + dy * dy);
            if (cost < best) {
                best = cost;
                bestOff = off;
            }
        }
    }
    out[tile.y * p.gridW + tile.x] = bestOff;
}

// ---------------------------------------------------------------------------
// Merge robusto (acumulador en buffer float4: rgb·peso, peso)
// ---------------------------------------------------------------------------

struct MergeParams {
    uint  width;
    uint  height;
    uint  tileSize;     // tamaño de tile del alineado (en píxeles de media resolución)
    uint  gridW;
    uint  gridH;
    float frameWeight;  // peso global del frame (GCam: min(50, (var_base/var_i)^exp))
    float robustness;   // tolerancia a diferencias antes de rechazar
    float shot;         // modelo de ruido del frame base: var = shot·x + read
    float read;
    float sigmaSpatial; // σ del kernel espacial (GCam SpatialBayer: 0.35–0.60 px)
};

kernel void merge_init(texture2d<half, access::read> ref [[texture(0)]],
                       device float4 *accum [[buffer(0)]],
                       constant MergeParams &p [[buffer(1)]],
                       uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.width || gid.y >= p.height) return;
    accum[gid.y * p.width + gid.x] = float4(float3(ref.read(gid).rgb), 1.0f);
}

kernel void merge_accumulate(texture2d<half, access::read> ref [[texture(0)]],
                             texture2d<half, access::read> alt [[texture(1)]],
                             device float4 *accum [[buffer(0)]],
                             device const int2 *offsets [[buffer(1)]],
                             constant MergeParams &p [[buffer(2)]],
                             uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.width || gid.y >= p.height) return;
    int w = int(p.width), h = int(p.height);

    // Desplazamiento del tile (media resolución) llevado a resolución completa.
    int2 halfPos = int2(gid) / 2;
    int2 t = clamp(halfPos / int(p.tileSize), int2(0), int2(int(p.gridW) - 1, int(p.gridH) - 1));
    int2 off = offsets[t.y * int(p.gridW) + t.x] * 2;

    // Medias locales 3x3 del base y del frame alineado.
    float3 mRef = 0.0f, mAlt = 0.0f;
    for (int dy = -1; dy <= 1; dy++) {
        for (int dx = -1; dx <= 1; dx++) {
            int2 q = int2(gid) + int2(dx, dy);
            mRef += float3(ref.read(uint2(clampCoord(q, w, h))).rgb);
            mAlt += float3(alt.read(uint2(clampCoord(q + off, w, h))).rgb);
        }
    }
    mRef /= 9.0f;
    mAlt /= 9.0f;

    // Varianza esperada de la diferencia de dos medias 3x3 (dos frames con el mismo ruido).
    float3 var = p.shot * max(mRef, 0.0f) + p.read;
    float3 varDiff = 2.0f * var / 9.0f;
    float3 diff = mAlt - mRef;
    float d2 = dot(diff * diff / max(varDiff, 1e-10f), float3(1.0f / 3.0f));
    // d2 ≈ 1 si la diferencia es solo ruido; mucho mayor si hay movimiento o mal alineado.
    float robust = exp(-0.5f * max(d2 - 1.0f, 0.0f) / p.robustness);

    // Muestra del frame alineado con kernel gaussiano isotrópico 3x3 (como el merge espacial de GCam).
    float k = 1.0f / max(p.sigmaSpatial, 1e-3f);
    float3 sum = 0.0f;
    float wsum = 0.0f;
    for (int dy = -1; dy <= 1; dy++) {
        for (int dx = -1; dx <= 1; dx++) {
            float g = exp(-0.5f * k * k * float(dx * dx + dy * dy));
            sum += g * float3(alt.read(uint2(clampCoord(int2(gid) + off + int2(dx, dy), w, h))).rgb);
            wsum += g;
        }
    }
    float3 sample = sum / wsum;

    float wgt = p.frameWeight * robust;
    uint idx = gid.y * p.width + gid.x;
    float4 a = accum[idx];
    accum[idx] = float4(a.rgb + wgt * sample, a.a + wgt);
}

kernel void merge_normalize(device const float4 *accum [[buffer(0)]],
                            texture2d<half, access::write> dst [[texture(0)]],
                            constant MergeParams &p [[buffer(1)]],
                            uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.width || gid.y >= p.height) return;
    float4 a = accum[gid.y * p.width + gid.x];
    dst.write(half4(half3(a.rgb / max(a.a, 1e-6f)), 1.0h), gid);
}

// ---------------------------------------------------------------------------
// Finish: denoise, tone mapping, sharpen
// ---------------------------------------------------------------------------

struct DenoiseParams {
    float shot;            // modelo de ruido ya dividido por la cantidad efectiva de frames
    float read;
    float lumaStrength;    // GCam campo 1 (en sigmas de ruido)
    float coarseStrength;  // GCam campo 1 de una banda media
    float revert;          // GCam campo 2 (revert_factor)
    float chromaMultiplier;
};

// Bilateral en espacio luma / croma, con el rango atado al modelo de ruido.
kernel void denoise(texture2d<half, access::read> src [[texture(0)]],
                    texture2d<half, access::write> dst [[texture(1)]],
                    constant DenoiseParams &p [[buffer(0)]],
                    uint2 gid [[thread_position_in_grid]]) {
    int w = src.get_width(), h = src.get_height();
    if (int(gid.x) >= w || int(gid.y) >= h) return;

    float3 c0 = float3(src.read(gid).rgb);
    float y0 = dot(c0, kLuma);
    float sigma = sqrt(p.shot * max(y0, 0.0f) + p.read);

    // Luma: 5x5. Rango = fuerza · σ_ruido.
    float sr = max(p.lumaStrength * sigma, 1e-6f);
    float sr2 = max(p.coarseStrength * sigma, 1e-6f);
    float ySum = 0.0f, yW = 0.0f;
    // Croma: 7x7, más fuerte (el ojo tolera mucho menos el ruido de color).
    float src2 = max(p.chromaMultiplier * p.lumaStrength * sigma, 1e-6f);
    float3 cSum = 0.0f;
    float cW = 0.0f;

    for (int dy = -3; dy <= 3; dy++) {
        for (int dx = -3; dx <= 3; dx++) {
            float3 c = float3(src.read(uint2(clampCoord(int2(gid) + int2(dx, dy), w, h))).rgb);
            float y = dot(c, kLuma);
            float r2 = float(dx * dx + dy * dy);
            float dyl = y - y0;
            if (abs(dx) <= 2 && abs(dy) <= 2) {
                // Mezcla de un rango fino y uno más ancho (dos "bandas").
                float wf = exp(-0.5f * r2 / 1.5f) * exp(-0.5f * dyl * dyl / (sr * sr));
                float wc = 0.5f * exp(-0.5f * r2 / 4.0f) * exp(-0.5f * dyl * dyl / (sr2 * sr2 + sr * sr));
                ySum += (wf + wc) * y;
                yW += wf + wc;
            }
            float3 dc = (c - y) - (c0 - y0);
            float wcol = exp(-0.5f * r2 / 6.0f) * exp(-0.5f * (dot(dc, dc) + dyl * dyl) / (src2 * src2));
            cSum += wcol * (c - y);
            cW += wcol;
        }
    }
    float yDen = ySum / max(yW, 1e-6f);
    // revert_factor: devolver una fracción del original para no plastificar la textura.
    yDen = mix(yDen, y0, p.revert);
    float3 chroma = cSum / max(cW, 1e-6f);
    float3 outc = max(chroma + yDen, 0.0f);
    dst.write(half4(half3(outc), 1.0h), gid);
}

struct ToneParams {
    float gain;        // ganancia para volver a la exposición del visor
    float whitePoint;  // punto blanco del Reinhard extendido (en unidades ya con ganancia)
    float shadowLift;  // levanta las sombras (0 = nada)
    float saturation;
};

static inline float srgbEncode(float x) {
    x = clamp(x, 0.0f, 1.0f);
    return x <= 0.0031308f ? 12.92f * x : 1.055f * pow(x, 1.0f / 2.4f) - 0.055f;
}

kernel void tonemap(texture2d<half, access::read> src [[texture(0)]],
                    texture2d<half, access::write> dst [[texture(1)]],
                    constant ToneParams &p [[buffer(0)]],
                    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    float3 c = max(float3(src.read(gid).rgb), 0.0f) * p.gain;
    float y = dot(c, kLuma);
    // Reinhard extendido sobre la luma: comprime las altas luces sin quemarlas.
    float w2 = p.whitePoint * p.whitePoint;
    float yt = y * (1.0f + y / w2) / (1.0f + y);
    // Levantar sombras con una curva suave (no toca las luces).
    yt = yt + p.shadowLift * yt * (1.0f - yt) * (1.0f - yt);
    float ratio = y > 1e-6f ? yt / y : 0.0f;
    float3 o = c * ratio;
    // Saturación alrededor de la luma y recorte suave de colores fuera de rango.
    float yo = dot(o, kLuma);
    o = mix(float3(yo), o, p.saturation);
    float m = max(max(o.r, o.g), o.b);
    if (m > 1.0f) {
        float t = clamp((m - 1.0f) / max(m - yo, 1e-6f), 0.0f, 1.0f);
        o = mix(o, float3(yo), t);
    }
    dst.write(half4(float4(srgbEncode(o.r), srgbEncode(o.g), srgbEncode(o.b), 1.0f)), gid);
}

struct SharpenParams {
    float strength;   // GCam: fuerza de la banda fina, interpolada por SNR
    float threshold;  // GCam: umbral_detalle (u)
};

// Curva de sharpen de GCam (sharpen_curve.cc, MAPA 5.6): el detalle se amplifica
// por `fuerza` hasta `u`; pasado eso el realce queda fijo en (fuerza-1)·u, sin halos.
static inline float sharpenCurve(float d, float s, float u) {
    float a = fabs(d);
    float e = a <= u ? a * s : a + (s - 1.0f) * u;
    return sign(d) * e;
}

kernel void sharpen(texture2d<half, access::read> src [[texture(0)]],
                    texture2d<half, access::write> dst [[texture(1)]],
                    constant SharpenParams &p [[buffer(0)]],
                    uint2 gid [[thread_position_in_grid]]) {
    int w = src.get_width(), h = src.get_height();
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    float3 c = float3(src.read(gid).rgb);
    float y = dot(c, kLuma);
    // Paso bajo gaussiano 5x5 (σ ≈ 1) para separar el detalle fino.
    float blur = 0.0f, ws = 0.0f;
    for (int dy = -2; dy <= 2; dy++) {
        for (int dx = -2; dx <= 2; dx++) {
            float g = exp(-0.5f * float(dx * dx + dy * dy));
            blur += g * dot(float3(src.read(uint2(clampCoord(int2(gid) + int2(dx, dy), w, h))).rgb), kLuma);
            ws += g;
        }
    }
    blur /= ws;
    float detail = y - blur;
    // En la piel, nitidez suave: textura sí, pero sin marcar poros y pecas.
    float strength = mix(p.strength, 1.0f + (p.strength - 1.0f) * 0.35f, skinLikelihood(c));
    float yNew = blur + sharpenCurve(detail, strength, p.threshold);
    float3 o = clamp(c + (yNew - y), 0.0f, 1.0f);
    dst.write(half4(half3(o), 1.0h), gid);
}
