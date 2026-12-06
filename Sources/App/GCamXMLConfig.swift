import Foundation

/// Configs XML de GCam (las que se comparten para trCam / MGC / LibPatcher): un
/// `<map>` de SharedPreferences con `<string name="…">valor</string>`, `<int>`,
/// `<long>` y `<boolean value="…"/>`.
///
/// - `pref_*`: opciones de la app (frames, grilla, espejo, volumen…). Se aplican
///   a la configuración al elegir el XML.
/// - `lib_*`: ajustes del procesado por lente (LibPatcher). Sufijos: ninguno =
///   principal, `_wide` = ultra gran angular, `_tele`, `_48` = 48 MP. 1000 = ×1;
///   10001 = "sin tocar" (usa el valor de la app). Se aplican en cada disparo según
///   la lente activa.
struct GCamXMLConfig {
    enum Lens {
        case main, wide, tele, mp48, front

        var libSuffix: String {
            switch self {
            case .main, .front: return ""
            case .wide: return "_wide"
            case .tele: return "_tele"
            case .mp48: return "_48"
            }
        }

        /// shadow_* / highlight_*: la principal no lleva sufijo y la frontal usa `_f`.
        var toneSuffix: String { self == .front ? "_f" : libSuffix }
    }

    let name: String
    let values: [String: String]

    // MARK: - Carga

    init(name: String, values: [String: String]) {
        self.name = name
        self.values = values
    }

    init?(url: URL) {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let parser = PrefsParser()
        let xml = XMLParser(data: data)
        xml.delegate = parser
        guard xml.parse(), !parser.values.isEmpty else { return nil }
        self.init(name: url.deletingPathExtension().lastPathComponent, values: parser.values)
    }

    var nickname: String? { values["pref_config_nickname_key"].flatMap { $0.isEmpty ? nil : $0 } }
    var changelog: String? { values["pref_config_changelog_key"].flatMap { $0.isEmpty ? nil : $0 } }

    // MARK: - Lectura de valores

    func number(_ key: String) -> Float? {
        values[key].flatMap { Float($0.trimmingCharacters(in: .whitespaces)) }
    }

    /// Valor `lib_<base><sufijo>_key` como multiplicador (1000 = ×1). nil si falta o es 10001.
    func libMultiplier(_ base: String, _ lens: Lens) -> Float? {
        guard let v = number("lib_\(base)\(lens.libSuffix)_key"), v != 10001, v > 0 else { return nil }
        return v / 1000
    }

    func libRaw(_ base: String, _ lens: Lens) -> Float? {
        guard let v = number("lib_\(base)\(lens.libSuffix)_key"), v != 10001 else { return nil }
        return v
    }

    // MARK: - Procesado (lib_*) → Tuning

    /// Aplica los ajustes de procesado de la lente al tuning del disparo.
    /// Devuelve cuántos valores se usaron.
    @discardableResult
    func apply(to t: inout Tuning, lens: Lens) -> Int {
        var used = 0
        func use<T>(_ v: T?, _ f: (T) -> Void) { if let v { f(v); used += 1 } }

        // Color y nitidez.
        use(libMultiplier("saturation", lens)) { t.lookSaturation *= $0 }
        use(libMultiplier("sharpness", lens)) { t.sharpenGlobalScale = min(t.sharpenGlobalScale * $0, 1.5) }

        // Denoise: luma = banda fina, spat = banda gruesa (espacial), chroma = color.
        use(libMultiplier("luma", lens)) { t.lumaDenoiseScale *= $0 }
        use(libMultiplier("spat", lens)) { t.spatialDenoiseScale *= $0 }
        use(libMultiplier("chroma", lens)) { t.chromaDenoiseMultiplier *= $0 }
        // Niveles l1…l4 de la pirámide: l1 es la banda fina; l2–l4 se promedian en la gruesa.
        use(libMultiplier("luma_l1", lens)) { t.lumaDenoiseScale *= $0 }
        use(average((2...4).compactMap { libMultiplier("luma_l\($0)", lens) })) { t.spatialDenoiseScale *= $0 }
        use(average((1...4).compactMap { libMultiplier("chroma_l\($0)", lens) })) { t.chromaDenoiseMultiplier *= $0 }
        use(average((1...4).compactMap { libMultiplier("spat_l\($0)", lens) })) { t.spatialDenoiseScale *= $0 }
        // Denoise temporal (merge): denoiseL1/L2 en milésimas de "robustez".
        use(average([libRaw("denoiseL1", lens), libRaw("denoiseL2", lens)].compactMap { $0 })) {
            // 91000 es el valor típico ("neutro" en la mayoría de los XML): ×1.
            t.mergeRobustness *= max(min($0 / 91000, 4), 0.25)
        }

        // Tono global y local.
        use(libRaw("contrast", lens).flatMap { $0 > 0 ? $0 / 1000 : nil }) { t.globalContrastScale *= $0 }
        use(libRaw("contrastL2", lens)) { t.lookClarity *= max($0 / 500, 0) }
        // contrastL1: contraste de la banda fina → se suma a la nitidez.
        use(libRaw("contrastL1", lens)) { t.sharpenGlobalScale = min(t.sharpenGlobalScale * (1 + max($0, 0) / 1000), 1.5) }
        use(libRaw("dehaze", lens)) { t.dehaze = max($0 / 1000, 0) }
        use(libRaw("darks", lens)) { t.blackLevelOffset += $0 * 0.0015 }
        use(libRaw("whites", lens)) { t.whitePointScale *= 1 + $0 * 0.004 }
        use(number("shadow\(lens.toneSuffix)_key")) { t.shadowsScale = $0 / 16 }
        use(number("highlight\(lens.toneSuffix)_key")) { t.highlightsScale = $0 / 10 }
        // pdarks / pwhites: protección de sombras y luces (250 = neutro).
        use(libRaw("pdarks", lens)) { t.shadowsScale *= 0.75 + $0 / 1000 }
        use(libRaw("pwhites", lens)) { t.highlightsScale *= 0.75 + $0 / 1000 }
        return used
    }

    private func average(_ v: [Float]) -> Float? {
        v.isEmpty ? nil : v.reduce(0, +) / Float(v.count)
    }

    // MARK: - Opciones de la app (pref_*) → AppSettings / Tuning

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
    }
}

// MARK: - Archivos

enum GCamXMLStore {
    static var folder: URL {
        GCamPack.documents.appendingPathComponent("xml_configs")
    }

    /// XML importados y también los que se copien con iTunes (Compartir archivos)
    /// a la raíz de Documents.
    static func list() -> [String] {
        let fm = FileManager.default
        var names = Set<String>()
        for dir in [folder, GCamPack.documents] {
            let urls = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            for u in urls where u.pathExtension.lowercased() == "xml" {
                names.insert(u.deletingPathExtension().lastPathComponent)
            }
        }
        return names.sorted()
    }

    static func load(_ name: String) -> GCamXMLConfig? {
        for dir in [folder, GCamPack.documents] {
            if let cfg = GCamXMLConfig(url: dir.appendingPathComponent(name + ".xml")) { return cfg }
        }
        return nil
    }

    /// Copia los XML elegidos. Devuelve los nombres que se pudieron leer.
    static func importFiles(_ urls: [URL]) -> [String] {
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var names: [String] = []
        for u in urls {
            let scoped = u.startAccessingSecurityScopedResource()
            defer { if scoped { u.stopAccessingSecurityScopedResource() } }
            guard let cfg = GCamXMLConfig(url: u) else { continue }
            let target = folder.appendingPathComponent(cfg.name + ".xml")
            try? fm.removeItem(at: target)
            if (try? fm.copyItem(at: u, to: target)) != nil { names.append(cfg.name) }
        }
        return names
    }
}

private final class PrefsParser: NSObject, XMLParserDelegate {
    var values: [String: String] = [:]
    private var currentName: String?
    private var text = ""

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        guard element != "map", let name = attributes["name"] else { return }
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
        if let n = currentName { values[n] = text }
        currentName = nil
    }
}
