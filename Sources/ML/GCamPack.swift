import Foundation

/// Pack local de assets de GCam. No viaja en el repo ni en el IPA: se copia al
/// iPhone (iTunes → Compartir archivos, o la app Archivos → "En mi iPhone",
/// o el botón "Importar pack" de Ajustes) y la app lo busca en Documents.
///
/// Nombres esperados (los arma `gcam-ios/gcam_assets_local/pack/`):
/// - `sky_segmenter.tflite`         (modelo embebido en 0x7D85290)
/// - `portrait_depth_refine.tflite` (modelo embebido en 0x61FAAC0)
/// - `mgc_tone_base.bin`            (curva base de tono de libgcam MGC 6.1, 4096 uint16)
/// - `mgc_raw_sat.bin`              (curva raw de MGC 6.1 y su inversa, 2 × 4096 uint16)
/// - `pixel_hlg_tone.bin`          (curvas de tono del video HLG de Pixel 10, 4 × 129 float32)
/// - `mgc_dither.bin`               (tabla de dither del acabado de MGC 6.1, 16×128 bytes 0..15)
enum GCamPack {
    enum Asset: String, CaseIterable {
        case skySegmenter = "sky_segmenter.tflite"
        case portraitDepthRefine = "portrait_depth_refine.tflite"
        case mgcToneBase = "mgc_tone_base.bin"
        case mgcRawSat = "mgc_raw_sat.bin"
        case mgcDither = "mgc_dither.bin"
        case pixelHlgTone = "pixel_hlg_tone.bin"

        var label: String {
            switch self {
            case .skySegmenter: return "Cielo (Astro)"
            case .portraitDepthRefine: return "Profundidad (Retrato)"
            case .mgcToneBase: return "Tono MGC"
            case .mgcRawSat: return "Curva raw MGC"
            case .mgcDither: return "Dither MGC"
            case .pixelHlgTone: return "Tono HDR Pixel"
            }
        }
    }

    static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    /// Busca el asset en Documents y en Documents/gcam_pack (o cualquier subcarpeta de un nivel).
    static func url(for asset: Asset) -> URL? {
        let fm = FileManager.default
        var dirs = [documents, documents.appendingPathComponent("gcam_pack")]
        if let subs = try? fm.contentsOfDirectory(at: documents, includingPropertiesForKeys: [.isDirectoryKey]) {
            dirs += subs.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        }
        for d in dirs {
            let u = d.appendingPathComponent(asset.rawValue)
            if fm.fileExists(atPath: u.path) { return u }
        }
        return nil
    }

    static var summary: String {
        Asset.allCases.map { "\($0.label): \(url(for: $0) != nil ? "✓" : "—")" }.joined(separator: " · ")
    }

    /// Copia archivos elegidos con el selector de documentos a Documents/gcam_pack.
    static func importFiles(_ urls: [URL]) -> Int {
        let fm = FileManager.default
        let dest = documents.appendingPathComponent("gcam_pack")
        try? fm.createDirectory(at: dest, withIntermediateDirectories: true)
        var n = 0
        for u in urls {
            let scoped = u.startAccessingSecurityScopedResource()
            defer { if scoped { u.stopAccessingSecurityScopedResource() } }
            let target = dest.appendingPathComponent(u.lastPathComponent)
            try? fm.removeItem(at: target)
            if (try? fm.copyItem(at: u, to: target)) != nil { n += 1 }
        }
        return n
    }
}
