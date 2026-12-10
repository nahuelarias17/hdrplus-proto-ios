import Foundation

/// Configs de GCam (.xml y .agc). Todas son un `<map>` de SharedPreferences de
/// Android, pero cada modder guarda el procesado a su manera. Este archivo tiene:
///
/// 1. Un lector universal (`PrefsParser`): `<string>`, `<int>`, `<long>`,
///    `<float>`, `<boolean>` y `<set>`.
/// 2. Un esquema propio por lente (`XMLLook`): saturación, nitidez, denoise,
///    contraste, sombras/luces, niveles, exposición, balance R/G/B, saturación y
///    tono por color, curva de gamma y LUT.
/// 3. Un adaptador por familia que traduce sus claves a ese esquema:
///    - BSG / MGC (`*_pthcr_key_<id>`): el nombre de cada clave trae el valor
///      original de la librería en hex (`Saturation_a_3f80_0000` = 1.0), así que
///      se aplica la proporción valor / original.
///    - LMC 8.4 (`lib_*_key_<lente>`): valores en hex que son floats o
///      instrucciones ARM64 (fmov / movz / movk) parcheadas en la librería.
///    - AGC / BigKaka (`.agc`): multiplicadores y menús ("Off (as in library)").
///    - Clásico (trCam / LibPatcher, `lib_*_key` con 1000 = ×1).
/// 4. Un informe de lo aplicado y lo omitido, con el motivo.
struct GCamXMLConfig {
    enum Lens: Hashable, CaseIterable {
        case main, wide, tele, mp48, front

        var label: String {
            switch self {
            case .main: return "principal"
            case .wide: return "ultra gran angular"
            case .tele: return "tele"
            case .mp48: return "48 MP"
            case .front: return "frontal"
            }
        }

        /// Sufijos del formato clásico.
        var libSuffix: String {
            switch self {
            case .main, .front: return ""
            case .wide: return "_wide"
            case .tele: return "_tele"
            case .mp48: return "_48"
            }
        }

        var toneSuffix: String { self == .front ? "_f" : libSuffix }
    }

    enum Modder: String {
        case bsg = "BSG / MGC"
        case lmc = "LMC"
        case agc = "AGC (BigKaka)"
        case classic = "Clásico (trCam / LibPatcher)"
    }

    let name: String
    let fileExtension: String
    let values: [String: String]
    let modder: Modder
    let profiles: [Lens: XMLLook]
    let report: XMLImportReport
    /// Perfiles que trae el archivo (AGC: p0, p1…; LMC: normal, HSL, LDR).
    /// Vacío si hay uno solo.
    let styleProfiles: [XMLStyleProfile]
    let selectedProfile: Int

    // MARK: - Carga

    init(name: String, fileExtension: String = "xml", values: [String: String], profile: Int? = nil,
         colorMod: Bool = true) {
        self.name = name
        self.fileExtension = fileExtension
        self.values = values
        let modder = XMLAdapters.detect(values, fileExtension: fileExtension)
        self.modder = modder
        let found = XMLAdapters.styleProfiles(modder, values)
        styleProfiles = found.count > 1 ? found : []
        let chosen = profile.flatMap { p in found.contains { $0.id == p } ? p : nil } ?? found.first?.id ?? 0
        selectedProfile = chosen
        var b = XMLBuilder(modder: modder, total: values.count, profile: chosen)
        b.colorMod = colorMod
        XMLAdapters.run(modder, values, &b)
        profiles = b.finish()
        report = b.report
    }

    init?(url: URL, profile: Int? = nil, colorMod: Bool = true) {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let parser = PrefsParser()
        let xml = XMLParser(data: data)
        xml.delegate = parser
        // Tolerante: si el archivo viene cortado se usa lo que se alcanzó a leer.
        _ = xml.parse()
        guard !parser.values.isEmpty else { return nil }
        self.init(name: url.deletingPathExtension().lastPathComponent,
                  fileExtension: url.pathExtension.lowercased(), values: parser.values, profile: profile,
                  colorMod: colorMod)
    }

    var nickname: String? {
        (values["pref_config_nickname_key"] ?? values["lib_profile_title_key_p0_0"]).flatMap { $0.isEmpty ? nil : $0 }
    }
    var changelog: String? { values["pref_config_changelog_key"].flatMap { $0.isEmpty ? nil : $0 } }

    func number(_ key: String) -> Float? { XMLValue.number(values[key]) }

    // MARK: - Procesado → Tuning

    /// Aplica el perfil de la lente al tuning del disparo. Si el XML no trae
    /// nada para esa lente se usa el de la principal (como GCam, que comparte
    /// la librería). Devuelve cuántos ajustes se usaron.
    @discardableResult
    func apply(to t: inout Tuning, lens: Lens) -> Int {
        guard let look = profiles[lens] ?? profiles[.main] else { return 0 }
        if let v = look.saturation { t.lookSaturation *= v }
        if let v = look.sharpen { t.sharpenGlobalScale = min(t.sharpenGlobalScale * v, 1.5) }
        if let v = look.lumaDenoise { t.lumaDenoiseScale *= v }
        if let v = look.chromaDenoise { t.chromaDenoiseMultiplier *= v }
        if let v = look.spatialDenoise { t.spatialDenoiseScale *= v }
        if let v = look.mergeRobustness { t.mergeRobustness *= v }
        if let v = look.contrast { t.globalContrastScale *= v }
        if let v = look.clarity { t.lookClarity *= v }
        if let v = look.shadows { t.shadowsScale *= v }
        if let v = look.highlights { t.highlightsScale *= v }
        if let v = look.blackOffset { t.blackLevelOffset += v }
        if let v = look.whiteScale { t.whitePointScale *= v }
        if let v = look.dehaze { t.dehaze = v }
        if let v = look.exposureGain { t.exposureGain *= v }
        if let g = look.gains { t.channelGains *= g }
        if let s = look.hueSat { t.hueSat = zip(t.hueSat, s).map { $0 * $1 } }
        if let s = look.hueShift { t.hueShift = zip(t.hueShift, s).map { $0 + $1 } }
        if let c = look.curve {
            t.toneCurve = c
            // La curva del modder va sobre el HDR+ de Google, no sobre el look de iCam.
            t.neutralBase = true
        }
        if let l = look.lut { t.lutName = l }
        if let v = look.lutIntensity { t.lutIntensity = v }
        if let v = look.vibrance { t.vibranceBoost += v }
        if let v = look.vignette { t.vignette = v }
        if let v = look.satShadows { t.satShadowsGCam = v }
        if let v = look.satHighlights { t.satHighlightsGCam = v }
        return look.count
    }

    // MARK: - Botones rápidos de LMC

    /// Exposición del botón EXP (Helper.GetAeCompension de LMC 8.4): un valor
    /// por modo y por lente, en pasos del AE de Android (1/6 EV en los Pixel).
    func autoExposure(lens: Lens, mode: CaptureMode) -> Float? {
        let key: String
        if mode == .portrait { key = "pref_exposure_portrait_option_available_key" }
        else if mode == .night { key = "pref_exposure_ns_option_available_key" }
        else if lens == .front { key = "pref_exposure_front_option_available_key" }
        else if lens == .tele { key = "pref_exposure_tele_key" }
        else if lens == .wide { key = "pref_exposure_wide_key" }
        else { key = "pref_exposure_option_available_key" }
        return number(key).map { min(max($0 / 6, -2), 2) }
    }

    /// Estado de los botones que trae la config (la clave que cada botón escribe en LMC).
    /// pref_show_button_* no se usa: los botones tienen su lugar fijo en el modo o en Configuración.
    var lmcButtonState: [LMCButton: Bool] {
        var on: [LMCButton: Bool] = [:]
        for b in LMCButton.allCases {
            if let v = number(b.prefKey) { on[b] = v != 0 }
        }
        return on
    }

    // MARK: - Opciones de la app (pref_*) → AppSettings / Tuning

    /// Claves de opciones de la app que tienen equivalente acá.
    static let prefKeys: Set<String> = [
        "pref_frames_key", "pref_exposure_compensation_key", "pref_camera_selfie_mirror_key",
        "pref_volume_key_action", "pref_camera_recordlocation_key", "pref_camera_raw_output_key",
        "pref_camera_grid_lines_mode", "pref_video_stabilization_key", "pref_maxexpsec_key", "key_aspect_ratio",
        "pref_frames_hdr_key", "pref_frames_ns_key", "pref_frame_count_key", "pref_frame_count_ns_key",
        "pref_frame_count_astro_key", "pref_expcomp_key", "pref_expcomp_ns_key", "pref_expcomp_portrait_key",
        "pref_qjpg_key", "pref_antibanding_key", "pref_noise_model_key",
    ]

    /// Opciones que se aplican a la app (no al procesado de cada foto).
    static func isAppKey(_ k: String) -> Bool {
        if prefKeys.contains(k) || mgc61Keys.contains(k) || k.hasPrefix("icam_") || k.hasPrefix("pref_show_button_")
            || k.hasPrefix("pref_noise_modeler_manual_") { return true }
        if LMCButton.allCases.contains(where: { $0.prefKey == k }) { return true }
        return [
            "pref_prefix_key", "prefix_key", "pref_vid_prefix_key", "pref_vibro_key", "pref_vibro_button_key",
            "pref_photo_watermark_key", "pref_watermark_type_key", "pref_watermark_title_key",
            "pref_bitrate_key", "pref_config_nickname_key",
        ].contains(k)
    }

    func applyPrefs(to s: inout AppSettings, tuning t: inout Tuning, exposure: inout Float) {
        if let f = number("pref_frames_key"), f > 0 { t.burstCount = min(max(Int(f), 2), 15) }
        if let ev = number("pref_exposure_compensation_key") { exposure = min(max(ev, -2), 2) }
        if let v = values["pref_camera_selfie_mirror_key"] { s.mirrorFront = v == "1" || v == "true" }
        if let v = values["pref_volume_key_action"] { s.volumeShutter = v == "shutter" }
        if let v = values["pref_camera_recordlocation_key"] { s.saveLocation = v == "1" || v == "true" }
        if let v = values["pref_camera_raw_output_key"] { s.saveRAW = v == "1" || v == "true" }
        if let g = number("pref_camera_grid_lines_mode") {
            switch Int(g) {
            case 1: s.grid = .thirds
            case 2: s.grid = .fourths
            case 3: s.grid = .golden
            default: s.grid = .none
            }
        }
        if let v = number("pref_video_stabilization_key") {
            s.video.stabilization = v > 0 ? (s.video.stabilization == .off ? .standard : s.video.stabilization) : .off
        }
        if let ms = number("pref_maxexpsec_key"), ms > 0 {
            // GCam: exposición máxima por frame de Astro, en ms.
            t.astroMaxFrameSeconds = Double(ms) / 1000
        }
        if let v = values["key_aspect_ratio"], let a = Int(v) {
            s.aspect = a == 2 ? .wide : (a == 3 ? .square : .full)
        }
        applyProcessingPrefs(to: &t)
        applyMGC61Prefs(to: &t)
        applyOutputPrefs(to: &s, tuning: &t)
    }

    /// Cuadros, exposición, calidad, antibanding y modelo de ruido por modo
    /// (LMC: pref_frames_hdr/ns, pref_qjpg, pref_noise_modeler_manual_*;
    /// AGC: pref_frame_count*, pref_expcomp*; los dos: pref_antibanding).
    private func applyProcessingPrefs(to t: inout Tuning) {
        func n(_ base: String) -> Float? { number(base + "_key") ?? number(base) }
        func count(_ base: String) -> Int? { n(base).flatMap { $0 > 0 ? Int($0) : nil } }
        if let f = count("pref_frames_hdr") ?? count("pref_frame_count") { t.burstCount = min(max(f, 2), 30) }
        if let f = count("pref_frames_ns") ?? count("pref_frame_count_ns") { t.nightFrameCount = min(max(f, 4), 60) }
        if let f = count("pref_frame_count_astro") { t.astroMaxFrames = min(max(f, 10), 600) }
        // Exposición: en EV, o en pasos de 1/6 EV si viene como entero grande.
        func ev(_ v: Float) -> Float { min(max(abs(v) <= 4 ? v : v / 6, -2), 2) }
        if let v = n("pref_expcomp") { t.evPhoto = ev(v) }
        if let v = n("pref_expcomp_ns") { t.evNight = ev(v) }
        if let v = n("pref_expcomp_portrait") { t.evPortrait = ev(v) }
        if let q = n("pref_qjpg") ?? n("pref_quality_jpg_option_available"), q >= 50 {
            let v = min(Int(q), 100)
            t.qualityPhoto = v; t.qualityNight = v; t.qualityPortrait = v
        }
        if let a = n("pref_antibanding").flatMap({ Antibanding(android: Int($0)) }) { t.antibanding = a }
        // Modelo de ruido manual: opción 118 ("MANUAL NOISE MODELER") de LMC.
        if n("pref_noise_model") == 118 {
            func avg(_ p: String) -> Double? {
                let v = (0..<4).compactMap { number("pref_noise_modeler_manual_\(p)_\($0)_key") }
                return v.isEmpty ? nil : Double(v.reduce(0, +)) / Double(v.count)
            }
            if let a = avg("a"), let b = avg("b"), let c = avg("c"), let d = avg("d") {
                t.manualNoise = ManualNoise(a: a, b: b, c: c, d: d)
            }
        }
    }
}

// MARK: - Esquema unificado

/// Ajustes de una lente, en la escala de este pipeline. nil = no tocar.
struct XMLLook {
    var saturation: Float?
    var sharpen: Float?
    var lumaDenoise: Float?
    var chromaDenoise: Float?
    var spatialDenoise: Float?
    var mergeRobustness: Float?
    var contrast: Float?
    var clarity: Float?
    var shadows: Float?
    var highlights: Float?
    var blackOffset: Float?
    var whiteScale: Float?
    var dehaze: Float?
    var exposureGain: Float?
    /// Multiplicadores R, G, B.
    var gains: SIMD3<Float>?
    /// Rojo, amarillo, verde, cian, azul, magenta.
    var hueSat: [Float]?
    var hueShift: [Float]?
    /// 33 puntos, de sRGB a sRGB.
    var curve: [Float]?
    var lut: String?
    /// 0…1: mezcla de la LUT con la imagen.
    var lutIntensity: Float?
    /// Vibrance: −1…1, empuja los colores poco saturados (como CIVibrance).
    var vibrance: Float?
    /// Viñeta 0…1 (modo Leica).
    var vignette: Float?
    /// Saturación de sombras y luces de GCam (ColorSatAdj), absoluta.
    var satShadows: Float?
    var satHighlights: Float?

    var count: Int {
        let scalars: [Float?] = [saturation, sharpen, lumaDenoise, chromaDenoise, spatialDenoise, mergeRobustness,
                                 contrast, clarity, shadows, highlights, blackOffset, whiteScale, dehaze, exposureGain,
                                 lutIntensity, vibrance, vignette, satShadows, satHighlights]
        return scalars.compactMap { $0 }.count + (gains != nil ? 1 : 0) + (hueSat != nil ? 1 : 0)
            + (hueShift != nil ? 1 : 0) + (curve != nil ? 1 : 0) + (lut != nil ? 1 : 0)
    }
}

/// Un estilo dentro del archivo, para elegir en la interfaz.
struct XMLStyleProfile: Identifiable, Hashable {
    let id: Int
    let title: String
}

/// Normalización de rangos. Cada modder usa su escala: multiplicadores 0–2,
/// porcentajes 0–100 (o 0–200), milésimas (1000 = ×1) o desplazamientos con
/// signo. Todo se lleva a la escala de este pipeline con topes, para no quemar
/// ni sobresaturar.
enum XMLNorm {
    /// Multiplicador con neutro 1.
    static func factor(_ x: Float) -> Float? {
        guard x.isFinite, x > 0 else { return nil }
        if x <= 4 { return x }            // 0–2 / 0–4: ya es ×
        if x <= 400 { return x / 100 }    // porcentaje: 100 = ×1
        if x <= 4000 { return x / 1000 }  // milésimas: 1000 = ×1
        return nil
    }

    /// Desplazamiento con neutro 0, llevado a −1…1.
    static func offset(_ x: Float) -> Float? {
        guard x.isFinite else { return nil }
        if abs(x) <= 1 { return x }
        if abs(x) <= 100 { return x / 100 }
        if abs(x) <= 1000 { return x / 1000 }
        return nil
    }

    /// Valor 0…1 desde 0–1 o 0–100.
    static func unit(_ x: Float) -> Float? {
        guard x.isFinite, x >= 0 else { return nil }
        return x <= 1 ? x : (x <= 100 ? x / 100 : nil)
    }

    /// Suaviza un multiplicador: las librerías de GCam empujan con
    /// coeficientes internos mucho más fuertes que un control lineal (las
    /// configs "vivid" llevan la saturación de la librería a ×2,25–×3). Se toma
    /// una potencia < 1 y un tope simétrico.
    static func soft(_ f: Float, _ k: Float = 0.5, limit: Float = 2) -> Float {
        min(max(pow(max(f, 1e-3), k), 1 / limit), limit)
    }

    /// Lleva una curva de n puntos (x = i/(n−1)) a 33 puntos.
    static func resample(_ p: [Float], to n: Int = 33) -> [Float] {
        guard p.count >= 2 else { return (0..<n).map { Float($0) / Float(n - 1) } }
        return (0..<n).map { j in
            let f = Float(j) / Float(n - 1) * Float(p.count - 1)
            let i = min(Int(f), p.count - 2)
            return p[i] + (p[i + 1] - p[i]) * (f - Float(i))
        }
    }

    /// Gamma de la librería de GCam (33 puntos), sacada de los valores
    /// originales que BSG escribe en los nombres de las claves gamma0…gamma32.
    static let gcamGamma: [Float] = [
        0, 0.00396, 0.01841, 0.04384, 0.07348, 0.10486, 0.13715, 0.17029, 0.20467, 0.2404, 0.27755,
        0.31608, 0.3554, 0.39441, 0.43256, 0.46918, 0.50511, 0.54063, 0.57559, 0.61008, 0.64407,
        0.67738, 0.71007, 0.74216, 0.77364, 0.80453, 0.83482, 0.86442, 0.89315, 0.92052, 0.94721,
        0.97373, 1,
    ]
}

/// Qué se aplicó y qué no, con el motivo.
struct XMLImportReport {
    var modder: GCamXMLConfig.Modder
    var total = 0
    var applied: [String: Int] = [:]
    var unchanged = 0
    var otherProfile = 0
    var skipped: [String: Int] = [:]
    var lenses: [String] = []
    var notes: [String] = []

    var appliedCount: Int { applied.values.reduce(0, +) }
    var skippedCount: Int { skipped.values.reduce(0, +) }

    var summary: String {
        "\(modder.rawValue) · \(total) claves: \(appliedCount) aplicadas, \(unchanged) sin cambios, \(skippedCount) omitidas"
            + (otherProfile > 0 ? ", \(otherProfile) de otros perfiles" : "")
    }

    /// Detalle para mostrar en Configuración.
    var lines: [String] {
        var out: [String] = []
        if !lenses.isEmpty { out.append("Lentes: " + lenses.joined(separator: " · ")) }
        for (k, n) in applied.sorted(by: { $0.value > $1.value }) { out.append("✓ \(k): \(n)") }
        for (k, n) in skipped.sorted(by: { $0.value > $1.value }) { out.append("— \(k): \(n)") }
        out += notes
        return out
    }
}

// MARK: - Valores

enum XMLValue {
    /// Número decimal ("1.25", "4.0 (ON)", "-19"). nil si está vacío o no es número.
    static func number(_ s: String?) -> Float? {
        guard var t = s?.trimmingCharacters(in: .whitespaces), !t.isEmpty else { return nil }
        if let sp = t.firstIndex(of: " ") { t = String(t[..<sp]) }
        return Float(t)
    }

    /// Hex en el orden de la memoria (little endian), como lo guarda LMC: un
    /// float, un double o una instrucción ARM64 con el valor inmediato.
    static func decodePatch(_ s: String) -> Float? {
        let h = s.trimmingCharacters(in: .whitespaces)
        guard h.count == 8 || h.count == 16, h.allSatisfy(\.isHexDigit) else { return nil }
        var bytes: [UInt8] = []
        var i = h.startIndex
        while i < h.endIndex {
            let j = h.index(i, offsetBy: 2)
            bytes.append(UInt8(h[i..<j], radix: 16) ?? 0)
            i = j
        }
        if bytes.count == 8 {
            let bits = bytes.enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
            let d = Double(bitPattern: bits)
            return d.isFinite ? Float(d) : nil
        }
        let u = bytes.enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) }
        // FMOV (escalar, inmediato): 0x1E201000 | tipo<<22 | imm8<<13 | Rd.
        if u & 0xFF20_1FE0 == 0x1E20_1000 {
            return fmovImmediate(UInt8((u >> 13) & 0xFF))
        }
        // MOVZ / MOVK: el inmediato de 16 bits va a la parte alta de un float
        // (32 bits, hw = 1) o de un double (64 bits, hw = 3).
        let op = u & 0x7F80_0000
        if op == 0x5280_0000 || op == 0x7280_0000 {
            let sf = u >> 31, hw = (u >> 21) & 3, imm = UInt64((u >> 5) & 0xFFFF)
            if sf == 1 && hw == 3 { return Float(Double(bitPattern: imm << 48)) }
            if sf == 0 && hw == 1 { return Float(bitPattern: UInt32(imm << 16)) }
            return Float(imm << (16 * UInt64(hw)))
        }
        let f = Float(bitPattern: u)
        return f.isFinite && (f == 0 || (abs(f) > 1e-6 && abs(f) < 1e6)) ? f : nil
    }

    /// VFPExpandImm de ARM para precisión simple.
    static func fmovImmediate(_ imm8: UInt8) -> Float {
        let a = UInt32(imm8 >> 7) & 1, b = UInt32(imm8 >> 6) & 1
        let cd = UInt32(imm8 >> 4) & 3, efgh = UInt32(imm8) & 0xF
        let exp = ((b ^ 1) << 7) | (b == 1 ? 0x7C : 0) | cd
        return Float(bitPattern: (a << 31) | (exp << 23) | (efgh << 19))
    }

    /// Valor original escrito en el nombre de una clave de BSG ("3f80_0000" = 1.0).
    static func hexDefault(_ s: String) -> Float? {
        let h = s.replacingOccurrences(of: "_", with: "")
        guard h.allSatisfy(\.isHexDigit) else { return nil }
        if h.count == 8, let u = UInt32(h, radix: 16) {
            let f = Float(bitPattern: u)
            return f.isFinite ? f : nil
        }
        if h.count == 16, let u = UInt64(h, radix: 16) {
            let d = Double(bitPattern: u)
            return d.isFinite ? Float(d) : nil
        }
        return nil
    }
}

// MARK: - Acumulador

/// Junta los valores de cada familia de claves por lente y los resume en un
/// XMLLook (media geométrica para multiplicadores, con tope).
struct XMLBuilder {
    /// Botón JAWB de LMC (ColorMod): si está apagado, la saturación y el tono
    /// por color de las opciones pref_satCCT / pref_*_hue no se aplican.
    var colorMod = true
    enum Field: Hashable {
        case saturation, sharpen, luma, chroma, spatial, merge, contrast, clarity
        case shadows, highlights, white, exposure, black, dehaze, vibrance, vignette, lutIntensity
        case satShadows, satHighlights
        case gain(Int), hueSat(Int), hueShift(Int)

        var label: String {
            switch self {
            case .saturation: return "Saturación"
            case .sharpen: return "Nitidez"
            case .luma: return "Denoise de luma"
            case .chroma: return "Denoise de croma"
            case .spatial: return "Denoise espacial"
            case .merge: return "Merge (robustez)"
            case .contrast: return "Contraste"
            case .clarity: return "Contraste local"
            case .shadows: return "Sombras"
            case .highlights: return "Luces"
            case .white: return "Punto blanco"
            case .exposure: return "Exposición"
            case .black: return "Negros"
            case .dehaze: return "Dehaze"
            case .vibrance: return "Vibrance"
            case .vignette: return "Viñeta"
            case .lutIntensity: return "Intensidad de LUT"
            case .satShadows: return "Saturación de sombras"
            case .satHighlights: return "Saturación de luces"
            case .gain: return "Balance R/G/B"
            case .hueSat: return "Saturación por color"
            case .hueShift: return "Tono por color"
            }
        }

        var additive: Bool {
            switch self {
            case .black, .dehaze, .hueShift, .vibrance, .vignette, .lutIntensity: return true
            default: return false
            }
        }
    }

    var report: XMLImportReport
    private var acc: [GCamXMLConfig.Lens: [Field: [Float]]] = [:]
    private var curves: [GCamXMLConfig.Lens: [Int: (value: Float, original: Float)]] = [:]
    private var gamma: [GCamXMLConfig.Lens: Float] = [:]
    private var lut: String?
    private var lensNames: [GCamXMLConfig.Lens: [String]] = [:]
    /// Curvas enteras (33 puntos, sRGB → sRGB) que se encadenan después de la gamma.
    private var layers: [GCamXMLConfig.Lens: [[Float]]] = [:]
    /// Perfil elegido (AGC p0, p1…; LMC 0 normal, 1 HSL, 2 LDR).
    let profile: Int

    init(modder: GCamXMLConfig.Modder, total: Int, profile: Int = 0) {
        report = XMLImportReport(modder: modder, total: total)
        self.profile = profile
    }

    /// Curva de tono absoluta (x = i/(n−1)), de las que el modder dibuja a mano.
    mutating func toneCurve(_ lens: GCamXMLConfig.Lens, _ points: [Float], label: String = "Curva de tono") {
        let c = XMLNorm.resample(points)
        guard zip(c, c.dropFirst()).allSatisfy({ $0 <= $1 + 1e-3 }), (c.last ?? 0) > 0.4,
              c.enumerated().contains(where: { abs($0.element - Float($0.offset) / 32) > 0.003 }) else {
            skip("Curva incompleta, plana o desactivada"); return
        }
        layers[lens, default: []].append(c.map { min(max($0, 0), 1) })
        report.applied[label, default: 0] += points.count
    }

    /// Gamma propia que reemplaza la de la librería: se aplica la diferencia
    /// contra la gamma original de GCam.
    mutating func gammaCurve(_ lens: GCamXMLConfig.Lens, _ points: [Float]) {
        let v = XMLNorm.resample(points), o = XMLNorm.gcamGamma
        guard zip(v, v.dropFirst()).allSatisfy({ $0 <= $1 + 1e-3 }), (v.last ?? 0) > 0.4 else {
            skip("Curva incompleta, plana o desactivada"); return
        }
        let delta: [Float] = (0...32).map { j in
            let u = Float(j) / 32
            var k = 0
            while k < 31 && o[k + 1] < u { k += 1 }
            let t = min(max((u - o[k]) / max(o[k + 1] - o[k], 1e-6), 0), 1)
            return min(max(v[k] + (v[k + 1] - v[k]) * t, 0), 1)
        }
        layers[lens, default: []].append(delta)
        report.applied["Curva de gamma", default: 0] += points.count
    }

    mutating func add(_ lens: GCamXMLConfig.Lens, _ f: Field, _ v: Float) {
        guard v.isFinite else { skip("Valor inválido"); return }
        acc[lens, default: [:]][f, default: []].append(v)
        report.applied[f.label, default: 0] += 1
    }

    /// Proporción valor / original; si es ~1 cuenta como sin cambios.
    mutating func ratio(_ lens: GCamXMLConfig.Lens, _ f: Field, _ v: Float, _ original: Float, power: Float = 1) {
        guard original != 0, v.isFinite else { skip("Sin valor de referencia"); return }
        let r = v / original
        guard r > 0 else { skip("Desactivada en el XML (≤ 0)"); return }
        if abs(r - 1) < 0.002 { unchanged(); return }
        add(lens, f, pow(r, power))
    }

    mutating func curvePoint(_ lens: GCamXMLConfig.Lens, _ index: Int, _ v: Float, _ original: Float) {
        curves[lens, default: [:]][index] = (v, original)
        report.applied["Curva de gamma", default: 0] += 1
    }

    mutating func globalGamma(_ lens: GCamXMLConfig.Lens, ratio r: Float) {
        guard r > 0, abs(r - 1) > 0.002 else { unchanged(); return }
        gamma[lens] = r
        report.applied["Curva de gamma", default: 0] += 1
    }

    mutating func setLUT(_ name: String) {
        lut = name
        report.applied["LUT", default: 0] += 1
    }

    mutating func unchanged() { report.unchanged += 1 }
    mutating func otherProfile() { report.otherProfile += 1 }
    mutating func skip(_ why: String) { report.skipped[why, default: 0] += 1 }
    mutating func note(_ s: String) { report.notes.append(s) }
    mutating func lensName(_ lens: GCamXMLConfig.Lens, _ id: String) {
        if !(lensNames[lens] ?? []).contains(id) { lensNames[lens, default: []].append(id) }
    }

    mutating func finish() -> [GCamXMLConfig.Lens: XMLLook] {
        var out: [GCamXMLConfig.Lens: XMLLook] = [:]
        for lens in GCamXMLConfig.Lens.allCases {
            if let ids = lensNames[lens] { report.lenses.append("\(ids.joined(separator: ", ")) → \(lens.label)") }
            var look = XMLLook()
            for (f, vals) in acc[lens] ?? [:] where !vals.isEmpty {
                let v: Float
                if f.additive {
                    v = vals.reduce(0, +) / Float(vals.count)
                } else {
                    // Media geométrica, con tope para que un valor raro no rompa la foto.
                    let g = exp(vals.map { log(max($0, 1e-4)) }.reduce(0, +) / Float(vals.count))
                    v = min(max(g, 0.25), 4)
                }
                switch f {
                case .saturation: look.saturation = min(v, 2.5)
                case .sharpen: look.sharpen = v
                case .luma: look.lumaDenoise = v
                case .chroma: look.chromaDenoise = v
                case .spatial: look.spatialDenoise = v
                case .merge: look.mergeRobustness = v
                case .contrast: look.contrast = v
                case .clarity: look.clarity = v
                case .shadows: look.shadows = v
                case .highlights: look.highlights = v
                case .white: look.whiteScale = v
                case .exposure: look.exposureGain = min(max(v, 0.5), 2)
                case .black: look.blackOffset = min(max(v, -0.05), 0.08)
                case .dehaze: look.dehaze = min(max(v, 0), 1)
                case .vibrance: look.vibrance = min(max(v, -1), 1)
                case .vignette: look.vignette = min(max(v, 0), 0.8)
                case .lutIntensity: look.lutIntensity = min(max(v, 0), 1)
                case .satShadows: look.satShadows = min(max(v, 0), 2.5)
                case .satHighlights: look.satHighlights = min(max(v, 0), 2.5)
                case .gain(let c):
                    var g = look.gains ?? SIMD3<Float>(1, 1, 1)
                    g[c] = min(max(v, 0.5), 2)
                    look.gains = g
                case .hueSat(let i):
                    var s = look.hueSat ?? [Float](repeating: 1, count: 6)
                    s[i] = min(max(v, 0), 2.5)
                    look.hueSat = s
                case .hueShift(let i):
                    var s = look.hueShift ?? [Float](repeating: 0, count: 6)
                    s[i] = min(max(v, -60), 60)
                    look.hueShift = s
                }
            }
            var curve = makeCurve(curves[lens] ?? [:], gamma: gamma[lens])
            for layer in layers[lens] ?? [] {
                let base = curve ?? (0...32).map { Float($0) / 32 }
                curve = base.map { curve33(layer, $0) }
            }
            if let curve { look.curve = curve }
            if let lut { look.lut = lut }
            if look.count > 0 { out[lens] = look }
        }
        return out
    }

    private func curve33(_ c: [Float], _ x: Float) -> Float {
        let f = min(max(x, 0), 1) * 32
        let i = min(Int(f), 31)
        return c[i] + (c[i + 1] - c[i]) * (f - Float(i))
    }

    /// Curva delta: la de la librería ya está "dentro" de la imagen (sRGB), así
    /// que se aplica valor(x) en el punto donde original(x) = u.
    private mutating func makeCurve(_ pts: [Int: (value: Float, original: Float)], gamma: Float?) -> [Float]? {
        var curve: [Float] = (0...32).map { Float($0) / 32 }
        var changed = false
        if pts.count >= 8, let n = pts.keys.max() {
            let v = (0...n).compactMap { pts[$0]?.value }
            let o = (0...n).compactMap { pts[$0]?.original }
            let monotonic = { (a: [Float]) in zip(a, a.dropFirst()).allSatisfy { $0 <= $1 + 1e-4 } }
            if v.count == n + 1, o.count == n + 1, monotonic(v), monotonic(o), (v.last ?? 0) > 0.5,
               zip(v, o).contains(where: { abs($0 - $1) > 0.002 }) {
                curve = curve.map { u in
                    // x tal que original(x) = u, interpolado por tramos.
                    var k = 0
                    while k < n - 1 && o[k + 1] < u { k += 1 }
                    let span = max(o[k + 1] - o[k], 1e-6)
                    let t = min(max((u - o[k]) / span, 0), 1)
                    return min(max(v[k] + (v[k + 1] - v[k]) * t, 0), 1)
                }
                changed = true
            } else if !pts.isEmpty {
                report.applied["Curva de gamma", default: 0] -= pts.count
                skip("Curva de gamma incompleta o desactivada")
            }
        }
        if let g = gamma {
            // Más gamma = más claro (x^(1/γ)); se aplica como proporción.
            curve = curve.map { pow(max($0, 0), 1 / g) }
            changed = true
        }
        return changed ? curve : nil
    }
}

// MARK: - Adaptadores

enum XMLAdapters {
    static func detect(_ v: [String: String], fileExtension: String) -> GCamXMLConfig.Modder {
        if v.keys.contains(where: { $0.contains("_pthcr_key_") }) { return .bsg }
        if fileExtension == "agc" || v.keys.contains("lib_custom_patch_count_key")
            || v.values.contains(where: { $0.hasPrefix("Off (as in") }) { return .agc }
        let hexLib = v.filter { $0.key.hasPrefix("lib_") && XMLValue.decodePatch($0.value) != nil
            && $0.value.contains(where: { $0.isLetter }) }
        if hexLib.count >= 5 { return .lmc }
        return .classic
    }

    static func run(_ m: GCamXMLConfig.Modder, _ v: [String: String], _ b: inout XMLBuilder) {
        var used = Set<String>()
        switch m {
        case .bsg: bsg(v, &b, &used)
        case .lmc: lmc(v, &b, &used)
        case .agc: agc(v, &b, &used)
        case .classic: break
        }
        generic(v, &b, &used)
        mgc61(v, &b, &used)
        classic(v, &b, &used)
        // Lo que queda: opciones de la app.
        for (k, val) in v where !used.contains(k) {
            if GCamXMLConfig.isAppKey(k) {
                b.report.applied["Opciones de la app", default: 0] += 1
            } else if val.isEmpty {
                b.unchanged()
            } else if isSensorCalibration(k) {
                b.skip("Calibración del sensor original (AWB, ruido, matriz)")
            } else {
                b.skip("Opción de la app de Android sin equivalente")
            }
        }
    }

    static func isSensorCalibration(_ k: String) -> Bool {
        let l = k.lowercased()
        return l.hasPrefix("gawb_") || l.hasPrefix("user_nm") || l.contains("custom_cct") || l.contains("noise_model")
            || l.contains("_nm_") || l.contains("iso_noise") || l.contains("color_correction")
            || ["lib_rr_key", "lib_rg_key", "lib_rb_key", "lib_gr_key", "lib_gg_key", "lib_gb_key",
                "lib_br_key", "lib_bg_key", "lib_bb_key"].contains(l)
    }

    /// Lentes auxiliares por orden de ID: la primera es la ultra gran angular y
    /// la segunda el tele (como las numera Android en la mayoría de los equipos).
    static func lensMap(ids: Set<String>, main: String?, front: String?, b: inout XMLBuilder,
                        tele explicit: String? = nil) -> [String: GCamXMLConfig.Lens] {
        var map: [String: GCamXMLConfig.Lens] = [:]
        if let main { map[main] = .main }
        if let front { map[front] = .front }
        if let explicit { map[explicit] = .tele }
        let aux = ids.subtracting(map.keys).sorted { (Int($0) ?? 99, $0) < (Int($1) ?? 99, $1) }
        var order: [GCamXMLConfig.Lens] = [.wide, .tele].filter { !map.values.contains($0) }
        for id in aux {
            guard !order.isEmpty else { break }
            map[id] = order.removeFirst()
        }
        for (id, lens) in map where ids.contains(id) || id == main { b.lensName(lens, id) }
        return map
    }

    // MARK: BSG / MGC

    private static let bsgKey = try! NSRegularExpression(
        pattern: "^([A-Za-z]+[A-Za-z0-9]*?)_(f|d|a|fmov|null)(?:_([0-9A-Fa-f_]+?|null))?_pthcr_key_(\\w+)$")

    static func bsg(_ v: [String: String], _ b: inout XMLBuilder, _ used: inout Set<String>) {
        struct Entry { let key: String; let name: String; let original: Float?; let id: String; let value: String }
        var entries: [Entry] = []
        var ids = Set<String>()
        for (k, val) in v {
            let r = NSRange(k.startIndex..., in: k)
            guard let m = bsgKey.firstMatch(in: k, range: r) else { continue }
            func g(_ i: Int) -> String? { Range(m.range(at: i), in: k).map { String(k[$0]) } }
            guard let name = g(1), let id = g(4) else { continue }
            let orig = g(3).flatMap { $0 == "null" ? nil : XMLValue.hexDefault($0) }
            entries.append(Entry(key: k, name: name, original: orig, id: id, value: val))
            ids.insert(id)
        }
        let map = lensMap(ids: ids, main: v["active_cam_id_back_key"] ?? (ids.contains("0") ? "0" : nil),
                          front: v["active_cam_id_front_key"] ?? "1", b: &b)

        for e in entries {
            used.insert(e.key)
            guard let lens = map[e.id] else { b.skip("Lente sin identificar"); continue }
            guard let x = XMLValue.number(e.value) else { b.unchanged(); continue }
            let n = e.name
            func ratio(_ f: XMLBuilder.Field, power: Float = 1) {
                guard let o = e.original else { b.skip("Sin valor de referencia"); return }
                b.ratio(lens, f, x, o, power: power)
            }
            func inverse(_ f: XMLBuilder.Field) {
                guard let o = e.original, x > 0 else { b.skip("Sin valor de referencia"); return }
                b.ratio(lens, f, o, x)
            }
            if let o = e.original, abs(x - o) < max(abs(o) * 0.002, 1e-7), !n.hasPrefix("gamma"), !n.hasPrefix("tone") {
                b.unchanged(); continue
            }
            switch true {
            case n == "Saturation": ratio(.saturation)
            case n.hasPrefix("ColorFactor") && !["ColorFactor0", "ColorFactor1", "ColorFactor2"].contains(n):
                // Filas de croma de la conversión a YUV: más grandes = más color.
                guard let o = e.original else { b.skip("Sin valor de referencia"); break }
                b.ratio(lens, .saturation, abs(x), abs(o))
            case n == "RawSharpen" || n == "SharpLegibility" || n.hasPrefix("SharpDepth")
                || n.hasPrefix("SharpenStrengthFactor") || n.range(of: "^SharpTuningL\\d+$", options: .regularExpression) != nil:
                ratio(.sharpen)
            case n.hasPrefix("SharpTuningDetails"): ratio(.sharpen, power: 0.5)
            case n.range(of: "^(Low|Medium|High)L\\d$", options: .regularExpression) != nil: ratio(.luma, power: 0.5)
            case n.range(of: "^(Low|Medium|High)L\\d[AB]$", options: .regularExpression) != nil: ratio(.luma, power: 0.25)
            case n.hasPrefix("LumaStrengthFactor") || n.hasPrefix("LumaDenoiseMultiplier") || n == "DetailSabre":
                ratio(.luma)
            case n.hasPrefix("ChromaStrengthFactor") || n == "ChromaScale": ratio(.chroma)
            case n == "MergeSpatialStrength": x > 0 ? ratio(.spatial) : b.unchanged()
            case n == "MergeTemporalStrength": x > 0 ? ratio(.merge) : b.unchanged()
            case n.hasPrefix("Contrast1") || n.hasPrefix("Contrast2"): ratio(.contrast)
            case n == "ContrastBlack":
                if let o = e.original { b.add(lens, .black, (x / o - 1) * 0.03) }
            case n.hasPrefix("BlackPoint"):
                if let o = e.original { b.add(lens, .black, (x - o) * 0.1) }
            case n.hasPrefix("WhitePoint"): ratio(.white)
            case n == "GlobalShadowBrightness" || n == "ShadowTuning": ratio(.shadows)
            case n == "GlobalLightingBrightness": ratio(.highlights)
            case n.hasPrefix("DarkenLight"): inverse(.highlights)
            case n == "DehazeStrengthFactor":
                if let o = e.original { b.add(lens, .dehaze, max(x / o - 1, 0)) }
            case n == "GlobalExposureCompensation" || n == "SoftwareExposureCompensation" || n == "BrightnessIntensity":
                ratio(.exposure)
            case n.hasPrefix("Exposuredarker"): inverse(.exposure)
            case n == "GlobalGammaCorrection":
                if let o = e.original { b.globalGamma(lens, ratio: x / o) }
            case n.range(of: "^gamma\\d+$", options: .regularExpression) != nil:
                if let i = Int(n.dropFirst(5)), let o = e.original { b.curvePoint(lens, i, x, o) }
                else { b.skip("Sin valor de referencia") }
            default:
                b.skip("Interna de la librería de Android (sin equivalente)")
            }
        }

        // Saturación y tono por canal: pref_satCCT_R_2, pref_G_hue_2, pref_global_hue_2.
        let colorIndex: [String: Int] = ["R": 0, "Y": 1, "G": 2, "C": 3, "B": 4, "M": 5]
        for (k, val) in v where k.hasPrefix("pref_satCCT_") || k.hasSuffix(where: "_hue_") || k.hasPrefix("pref_global_hue_") {
            used.insert(k)
            guard b.colorMod else { b.unchanged(); continue }
            let parts = k.split(separator: "_").map(String.init)
            guard let id = parts.last, let lens = map[id] else { b.skip("Lente sin identificar"); continue }
            guard let x = XMLValue.number(val) else { b.unchanged(); continue }
            if k.hasPrefix("pref_satCCT_"), parts.count >= 4, let i = colorIndex[parts[2]] {
                abs(x - 1) < 0.002 ? b.unchanged() : b.add(lens, .hueSat(i), x)
            } else if k.hasPrefix("pref_global_hue_") {
                if abs(x) < 0.01 { b.unchanged() } else { for i in 0..<6 { b.add(lens, .hueShift(i), hueDegrees(x)) } }
            } else if parts.count >= 4, let i = colorIndex[parts[1]] {
                abs(x) < 0.01 ? b.unchanged() : b.add(lens, .hueShift(i), hueDegrees(x))
            } else {
                b.skip("Opción de la app de Android sin equivalente")
            }
        }
    }

    /// Tono en grados; algunos modders lo guardan en -1…1.
    static func hueDegrees(_ x: Float) -> Float { abs(x) <= 1 ? x * 60 : x }

    // MARK: LMC 8.4

    private static let lmcKey = try! NSRegularExpression(pattern: "^lib_(.+?)(_pro|_ldr|_hsl)?_key(?:_(\\w+))?$")
    private static let lmcPref = try! NSRegularExpression(
        pattern: "^pref_(satCCT(?:_[RGBYCM])?|[RGBYCM]_hue|global_hue)(?:_(main|front|tele|\\d+))?_key(?:_(\\w+))?$")
    private static let lmcCCT = try! NSRegularExpression(pattern: "^CCT_WB_(Offset|intensity)(?:_(\\w+?))?_key(?:_(\\w+))?$")
    private static let lmcUser = try! NSRegularExpression(pattern: "^lib_user_(curve|gamma)_(?:(hsl|ldr)_)?(\\d+)$")

    static func lmc(_ v: [String: String], _ b: inout XMLBuilder, _ used: inout Set<String>) {
        struct Entry { let key: String; let base: String; let variant: String?; let slot: String; let value: String }
        // Perfil: 0 normal, 1 HSL, 2 LDR. Las claves de la variante elegida
        // reemplazan a las normales; las de otras variantes no se usan.
        // 3 = PRO: el botón PRO de LMC (pref_enable_pro_key) aplica el juego *_pro_key
        // en lugar del normal (LibPatcher), igual que LDR con *_ldr_key.
        let wanted: String? = [1: "_hsl", 2: "_ldr", 3: "_pro"][b.profile]
        var effective: [String: Entry] = [:]
        var overrides: [Entry] = []
        var ids = Set<String>()
        for (k, val) in v {
            let r = NSRange(k.startIndex..., in: k)
            guard let m = lmcKey.firstMatch(in: k, range: r) else { continue }
            func g(_ i: Int) -> String? { Range(m.range(at: i), in: k).map { String(k[$0]) } }
            guard let base = g(1), !base.hasPrefix("user_") else { continue }
            let slot = g(3) ?? "main"
            let e = Entry(key: k, base: base, variant: g(2), slot: slot, value: val)
            if Int(slot) != nil { ids.insert(slot) }
            switch e.variant {
            case nil: effective["\(base)|\(slot)|"] = e
            case wanted: overrides.append(e)
            default:
                used.insert(k)
                b.otherProfile()
            }
        }
        for e in overrides {
            if let old = effective["\(e.base)|\(e.slot)|"] { used.insert(old.key); b.otherProfile() }
            effective["\(e.base)|\(e.slot)|"] = Entry(key: e.key, base: e.base, variant: nil, slot: e.slot, value: e.value)
        }
        var map = lensMap(ids: ids, main: nil, front: nil, b: &b)
        map["main"] = .main
        map["front"] = .front
        map["tele"] = .tele
        b.lensName(.main, "sin sufijo")
        b.lensName(.front, "front")

        // Referencias de la librería (las mismas constantes que BSG lleva en el nombre).
        let contrastRef: [String: Float] = ["contrast_1": 0.06, "contrast_2": 0.4545]

        for e in effective.values {
            used.insert(e.key)
            let raw = e.value.trimmingCharacters(in: .whitespaces)
            if raw.isEmpty || raw == "0" { b.unchanged(); continue }
            guard let lens = map[e.slot] else { b.skip("Lente sin identificar"); continue }
            let isPlainNumber = Float(raw) != nil && !raw.contains(where: { $0.isLetter })
            let x = isPlainNumber ? Float(raw) : XMLValue.decodePatch(raw)
            guard let x else { b.skip("Valor ilegible"); continue }
            let base = e.base
            switch true {
            case base == "saturation":
                // movz de un double, neutro 1.0 (las "vivid" lo llevan a 2,25–3).
                abs(x - 1) < 0.002 ? b.unchanged() : b.add(lens, .saturation, XMLNorm.soft(x, 0.5, limit: 1.8))
            case base == "red": b.ratio(lens, .gain(0), x, 1)
            case base == "green": b.ratio(lens, .gain(1), x, 1)
            case base == "blue": b.ratio(lens, .gain(2), x, 1)
            case contrastRef[base] != nil: b.ratio(lens, .contrast, x, contrastRef[base]!)
            case base == "contrastblack":
                abs(x - 1) < 0.002 ? b.unchanged() : b.add(lens, .black, (x - 1) * 0.03)
            case base == "shadowtuning": b.ratio(lens, .shadows, x, 0.25, power: 0.5)
            case base.range(of: "^luma(dh|dl|dm)sabre_l\\d$", options: .regularExpression) != nil:
                b.ratio(lens, .luma, x, 1, power: 0.5)
            case base.hasSuffix("_darks") && !base.hasSuffix("_pdarks"): b.add(lens, .black, x * 0.0015)
            case base.hasSuffix("_whites") && !base.hasSuffix("_pwhites"): b.add(lens, .white, 1 + x * 0.004)
            case base.hasSuffix("_pdarks"): b.add(lens, .shadows, 0.75 + x / 1000)
            case base.hasSuffix("_pwhites"): b.add(lens, .highlights, 0.75 + x / 1000)
            case base == "curve" || base == "gamma": b.unchanged()   // interruptor de la curva
            default:
                b.skip(isPlainNumber ? "Opción de LMC sin equivalente" : "Parche de instrucción de la librería (sin equivalente)")
            }
        }

        // Saturación y tono por color y por lente: pref_satCCT_R_key_2, pref_G_hue_main_key…
        let colorIndex: [String: Int] = ["R": 0, "Y": 1, "G": 2, "C": 3, "B": 4, "M": 5]
        for (k, val) in v {
            let r = NSRange(k.startIndex..., in: k)
            if let m = lmcPref.firstMatch(in: k, range: r) {
                func g(_ i: Int) -> String? { Range(m.range(at: i), in: k).map { String(k[$0]) } }
                used.insert(k)
                guard b.colorMod else { b.unchanged(); continue }
                guard let what = g(1), let x = XMLValue.number(val) else { b.unchanged(); continue }
                guard let lens = map[g(2) ?? g(3) ?? "main"] else { b.skip("Lente sin identificar"); continue }
                if what == "satCCT" {
                    abs(x - 1) < 0.002 ? b.unchanged() : b.add(lens, .saturation, XMLNorm.soft(x, 1, limit: 1.8))
                } else if what.hasPrefix("satCCT_"), let i = colorIndex[String(what.suffix(1))] {
                    abs(x - 1) < 0.002 ? b.unchanged() : b.add(lens, .hueSat(i), min(max(x, 0), 2))
                } else if what == "global_hue" {
                    if abs(x) < 0.01 { b.unchanged() } else { for i in 0..<6 { b.add(lens, .hueShift(i), hueDegrees(x)) } }
                } else if let i = colorIndex[String(what.prefix(1))] {
                    abs(x) < 0.01 ? b.unchanged() : b.add(lens, .hueShift(i), hueDegrees(x))
                }
            } else if let m = lmcCCT.firstMatch(in: k, range: r) {
                func g(_ i: Int) -> String? { Range(m.range(at: i), in: k).map { String(k[$0]) } }
                used.insert(k)
                guard let x = XMLValue.number(val), abs(x - 1) > 0.002 else { b.unchanged(); continue }
                guard g(1) == "Offset", let lens = map[g(2) ?? g(3) ?? "main"] else {
                    b.skip("Calibración del sensor original (AWB, ruido, matriz)"); continue
                }
                // Corrimiento de temperatura (1 = neutro): > 1 más cálido.
                let t = min(max(x - 1, -1), 1)
                b.add(lens, .gain(0), 1 + 0.15 * t)
                b.add(lens, .gain(2), 1 - 0.15 * t)
            }
        }

        // Curvas dibujadas a mano: lib_user_curve_N (16 puntos) y lib_user_gamma_N (32).
        var user: [String: [Int: Float]] = [:]
        for (k, val) in v {
            let r = NSRange(k.startIndex..., in: k)
            guard let m = lmcUser.firstMatch(in: k, range: r) else { continue }
            func g(_ i: Int) -> String? { Range(m.range(at: i), in: k).map { String(k[$0]) } }
            used.insert(k)
            guard let kind = g(1), let idx = g(3).flatMap({ Int($0) }), let x = XMLValue.number(val) else { continue }
            user["\(kind)|\(g(2).map { "_" + $0 } ?? "")", default: [:]][idx] = x
        }
        func points(_ kind: String) -> [Float]? {
            let pick = user["\(kind)|\(wanted ?? "")"] ?? user["\(kind)|"]
            guard let p = pick, let n = p.keys.max(), n >= 3 else { return nil }
            let a = (0...n).compactMap { p[$0] }
            return a.count == n + 1 ? a : nil
        }
        let total = user.values.reduce(0) { $0 + $1.count }
        let modeOn = { (key: String) in (XMLValue.number(v[key]) ?? 0) >= 0 }
        var appliedPts = 0
        if let p = points("gamma") {
            if modeOn("pref_gamma_curve_mode_key") { b.gammaCurve(.main, p); appliedPts += p.count }
        }
        if let p = points("curve") {
            if modeOn("pref_tone_curve_mode_key") { b.toneCurve(.main, p); appliedPts += p.count }
        }
        for _ in 0..<max(total - appliedPts, 0) { b.skip("Curva desactivada por el modo o de otro perfil") }
        for k in ["pref_gamma_curve_mode_key", "pref_tone_curve_mode_key"] where v[k] != nil {
            used.insert(k)
            b.unchanged()
        }
    }

    // MARK: AGC (BigKaka)

    private static let agcKey = try! NSRegularExpression(pattern: "^(?:lib_)?(.+?)_key(?:_p(-?\\d+)(?:_(\\d+))?)?$")

    static func agc(_ v: [String: String], _ b: inout XMLBuilder, _ used: inout Set<String>) {
        // LUT: AGC la guarda en una clave sin nombre con el archivo .png.
        if let lut = v[""], lut.lowercased().hasSuffix(".png") || lut.lowercased().hasSuffix(".cube") {
            b.setLUT(lut)
            used.insert("")
        }
        // Índice de lente de los perfiles: 0 principal, 1 ultra gran angular, 2 tele.
        let lensIndex: [String: GCamXMLConfig.Lens] = ["0": .main, "1": .wide, "2": .tele, "3": .front]
        for (i, l) in lensIndex.sorted(by: { $0.key < $1.key }) { b.lensName(l, "lente \(i)") }
        let colorIndex: [String: Int] = ["r": 0, "y": 1, "g": 2, "c": 3, "b": 4, "m": 5]

        for (k, val) in v where k.hasPrefix("lib_") || k.hasPrefix("pref_awb") || k.hasPrefix("pref_satcct") {
            let r = NSRange(k.startIndex..., in: k)
            guard let m = agcKey.firstMatch(in: k, range: r) else { continue }
            func g(_ i: Int) -> String? { Range(m.range(at: i), in: k).map { String(k[$0]) } }
            guard let base = g(1) else { continue }
            used.insert(k)
            // Perfiles: solo el elegido.
            if let p = g(2).flatMap({ Int($0) }), p != b.profile { b.otherProfile(); continue }
            if isSensorCalibration(k) { b.skip("Calibración del sensor original (AWB, ruido, matriz)"); continue }
            if base == "profile_title" || base == "patch_profile" { b.unchanged(); continue }
            if val.hasPrefix("Off") || val.isEmpty { b.unchanged(); continue }
            if base == "lut" {
                let l = val.lowercased()
                if l.hasSuffix(".png") || l.hasSuffix(".cube") { b.setLUT(val) } else { b.unchanged() }
                continue
            }
            let lenses: [GCamXMLConfig.Lens] = g(3).map { [lensIndex[$0] ?? .main] } ?? [.main, .wide, .tele, .front]
            guard let x = XMLValue.number(val) else { b.skip("Opción de AGC sin equivalente"); continue }
            for lens in lenses {
                switch true {
                case base == "lut_intensity":
                    if abs(x - 1) < 0.002 { b.unchanged() } else if let u = XMLNorm.unit(x) { b.add(lens, .lutIntensity, u) }
                case base.hasPrefix("gpu_vignette"):
                    if x <= 0 { b.unchanged() } else { b.add(lens, .vignette, XMLNorm.unit(x) ?? 0.4) }
                case base == "vibrance" || base == "vib":
                    abs(x - 1) < 0.002 ? b.unchanged() : b.add(lens, .vibrance, x <= 2 ? x - 1 : (XMLNorm.offset(x) ?? 0))
                case base == "shadows" || base == "shadow_tuning":
                    if let f = XMLNorm.factor(x) { b.ratio(lens, .shadows, f, 1, power: 0.5) }
                case base == "highlight" || base == "highlights":
                    if let f = XMLNorm.factor(x) { b.ratio(lens, .highlights, f, 1, power: 0.5) }
                case base.hasPrefix("contrast_black"):
                    abs(x - 1) < 0.002 ? b.unchanged() : b.add(lens, .black, (x - 1) * 0.03)
                case base.hasPrefix("sharpness") || base.hasPrefix("sabre_sharp_") && !base.contains("radius")
                    || base.hasPrefix("sharp_gain"):
                    b.ratio(lens, .sharpen, x, 1)
                case base.hasPrefix("luma_noise") || base.hasPrefix("luma_denoise") || base.hasPrefix("luma_d"):
                    b.ratio(lens, .luma, x, 1)
                case base.hasPrefix("chroma"): b.ratio(lens, .chroma, x, 1)
                case base.hasPrefix("spatial"): b.ratio(lens, .spatial, x, 1)
                case base.hasPrefix("saturation") || base == "pref_satcct" || base == "satcct":
                    abs(x - 1) < 0.002 ? b.unchanged() : b.add(lens, .saturation, XMLNorm.soft(x, 0.7, limit: 1.8))
                case base.hasPrefix("contrast"): b.ratio(lens, .contrast, x, 1, power: 0.7)
                case base.hasPrefix("dehazed_expo") || base == "exposure": b.ratio(lens, .exposure, x, 1)
                case base == "pref_red_coeff" || base == "pref_awb_rg_coeff": b.ratio(lens, .gain(0), x, 1)
                case base == "pref_green_coeff": b.ratio(lens, .gain(1), x, 1)
                case base == "pref_blue_coeff" || base == "pref_awb_bg_coeff": b.ratio(lens, .gain(2), x, 1)
                case base.range(of: "^(pref_)?satcct_[rygcbm]$", options: .regularExpression) != nil:
                    b.ratio(lens, .hueSat(colorIndex[String(base.suffix(1))]!), x, 1)
                case base.range(of: "^(pref_)?[rygcbm]_hue$", options: .regularExpression) != nil:
                    let c = base.replacingOccurrences(of: "pref_", with: "").prefix(1)
                    abs(x) < 0.01 ? b.unchanged() : b.add(lens, .hueShift(colorIndex[String(c)]!), hueDegrees(x))
                case base == "pref_cct_wb_intensity" || base == "pref_color_transform":
                    abs(x - 1) < 0.002 ? b.unchanged() : b.skip("Calibración del sensor original (AWB, ruido, matriz)")
                default:
                    b.skip("Opción de AGC sin equivalente")
                }
            }
        }
    }

    // MARK: Genérico (Shamim SGCAM y claves pref_* de estilo)

    private static let genericKey = try! NSRegularExpression(
        pattern: "^pref_(saturation|sat|vib|vibrance|contrast|shadow|shadows|highlight|highlights|leica|leica_mode|vignette|vignetting)(?:_key)?(?:_(main|front|tele|wide|\\d+))?$",
        options: [.caseInsensitive])

    /// Claves de estilo que usan Shamim y otras versiones como opciones de la
    /// app (no de la librería). Los rangos varían; se normalizan con XMLNorm.
    static func generic(_ v: [String: String], _ b: inout XMLBuilder, _ used: inout Set<String>) {
        let all: [GCamXMLConfig.Lens] = [.main, .wide, .tele, .mp48, .front]
        let slotLens: [String: GCamXMLConfig.Lens] = ["main": .main, "front": .front, "tele": .tele, "wide": .wide]
        for (k, val) in v where !used.contains(k) {
            let r = NSRange(k.startIndex..., in: k)
            guard let m = genericKey.firstMatch(in: k, range: r) else { continue }
            func g(_ i: Int) -> String? { Range(m.range(at: i), in: k).map { String(k[$0]) } }
            guard let what = g(1)?.lowercased() else { continue }
            used.insert(k)
            let lenses = g(2).map { [slotLens[$0.lowercased()] ?? .main] } ?? all
            let t = val.lowercased()
            let x: Float? = t == "true" || t == "on" ? 1 : (t == "false" || t == "off" ? 0 : XMLValue.number(val))
            guard let x else { b.skip("Opción de la app de Android sin equivalente"); continue }
            for lens in lenses {
                switch what {
                case "saturation", "sat":
                    guard let f = XMLNorm.factor(x), abs(f - 1) > 0.002 else { b.unchanged(); continue }
                    b.add(lens, .saturation, XMLNorm.soft(f, 0.7, limit: 1.8))
                case "vib", "vibrance":
                    let o: Float? = x > 0 && x <= 2 ? x - 1 : XMLNorm.offset(x)
                    guard let o, abs(o) > 0.002 else { b.unchanged(); continue }
                    b.add(lens, .vibrance, o)
                case "contrast":
                    guard let f = XMLNorm.factor(x), abs(f - 1) > 0.002 else { b.unchanged(); continue }
                    b.add(lens, .contrast, XMLNorm.soft(f, 0.7, limit: 1.6))
                case "shadow", "shadows", "highlight", "highlights":
                    let f: Float? = x < 0 ? XMLNorm.offset(x).map { 1 + $0 } : XMLNorm.factor(x)
                    guard let f, abs(f - 1) > 0.002 else { b.unchanged(); continue }
                    b.add(lens, what.hasPrefix("shadow") ? .shadows : .highlights, XMLNorm.soft(f, 0.7, limit: 1.6))
                case "vignette", "vignetting":
                    guard let u = XMLNorm.unit(x), u > 0 else { b.unchanged(); continue }
                    b.add(lens, .vignette, u)
                default:
                    // Modo Leica: viñeta suave, un poco más de contraste y negros más profundos.
                    guard x > 0 else { b.unchanged(); continue }
                    b.add(lens, .vignette, 0.35)
                    b.add(lens, .contrast, 1.08)
                    b.add(lens, .black, 0.008)
                }
            }
        }
    }

    // MARK: Perfiles de estilo

    static func styleProfiles(_ m: GCamXMLConfig.Modder, _ v: [String: String]) -> [XMLStyleProfile] {
        switch m {
        case .agc:
            let re = try! NSRegularExpression(pattern: "_p(-?\\d+)(?:_\\d+)?$")
            var ids = Set<Int>()
            for k in v.keys {
                let r = NSRange(k.startIndex..., in: k)
                if let mm = re.firstMatch(in: k, range: r), let rg = Range(mm.range(at: 1), in: k), let i = Int(k[rg]) {
                    ids.insert(i)
                }
            }
            return ids.sorted { ($0 < 0 ? 1000 - $0 : $0) < ($1 < 0 ? 1000 - $1 : $1) }.map { i in
                let title = v.first { $0.key.hasPrefix("lib_profile_title_key_p\(i)") && !$0.value.isEmpty }?.value
                return XMLStyleProfile(id: i, title: title.map { "\($0) (p\(i))" } ?? "Perfil p\(i)")
            }
        case .lmc:
            func has(_ variant: String) -> Bool {
                v.contains { $0.key.hasPrefix("lib_") && ($0.key.contains("\(variant)_key") || $0.key.contains("_user_curve\(variant)_")
                    || $0.key.contains("_user_gamma\(variant)_")) && !$0.value.isEmpty && $0.value != "0" }
            }
            var out = [XMLStyleProfile(id: 0, title: "Normal")]
            if has("_hsl") { out.append(XMLStyleProfile(id: 1, title: "HSL")) }
            if has("_ldr") { out.append(XMLStyleProfile(id: 2, title: "LDR (noche)")) }
            if has("_pro") { out.append(XMLStyleProfile(id: 3, title: "PRO")) }
            return out
        default:
            return []
        }
    }

    // MARK: Clásico (trCam / LibPatcher)

    static func classic(_ v: [String: String], _ b: inout XMLBuilder, _ used: inout Set<String>) {
        func take(_ key: String) -> Float? {
            guard !used.contains(key), let s = v[key] else { return nil }
            used.insert(key)
            guard let x = XMLValue.number(s) else { return nil }
            if x == 10001 { b.unchanged(); return nil }   // "sin tocar"
            return x
        }
        for lens in [GCamXMLConfig.Lens.main, .wide, .tele, .mp48] {
            let s = lens.libSuffix
            func mult(_ base: String) -> Float? { take("lib_\(base)\(s)_key").flatMap { $0 > 0 ? $0 / 1000 : nil } }
            func raw(_ base: String) -> Float? { take("lib_\(base)\(s)_key") }
            if let x = mult("saturation") { b.add(lens, .saturation, x) }
            if let x = mult("sharpness") { b.add(lens, .sharpen, x) }
            if let x = mult("luma") { b.add(lens, .luma, x) }
            if let x = mult("spat") { b.add(lens, .spatial, x) }
            if let x = mult("chroma") { b.add(lens, .chroma, x) }
            if let x = mult("luma_l1") { b.add(lens, .luma, x) }
            for l in 2...4 { if let x = mult("luma_l\(l)") { b.add(lens, .spatial, x) } }
            for l in 1...4 {
                if let x = mult("chroma_l\(l)") { b.add(lens, .chroma, x) }
                if let x = mult("spat_l\(l)") { b.add(lens, .spatial, x) }
            }
            // 91000 es el valor típico ("neutro" en la mayoría de los XML): ×1.
            for n in ["denoiseL1", "denoiseL2"] { if let x = raw(n) { b.add(lens, .merge, min(max(x / 91000, 0.25), 4)) } }
            if let x = raw("contrast"), x > 0 { b.add(lens, .contrast, x / 1000) }
            if let x = raw("contrastL2") { b.add(lens, .clarity, max(x / 500, 0.01)) }
            if let x = raw("contrastL1") { b.add(lens, .sharpen, 1 + max(x, 0) / 1000) }
            if let x = raw("dehaze") { b.add(lens, .dehaze, max(x / 1000, 0)) }
            if let x = raw("darks") { b.add(lens, .black, x * 0.0015) }
            if let x = raw("whites") { b.add(lens, .white, 1 + x * 0.004) }
            if let x = raw("pdarks") { b.add(lens, .shadows, 0.75 + x / 1000) }
            if let x = raw("pwhites") { b.add(lens, .highlights, 0.75 + x / 1000) }
        }
    }
}

private extension String {
    func hasSuffix(where infix: String) -> Bool { hasPrefix("pref_") && contains(infix) }
}

// MARK: - Archivos

enum GCamXMLStore {
    static let extensions: Set<String> = ["xml", "agc"]

    static var folder: URL {
        GCamPack.documents.appendingPathComponent("xml_configs")
    }

    /// XML/AGC importados y también los que se copien con iTunes (Compartir
    /// archivos) a la raíz de Documents.
    static func list() -> [String] {
        let fm = FileManager.default
        var names = Set<String>()
        for dir in [folder, GCamPack.documents] {
            let urls = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            for u in urls where extensions.contains(u.pathExtension.lowercased()) {
                names.insert(u.deletingPathExtension().lastPathComponent)
            }
        }
        return names.sorted()
    }

    static func load(_ name: String, profile: Int? = nil, colorMod: Bool = true) -> GCamXMLConfig? {
        for dir in [folder, GCamPack.documents] {
            for ext in ["xml", "agc"] {
                if let cfg = GCamXMLConfig(url: dir.appendingPathComponent(name + "." + ext), profile: profile,
                                                colorMod: colorMod) { return cfg }
            }
        }
        return nil
    }

    /// Copia los XML/AGC elegidos (y las LUT .png que vengan con ellos).
    /// Devuelve las configs que se pudieron leer.
    static func importFiles(_ urls: [URL]) -> [GCamXMLConfig] {
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var configs: [GCamXMLConfig] = []
        for u in urls {
            let scoped = u.startAccessingSecurityScopedResource()
            defer { if scoped { u.stopAccessingSecurityScopedResource() } }
            let ext = u.pathExtension.lowercased()
            if ext == "png" || ext == "cube" {
                let target = folder.appendingPathComponent(u.lastPathComponent)
                try? fm.removeItem(at: target)
                try? fm.copyItem(at: u, to: target)
                continue
            }
            guard let cfg = GCamXMLConfig(url: u) else { continue }
            let target = folder.appendingPathComponent(cfg.name + "." + (extensions.contains(ext) ? ext : "xml"))
            try? fm.removeItem(at: target)
            if (try? fm.copyItem(at: u, to: target)) != nil { configs.append(cfg) }
        }
        return configs
    }

    /// Busca la LUT por nombre en las configs, el pack y Documents.
    static func lutURL(_ name: String) -> URL? {
        let fm = FileManager.default
        for dir in [folder, GCamPack.documents.appendingPathComponent("gcam_pack"), GCamPack.documents,
                    GCamPack.documents.appendingPathComponent("luts")] {
            let u = dir.appendingPathComponent(name)
            if fm.fileExists(atPath: u.path) { return u }
        }
        // Filtros propios de iCam que vienen en la app (p. ej. A-GREEN_DEEP_ICAM.png).
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        return Bundle.main.url(forResource: base, withExtension: ext)
    }
}

// MARK: - Lector universal

private final class PrefsParser: NSObject, XMLParserDelegate {
    var values: [String: String] = [:]
    private var currentName: String?
    private var setName: String?
    private var setItems: [String] = []
    private var text = ""

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        if element == "map" { return }
        if element == "set", let name = attributes["name"] {
            setName = name
            setItems = []
            return
        }
        if setName != nil, attributes["name"] == nil {
            currentName = "\u{0}set"       // elemento de un <set>
            text = ""
            return
        }
        guard let name = attributes["name"] else { return }
        if let v = attributes["value"] {
            values[name] = v              // <int>, <long>, <boolean>, <float>
            currentName = nil
        } else {
            currentName = name            // <string>…</string>
            text = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if currentName != nil { text += string }
    }

    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
        if element == "set", let s = setName {
            values[s] = setItems.joined(separator: "|")
            setName = nil
            currentName = nil
            return
        }
        if currentName == "\u{0}set" {
            setItems.append(text)
        } else if let n = currentName {
            values[n] = text
        }
        currentName = nil
    }
}
