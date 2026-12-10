import Foundation

/// Parámetros del pipeline. Los valores marcados "GCam" salen del análisis
/// (ver gcam-ios/MAPA_PIPELINE.md); los marcados "proto" son elecciones propias
/// de este prototipo y conviene ajustarlos probando.
struct Tuning {

    // MARK: - AE (MAPA 5.5 / 5.8)
    /// GCam: max_exposure_time_ms por defecto (1/15 s).
    var maxExposureMs: Double = 66.67
    /// proto: tope de exposición a mano alzada en modo normal (evita trepidación).
    var maxHandheldExposureMs: Double = 33.3
    /// GCam: max_overall_gain por defecto.
    var maxOverallGain: Float = 102
    /// GCam: max_hdr_ratio en modo normal (relación TET largo / TET corto).
    var maxHdrRatio: Float = 9.8
    /// proto: cuánto subexponer la ráfaga respecto del AE del visor (en EV).
    /// HDR+ captura corto para proteger altas luces y recupera sombras al fusionar.
    var underexposureEV: Float = 1.0
    /// proto: exposición larga de HDR+ (sombras). Nivel lineal al que se lleva el
    /// percentil 25 del visor y cuánto puede subir sobre el AE. Calibrado con la toma
    /// del 9/12 19:32: con el AE de Apple, el revelado MGC dejó el p25 en 11/255 y la
    /// mediana en 30 contra 66 y ~79 del visor (≈2,5 EV más oscuro). 0.18 ≈ 118/255.
    var shadowTargetLinear: Float = 0.18
    var maxShadowBoostEV: Float = 3.0
    /// proto: tope de larga/corta solo para contraluz (cuando 9.8 no alcanza).
    var backlitMaxHdrRatio: Float = 16
    /// GCam: num_base_frame_candidates.
    var numBaseFrameCandidates: Int = 4

    // MARK: - Ráfaga
    /// proto: cantidad de frames por disparo.
    var burstCount: Int = 8

    // MARK: - Modelo de ruido (MAPA 5.8)
    // var(x) = shot · x + read, con
    //   shot = k_s · g · d + o_s
    //   read = d² · (k_r2 · g² + k_r)
    // g = ganancia analógica, d = ganancia digital. Unidades normalizadas [0, 1].
    // GCam: modelo "C" de un sensor Pixel. Es un punto de partida: hay que
    // recalibrarlo para el iPhone (fotos de un gris uniforme a varios ISO).
    var noise = NoiseModel(ks: 1.141e-4, os: 1.649e-5, kr2: 8.507e-8, kr: 1.585e-6)

    // MARK: - Alineado (paper HDR+ 2016 / MAPA 4)
    /// Tamaño de tile en la pirámide (GCam usa 16 en el merge espacial).
    var alignTileSize: Int = 16
    /// Radio de búsqueda por nivel, en píxeles del nivel.
    var alignSearchRadius: Int = 4

    // MARK: - Merge (MAPA 5.7)
    /// GCam SpatialBayer: SNR fusionada → σ del kernel espacial (en píxeles).
    var mergeKernelSigmaBySNR: [(Float, Float)] = [(14.5, 0.60), (29.5, 0.42), (44, 0.35)]
    /// GCam: tope del peso por frame.
    var maxFrameWeight: Float = 50
    /// proto: robustez del rechazo por movimiento. Más alto = acepta más diferencia.
    var mergeRobustness: Float = 6.0

    // MARK: - Denoise luma (MAPA 5.3 / 5.6)
    /// GCam luma_denoise_default, banda 0 (la más fina), por SNR:
    /// campo 1 = fuerza (en sigmas de ruido).
    var lumaDenoiseStrengthBySNR: [(Float, Float)] = [(5, 1.5), (20, 0.92), (40, 1.454)]
    // campo 3 = outlier_threshold (5 → 0.634, 20 → 0.504, 40 → 0.643): todavía no se usa,
    // porque no se sabe en qué unidades lo aplica el Halide de GCam (MAPA 5.6).
    /// campo 2 = revert_factor (fracción de la imagen original que se vuelve a mezclar).
    var lumaRevertFactorBySNR: [(Float, Float)] = [(5, 0.1), (20, 0.1), (40, 0.15)]
    /// GCam luma_denoise_default, banda 2 (media), por SNR: fuerza para el paso grueso.
    var lumaCoarseStrengthBySNR: [(Float, Float)] = [(5, 0.71), (20, 0.68), (40, 0.36)]
    /// proto: el chroma se limpia más fuerte que el luma.
    var chromaDenoiseMultiplier: Float = 2.0

    // MARK: - Sharpen (MAPA 5.2)
    /// GCam default: SNR → (fuerza, umbral) de la banda fina.
    var sharpenBySNR: [(Float, Float, Float)] = [(5, 1.6, 0.05), (10, 2.5, 0.05), (20, 3.2, 0.05), (40, 5.2, 0.02), (80, 4.7, 0.02)]
    /// proto: la fuerza de GCam se aplica sobre una pirámide de 3 bandas; acá hay
    /// una sola banda, así que se atenúa.
    var sharpenGlobalScale: Float = 0.35

    // MARK: - Ráfaga corta (MAPA 5.4)
    /// GCam: SNR objetivo de la fusión.
    var targetMergedSNR: Float = 1.25

    // MARK: - Noche (Night Sight, MAPA 5.10)
    /// proto: Night Sight ilumina más que el AE del visor.
    var nightBrightening: Float = 1.6
    var nightUnderexposureEV: Float = 0.3
    /// proto: tope por frame a mano alzada (Pixel llega a ~1/3 s con poco movimiento).
    var nightHandheldMaxMs: Double = 250
    /// GCam Night Sight a mano: hasta 15 frames.
    var nightFrameCount: Int = 15

    // MARK: - Astro (MAPA 5.10)
    /// GCam: tripod_speed_rad_per_sec (valor por defecto sin leer todavía; 0.02 es proto).
    var tripodSpeedRadPerSec: Double = 0.02
    /// GCam usa frames de hasta 16 s; el iPhone corta en su máximo de sensor (~1 s).
    var astroMaxFrameSeconds: Double = 16
    var astroMaxGain: Float = 24
    /// Sin brillo extra: el ×2 anterior no venía de GCam (su brillo lo decide su AE aprendido).
    var astroBrightening: Float = 1.0
    /// proto: tope de frames para no tardar una eternidad en procesar.
    var astroMaxFrames: Int = 300
    var astroDuration: AstroDuration = .twoMin

    // MARK: - Píxeles calientes (shader de GCam, MAPA 5.10)
    var hotPixelScale: Float = 1.6
    var hotPixelOffset: Float = 0.01

    // MARK: - Tono local (hdr_raw.cc, MAPA 5.11)
    /// Multiplica la separación entre exposiciones sintéticas (1 = estilo GCam).
    var hdrStrength: Float = 1.0

    // MARK: - Retrato
    /// GCam frame_count_b_portrait: menos frames que en foto.
    var portraitFrameCount: Int = 8
    /// Radio máximo del bokeh, como fracción del ancho.
    var portraitBlur: Float = 0.012
    /// Realce de caras (PortraitBrighteningProcessor).
    var portraitBrighten: Float = 0.25
    /// Cuánto crece el desenfoque con la distancia en profundidad al sujeto.
    var portraitDepthGain: Float = 3.0
    /// Desenfoque mínimo de todo lo que no es la persona (0…1 del radio máximo),
    /// como GCam: el fondo se desenfoca aunque la profundidad diga que está cerca.
    var portraitMinBlur: Float = 0.05
    /// Desenfoque automático (por defecto): más cerca el sujeto, más desenfoque,
    /// como pasa con una lente real. Si no, se usa portraitBlur (apertura elegida).
    var portraitBlurAuto = true

    /// Apertura → radio del bokeh (fracción del ancho). f/1.4 ≈ el de GCam.
    static func blur(forAperture f: Float) -> Float { 0.0168 / max(f, 0.5) }

    /// Radio del bokeh para un sujeto que ocupa `coverage` (0…1) del cuadro.
    func portraitBlurRadius(coverage: Float) -> Float {
        guard portraitBlurAuto else { return portraitBlur }
        return 0.008 + 0.016 * min(coverage.squareRoot() / 0.7, 1)
    }

    // MARK: - Look (color y contraste local, medido sobre fotos de GCam)
    /// Multiplica la saturación del look (1 = como GCam).
    var lookSaturation: Float = 1.0
    /// Multiplica el contraste local del look (1 = como GCam).
    var lookClarity: Float = 1.0

    // MARK: - Ajustes de config XML de GCam (LibPatcher); 1 = sin cambios
    var lumaDenoiseScale: Float = 1
    var spatialDenoiseScale: Float = 1
    var globalContrastScale: Float = 1
    var dehaze: Float = 0
    var blackLevelOffset: Float = 0
    var whitePointScale: Float = 1
    /// Sumar la ganancia que marca BaselineExposure por encima de 1,2 EV (solo Macro con gran angular).
    var compensateBaseline = false
    /// Retrato con una cara a contraluz: la cara manda sobre las luces (tope ×16).
    var faceBacklitPriority = false
    /// Contraluz con cara: relación máx. entre la exposición objetivo y la capturada.
    var faceBacklitMaxRatio: Float = 5
    /// Retrato sin persona/mascota ni profundidad real: sin desenfoque. Apagado: los objetos
    /// (una pelota) se desenfocan como antes; el caso del árbol era la persona no detectada.
    var portraitNoSubjectNoBlur = false
    /// De día (tipo normal): si el RAW fusionado sale oscuro (cara o mediana), sube las
    /// sombras antes del tono local según lo que mide el RAW, no el visor de Apple.
    var rawShadowLift = true
    /// Baja los colores fuertes de día con hdr alto. Apagado: hacía ver la foto
    /// como con filtro (cielo apagado); el problema de día era el contraste, no el color.
    var chromaTame = false
    /// Escala de la exposición sintética larga (sombras) y corta (luces).
    var shadowsScale: Float = 1
    var highlightsScale: Float = 1
    /// Color de configs XML: balance R/G/B y exposición (multiplicadores).
    var channelGains = SIMD3<Float>(1, 1, 1)
    var exposureGain: Float = 1
    /// Saturación (×) y tono (grados) por color: rojo, amarillo, verde, cian, azul, magenta.
    var hueSat = [Float](repeating: 1, count: 6)
    var hueShift = [Float](repeating: 0, count: 6)
    /// Curva de 33 puntos (sRGB → sRGB) que traen algunos XML.
    var toneCurve: [Float]?
    /// LUT (.png de AGC o .cube) a aplicar al final.
    var lutName: String?
    /// 0…1: mezcla de la LUT con la foto.
    var lutIntensity: Float = 1
    /// Vibrance extra (−1…1): empuja los colores poco saturados.
    var vibranceBoost: Float = 0
    /// Viñeta 0…1 (modo Leica).
    var vignette: Float = 0
    /// Saturación de sombras y luces de la config (ColorSatAdj de GCam,
    /// absoluta). nil = la del estilo.
    var satShadowsGCam: Float?
    /// La config trae su propia curva de tono: la base es la de HDR+ (sombras
    /// abiertas, contraste global bajo) en vez del look de iCam, para que los dos
    /// contrastes no se sumen.
    var neutralBase = false
    var satHighlightsGCam: Float?
    /// Botón AWB de LMC (ShotParams.recompute_wb_on_base_frame): el balance de
    /// blancos se vuelve a medir sobre la foto fusionada.
    var recomputeWB = false
    /// Retrato: medir la foto terminada y llevarla al look del RN8P (piel, tono,
    /// blancos, saturación), con los valores medidos en 575 retratos de MGC 6.1.
    var matchRN8P = false
    /// Tono local con las curvas reales de libgcam MGC 6.1 (MGCTone, pack local).
    var mgcTone = false
    /// Botón Upscale: factor de agrandado final (1 = nada).
    var upscale: Float = 1

    // MARK: - Por modo (pref_expcomp_*, pref_quality_*, pref_antibanding de AGC/LMC)
    /// Compensación de exposición de la toma, en EV, por modo.
    var evPhoto: Float = 0
    var evNight: Float = 0
    var evPortrait: Float = 0
    var evAstro: Float = 0
    /// La que usa este disparo (se elige al disparar según el modo).
    var shotEV: Float = 0
    /// Calidad HEIC 50…100 por modo (0 = la de iOS).
    var qualityPhoto = 0
    var qualityNight = 0
    var qualityPortrait = 0
    /// La que usa este disparo.
    var heicQuality = 0
    /// HEIF de 10 bits (degradés más suaves, algo más de peso).
    var heif10 = false
    /// Retrato: usar la profundidad AI (Depth Anything) cuando no hay de hardware.
    var portraitAIDepth = false
    /// Antiparpadeo de luces de 50/60 Hz en los tiempos de la ráfaga.
    var antibanding: Antibanding = .auto
    /// Modelo de ruido: escala de la varianza (más = más denoise) y modelo manual de LMC.
    var noiseScale: Float = 1
    var manualNoise: ManualNoise?
    /// Marca de agua de este disparo (nil = ninguna).
    var watermark: WatermarkSpec?

    // MARK: - Larga exposición / Macro
    /// Duración de la ráfaga que se promedia (GCam Long Exposure: ~3 s).
    var longExposureSeconds: Double = 2.5
    /// Recorte digital de Macro con la ultra gran angular (GCam recorta el centro).
    var macroCrop: Float = 2.0

    // MARK: - Video nocturno
    /// Cuánto pesa el frame anterior en el denoise temporal (0 = nada).
    var nightVideoTemporal: Float = 0.75
    var nightVideoGain: Float = 2.0

    // MARK: - Cielo (sky_optimization, MAPA 5.10)
    var astroSkyDarken: Float = 0.35

    /// Estilo de tono por tipo de toma: exposiciones sintéticas en EV respecto de la del visor.
    func toneStyle(for kind: ShotKind) -> ToneStyle {
        var t = baseToneStyle(for: kind)
        t.ev.0 *= max(highlightsScale, 0)
        t.ev.2 *= max(shadowsScale, 0)
        t.contrast = min(max(t.contrast * globalContrastScale, 0), 1)
        t.blackLevel = min(max(t.blackLevel + blackLevelOffset + dehaze * 0.04, 0), 0.15)
        return t
    }

    private func baseToneStyle(for kind: ShotKind) -> ToneStyle {
        let s = hdrStrength
        if neutralBase {
            switch kind {
            case .normal, .longExposure, .highRes:
                return ToneStyle(ev: (-1.5 * s, 0, 1.2 * s), sigma: 0.2, saturation: 1.12, blackLevel: 0.008, contrast: 0.22)
            case .night:
                return ToneStyle(ev: (-1.0 * s, 0, 1.4 * s), sigma: 0.2, saturation: 1.06, blackLevel: 0.012, contrast: 0.18)
            case .astro:
                return ToneStyle(ev: (-1.0 * s, 0, 0.8 * s), sigma: 0.22, saturation: 1.0, blackLevel: 0.03, contrast: 0.20)
            }
        }
        switch kind {
        case .normal, .longExposure, .highRes: return ToneStyle(ev: (-1.5 * s, 0, 0.8 * s), sigma: 0.2, saturation: 1.10,
                                       blackLevel: 0.01, contrast: 0.40)
        case .night:  return ToneStyle(ev: (-1.0 * s, 0, 1.3 * s), sigma: 0.2, saturation: 1.05,
                                       blackLevel: 0.02, contrast: 0.30)
        case .astro:  return ToneStyle(ev: (-1.0 * s, 0, 0.6 * s), sigma: 0.22, saturation: 1.0,
                                       blackLevel: 0.04, contrast: 0.35)
        }
    }
}

struct LookStyle {
    var satShadows: Float
    var satHighlights: Float
    var vibrance: Float
    var clarity: Float
}

extension Tuning {
    /// Saturación y contraste local por tipo de toma. Los valores de foto se
    /// ajustaron con una foto de GCam (saturación media ≈0.42, mucho contraste en
    /// medios tonos, sombras profundas).
    func lookStyle(for kind: ShotKind) -> LookStyle {
        let k = lookSaturation, c = lookClarity * (neutralBase ? 1.2 : 1)
        func sat(_ v: Float) -> Float { 1 + (v - 1) * k }
        // La config manda sobre el estilo de foto; noche y astro se escalan igual.
        let sh = satShadowsGCam.map { $0 / 1.32 } ?? 1, hi = satHighlightsGCam.map { $0 / 1.18 } ?? 1
        switch kind {
        case .normal, .longExposure, .highRes:
            return LookStyle(satShadows: sat(1.32 * sh), satHighlights: sat(1.18 * hi), vibrance: 0.55, clarity: 0.40 * c)
        case .night:
            return LookStyle(satShadows: sat(1.15 * sh), satHighlights: sat(1.15 * hi), vibrance: 0.5, clarity: 0.25 * c)
        case .astro:
            return LookStyle(satShadows: sat(1.05 * sh), satHighlights: sat(1.15 * hi), vibrance: 0.4, clarity: 0.15 * c)
        }
    }
}

struct ToneStyle {
    var ev: (Float, Float, Float)
    var sigma: Float
    var saturation: Float
    var blackLevel: Float
    var contrast: Float
}

/// Antibanding (CONTROL_AE_ANTIBANDING_MODE de Android: 0 apagado, 1 50 Hz, 2 60 Hz, 3 auto).
enum Antibanding: String, Codable, CaseIterable, Identifiable {
    case auto = "Automático"
    case hz50 = "50 Hz"
    case hz60 = "60 Hz"
    case off = "Apagado"
    var id: String { rawValue }

    init?(android v: Int) {
        switch v {
        case 0: self = .off
        case 1: self = .hz50
        case 2: self = .hz60
        case 3: self = .auto
        default: return nil
        }
    }

    /// Medio ciclo de la red eléctrica: la luz parpadea al doble de la frecuencia.
    var period: Double? {
        switch self {
        case .hz50: return 1.0 / 100
        case .hz60: return 1.0 / 120
        case .off: return nil
        case .auto: return Self.regionUses60Hz ? 1.0 / 120 : 1.0 / 100
        }
    }

    /// Países con red de 60 Hz (el resto, 50 Hz).
    static var regionUses60Hz: Bool {
        let r = Locale.current.region?.identifier ?? ""
        return ["US", "CA", "MX", "BR", "CO", "VE", "PE", "EC", "TW", "KR", "PH", "SA", "CR", "PA", "GT", "SV",
                "HN", "NI", "DO", "PR", "CU", "BZ", "BS", "JM", "TT", "GU", "LR"].contains(r)
    }
}

/// Modelo de ruido manual de LMC (NoiseModels.Manual_Noise_Modeler): en unidades
/// de Android, por ISO. Disparo S = a·ISO + b, lectura O = c·ISO² + d.
/// Promedio de los 4 canales Bayer.
struct ManualNoise: Codable, Equatable {
    var a: Double = 4e-7
    var b: Double = 1e-6
    var c: Double = 1e-12
    var d: Double = 2e-7

    /// En la escala de este pipeline (g = ISO / ISO base).
    func model(baseISO: Float) -> NoiseModel {
        let iso = Double(baseISO)
        return NoiseModel(ks: Float(a * iso), os: Float(b), kr2: Float(c * iso * iso), kr: Float(d))
    }
}

struct NoiseModel {
    var ks: Float
    var os: Float
    var kr2: Float
    var kr: Float

    func scaled(_ k: Float) -> NoiseModel {
        NoiseModel(ks: ks * k, os: os * k, kr2: kr2 * k, kr: kr * k)
    }

    /// Varianza del ruido para una señal x (normalizada), con ganancia analógica g y digital d.
    func variance(signal x: Float, analogGain g: Float, digitalGain d: Float = 1) -> Float {
        let shot = ks * g * d + os
        let read = d * d * (kr2 * g * g + kr)
        return shot * max(x, 0) + read
    }

    /// EstimateSnr de GCam (MAPA 5.6): señal 0.18 (gris medio) si no hay medida.
    func snr(signal x: Float = 0.18, analogGain g: Float) -> Float {
        return x / sqrt(max(variance(signal: x, analogGain: g), 1e-12))
    }
}

/// Interpolación lineal en tabla (clave → valor), con valores fijos fuera del rango.
/// Es como GCam interpola sus mapas por SNR.
func interpolate(_ table: [(Float, Float)], at x: Float) -> Float {
    guard let first = table.first, let last = table.last else { return 0 }
    if x <= first.0 { return first.1 }
    if x >= last.0 { return last.1 }
    for i in 0..<(table.count - 1) {
        let (x0, y0) = table[i]
        let (x1, y1) = table[i + 1]
        if x >= x0 && x <= x1 {
            let t = (x - x0) / (x1 - x0)
            return y0 + t * (y1 - y0)
        }
    }
    return last.1
}

/// Exposure compensation para ráfagas cortas (MAPA 5.4, CalculateExposureCompensationStopsForPartialBurst).
func partialBurstCompensationEV(snrOneFrame snr: Float, expectedFrames: Int, actualFrames: Int,
                                nightFactor: Float = 0, target: Float = 1.25) -> Float {
    let n = Float(max(actualFrames, 1))
    if n.squareRoot() * snr >= target { return 0 }
    let nThreshold = min(max((target * target) / max(snr * snr, 1e-6), 1), Float(max(expectedFrames, 1)))
    let denom = nThreshold.squareRoot() - 1
    let frac: Float = denom > 0 ? max(0, (nThreshold.squareRoot() - n.squareRoot()) / denom) : 0
    let ecMin = interpolate([(0.25, -1.0), (0.5, -0.3), (1.25, 0)], at: snr)
    var ec = min(max(frac * ecMin, ecMin), 0)
    let nf = nightFactor > 0 ? nightFactor : 1
    ec *= nf
    return ec
}
