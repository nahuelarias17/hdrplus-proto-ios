import Foundation

/// Elige el frame base como el más nítido entre los primeros candidatos
/// (GCam: num_base_frame_candidates = 4). Métrica: energía del gradiente
/// normalizada por el brillo medio, para que no gane el frame más claro.
enum BaseFrameSelector {
    static func select(frames: [CapturedFrame], decoder: RawDecoder, candidates: Int) -> (index: Int, scores: [Float]) {
        let n = min(max(candidates, 1), frames.count)
        var scores: [Float] = []
        for i in 0..<n {
            guard let thumb = decoder.lumaThumbnail(frames[i].dng) else {
                scores.append(0)
                continue
            }
            scores.append(sharpness(thumb.values, width: thumb.width, height: thumb.height))
        }
        let best = scores.indices.max(by: { scores[$0] < scores[$1] }) ?? 0
        return (best, scores)
    }

    static func sharpness(_ y: [Float], width w: Int, height h: Int) -> Float {
        var energy: Double = 0
        var mean: Double = 0
        for row in 1..<(h - 1) {
            for col in 1..<(w - 1) {
                let i = row * w + col
                let v = sqrt(max(y[i], 0))
                let gx = sqrt(max(y[i + 1], 0)) - sqrt(max(y[i - 1], 0))
                let gy = sqrt(max(y[i + w], 0)) - sqrt(max(y[i - w], 0))
                energy += Double(gx * gx + gy * gy)
                mean += Double(v)
            }
        }
        let count = Double((w - 2) * (h - 2))
        mean /= count
        return Float(energy / count / max(mean * mean, 1e-9))
    }
}
