import Foundation

/// Archivos, vibración y marca de agua (AGC: pref_prefix, pref_vid_prefix,
/// pref_vibro, pref_watermark_*; LMC: prefix, pref_vibro_button).
struct OutputPrefs: Codable, Equatable {
    /// Vacío = el nombre que pone iOS (IMG_1234).
    var photoPrefix = ""
    var videoPrefix = ""
    var hapticShutter = true
    var hapticButtons = true
    var watermark: WatermarkStyle = .none
    var watermarkTitle = ""
    /// Datos de la toma (ISO, tiempo, cuadros) a la derecha.
    var watermarkInfo = true
    var watermarkLogo = false
    /// Fotos en HEIF de 10 bits.
    var heif10 = false
    /// Retrato sin cámara doble: profundidad estimada con AI (apagado = recorte parejo, como antes).
    var portraitAIDepth = false
}

extension OutputPrefs {
    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func get<T: Decodable>(_ k: CodingKeys, _ d: T) -> T { (try? c.decodeIfPresent(T.self, forKey: k)) ?? d }
        photoPrefix = get(.photoPrefix, photoPrefix)
        videoPrefix = get(.videoPrefix, videoPrefix)
        hapticShutter = get(.hapticShutter, hapticShutter)
        hapticButtons = get(.hapticButtons, hapticButtons)
        watermark = get(.watermark, watermark)
        watermarkTitle = get(.watermarkTitle, watermarkTitle)
        watermarkInfo = get(.watermarkInfo, watermarkInfo)
        watermarkLogo = get(.watermarkLogo, watermarkLogo)
        heif10 = get(.heif10, heif10)
        portraitAIDepth = get(.portraitAIDepth, portraitAIDepth)
    }
}

// MARK: - Exportar la config propia (pref_xml_path / pref_xmlfilename de AGC y LMC)

enum ConfigExporter {
    /// SharedPreferences como las de GCam: las claves de los modders que el
    /// importador lee, más las propias de iCam (icam_*). Se puede volver a
    /// importar acá o compartir.
    static func xml(name: String, settings s: AppSettings, tuning t: Tuning) -> String {
        var rows: [(String, String)] = [("pref_config_nickname_key", name)]
        func put(_ k: String, _ v: Any) { rows.append((k, "\(v)")) }
        func flag(_ b: Bool) -> Int { b ? 1 : 0 }

        // Opciones de la app.
        put("pref_camera_grid_lines_mode", AppSettings.Grid.allCases.firstIndex(of: s.grid) ?? 0)
        put("pref_camera_selfie_mirror_key", flag(s.mirrorFront))
        put("pref_volume_key_action", s.volumeShutter ? "shutter" : "volume")
        put("pref_camera_recordlocation_key", flag(s.saveLocation))
        put("pref_camera_raw_output_key", flag(s.saveRAW))
        put("pref_video_stabilization_key", flag(s.video.stabilization != .off))
        put("key_aspect_ratio", s.aspect == .wide ? 2 : (s.aspect == .square ? 3 : 1))

        // Procesado por modo.
        put("pref_frames_hdr_key", t.burstCount)
        put("pref_frames_ns_key", t.nightFrameCount)
        put("pref_frame_count_astro_key", t.astroMaxFrames)
        put("pref_expcomp_key", t.evPhoto)
        put("pref_expcomp_ns_key", t.evNight)
        put("pref_expcomp_portrait_key", t.evPortrait)
        if t.qualityPhoto > 0 { put("pref_qjpg_key", t.qualityPhoto) }
        let band: Int
        switch t.antibanding {
        case .off: band = 0
        case .hz50: band = 1
        case .hz60: band = 2
        case .auto: band = 3
        }
        put("pref_antibanding_key", band)
        if let m = t.manualNoise {
            put("pref_noise_model_key", 118)
            for i in 0..<4 {
                put("pref_noise_modeler_manual_a_\(i)_key", m.a)
                put("pref_noise_modeler_manual_b_\(i)_key", m.b)
                put("pref_noise_modeler_manual_c_\(i)_key", m.c)
                put("pref_noise_modeler_manual_d_\(i)_key", m.d)
            }
        }

        // Botones rápidos (como LMC).
        let b = s.buttons
        put("pref_mf_key", flag(s.manualFocusControl))
        for btn in [LMCButton.expSlide, .exp, .awb, .leica, .jawb, .pat, .hdrnet, .tf, .upscale] {
            put(btn.prefKey, flag(b.on.contains(btn)))
        }

        // Archivos, vibración y marca de agua (AGC).
        let o = s.output
        put("pref_prefix_key", o.photoPrefix)
        put("pref_vid_prefix_key", o.videoPrefix)
        put("pref_vibro_key", flag(o.hapticShutter))
        put("pref_vibro_button_key", flag(o.hapticButtons))
        put("pref_photo_watermark_key", flag(o.watermark != .none))
        put("pref_watermark_type_key", WatermarkStyle.allCases.firstIndex(of: o.watermark) ?? 0)
        put("pref_watermark_title_key", o.watermarkTitle)

        // Propias de iCam.
        put("icam_saturation", t.lookSaturation)
        put("icam_clarity", t.lookClarity)
        put("icam_sharpen", t.sharpenGlobalScale)
        put("icam_hdr_strength", t.hdrStrength)
        put("icam_underexposure", t.underexposureEV)
        put("icam_shadow_boost", t.maxShadowBoostEV)
        put("icam_noise_scale", t.noiseScale)
        put("icam_quality_night", t.qualityNight)
        put("icam_quality_portrait", t.qualityPortrait)
        put("icam_ev_astro", t.evAstro)
        put("icam_frames_portrait", t.portraitFrameCount)
        put("icam_bitrate", s.video.bitrate)
        put("icam_video_aspect", s.video.aspect.rawValue)
        put("icam_audio_mode", s.video.audioMode.rawValue)
        put("icam_mic", s.video.mic.rawValue)

        var out = "<?xml version='1.0' encoding='utf-8' standalone='yes' ?>\n<map>\n"
        for (k, v) in rows {
            out += "    <string name=\"\(escape(k))\">\(escape(v))</string>\n"
        }
        return out + "</map>\n"
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// Guarda la config en la carpeta de configs (aparece en la lista) y
    /// devuelve el archivo para compartir.
    static func save(name: String, settings: AppSettings, tuning: Tuning) -> URL? {
        let fm = FileManager.default
        try? fm.createDirectory(at: GCamXMLStore.folder, withIntermediateDirectories: true)
        let safe = name.replacingOccurrences(of: "/", with: "-").trimmingCharacters(in: .whitespaces)
        let url = GCamXMLStore.folder.appendingPathComponent((safe.isEmpty ? "iCam" : safe) + ".xml")
        let text = xml(name: safe.isEmpty ? "iCam" : safe, settings: settings, tuning: tuning)
        return (try? text.write(to: url, atomically: true, encoding: .utf8)) != nil ? url : nil
    }
}

// MARK: - Importar lo mismo

extension GCamXMLConfig {
    /// Archivos, vibración, marca de agua, bitrate de LMC y las claves icam_*.
    func applyOutputPrefs(to s: inout AppSettings, tuning t: inout Tuning) {
        var o = s.output
        if let v = values["pref_prefix_key"] ?? values["prefix_key"], Int(v) == nil { o.photoPrefix = v }
        if let v = values["pref_vid_prefix_key"] { o.videoPrefix = v }
        if let v = number("pref_vibro_key") { o.hapticShutter = v != 0 }
        if let v = number("pref_vibro_button_key") { o.hapticButtons = v != 0 }
        if let on = number("pref_photo_watermark_key") {
            if on == 0 {
                o.watermark = .none
            } else {
                let i = Int(number("pref_watermark_type_key") ?? 1)
                o.watermark = WatermarkStyle.allCases.indices.contains(i) && i > 0 ? WatermarkStyle.allCases[i] : .text
            }
        }
        if let v = values["pref_watermark_title_key"], !v.isEmpty { o.watermarkTitle = v }
        s.output = o

        // Bitrate de LMC (índice de IsoTime.getBitrate, en Mbps) → el escalón más cercano.
        if let i = number("pref_bitrate_key").map({ Int($0) }) {
            let lmc: [Double] = [0, 0.8, 4, 8, 12, 16, 20, 24, 28, 32, 36, 40, 48, 56, 64, 72, 80, 96, 120]
            if lmc.indices.contains(i) {
                let mbps = lmc[i]
                s.video.bitrate = mbps == 0 ? 0
                    : VideoSettings.bitrateSteps.filter { $0 > 0 }.min { abs(Double($0) - mbps) < abs(Double($1) - mbps) } ?? 0
            }
        }

        if let v = number("icam_saturation") { t.lookSaturation = v }
        if let v = number("icam_clarity") { t.lookClarity = v }
        if let v = number("icam_sharpen") { t.sharpenGlobalScale = v }
        if let v = number("icam_hdr_strength") { t.hdrStrength = v }
        if let v = number("icam_underexposure") { t.underexposureEV = v }
        if let v = number("icam_shadow_boost") { t.maxShadowBoostEV = min(max(v, 0), 3) }
        if let v = number("icam_noise_scale") { t.noiseScale = min(max(v, 0.25), 4) }
        if let v = number("icam_quality_night") { t.qualityNight = Int(v) }
        if let v = number("icam_quality_portrait") { t.qualityPortrait = Int(v) }
        if let v = number("icam_ev_astro") { t.evAstro = min(max(v, -2), 2) }
        if let v = number("icam_frames_portrait") { t.portraitFrameCount = min(max(Int(v), 2), 30) }
        if let v = number("icam_bitrate") { s.video.bitrate = Int(v) }
        if let v = values["icam_video_aspect"].flatMap(VideoAspect.init(rawValue:)) { s.video.aspect = v }
        if let v = values["icam_audio_mode"].flatMap(AudioMode.init(rawValue:)) { s.video.audioMode = v }
        if let v = values["icam_mic"].flatMap(MicInput.init(rawValue:)) { s.video.mic = v }
    }
}
