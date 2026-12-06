import Foundation

/// Refinador de profundidad del Retrato de GCam (modelo embebido en 0x61FAAC0):
/// entradas `rgb` 480×640×3, `depth`, `confidence` y `segmentation` 480×640×1;
/// salida `final_output` 480×640×1. Internamente concatena todo y corre un
/// encoder-decoder con tres ramas (rgb, depth+confidence, segmentación).
/// Trabaja apaisado, como el sensor.
final class DepthRefiner {
    static let width = 640
    static let height = 480
    private let model: TFLiteModel

    init?() {
        guard let url = GCamPack.url(for: .portraitDepthRefine), let m = try? TFLiteModel(url: url) else { return nil }
        model = m
    }

    /// Todo en [0, 1], apaisado 640×480, fila 0 arriba. Devuelve la profundidad
    /// refinada o nil si la salida no es razonable (entonces se usa la de entrada).
    func refine(rgb: [Float], depth: [Float], confidence: [Float], segmentation: [Float]) -> [Float]? {
        guard let out = try? model.run([rgb, depth, confidence, segmentation]),
              out.count == Self.width * Self.height else { return nil }
        var lo = Float.greatestFiniteMagnitude, hi = -Float.greatestFiniteMagnitude
        for v in out {
            if !v.isFinite { return nil }
            lo = min(lo, v)
            hi = max(hi, v)
        }
        guard hi - lo > 1e-4 else { return nil }
        // Misma escala que la entrada: si el modelo devolvió otra, se lleva a [0, 1].
        if lo < -0.05 || hi > 1.05 {
            return out.map { ($0 - lo) / (hi - lo) }
        }
        return out.map { min(max($0, 0), 1) }
    }
}
