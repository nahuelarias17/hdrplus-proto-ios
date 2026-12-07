import Accelerate
import Foundation

/// Elige el frame base como el más nítido entre los primeros candidatos
/// (GCam: num_base_frame_candidates = 4). Métrica: energía del gradiente
/// normalizada por el brillo medio, para que no gane el frame más claro.
enum BaseFrameSelector {
    static func select(frames: [CapturedFrame], decoder: RawDecoder, candidates: Int) -> (index: Int, scores: [Float]) {
        let n = min(max(candidates, 1), frames.count)
        var scores: [Float] = []
        for i in 0..<n {
            // Cada miniatura (CIRAWFilter + bitmap) se suelta antes de la siguiente.
            let score: Float = autoreleasepool {
                guard let thumb = decoder.lumaThumbnail(frames[i].dng) else { return 0 }
                return sharpness(thumb.values, width: thumb.width, height: thumb.height)
            }
            scores.append(score)
        }
        let best = scores.indices.max(by: { scores[$0] < scores[$1] }) ?? 0
        return (best, scores)
    }

    /// Misma métrica que antes (gradiente central de √luma sobre el interior),
    /// vectorizada con vDSP: √ de toda la imagen una vez y, por fila, restas
    /// desplazadas y suma de cuadrados.
    static func sharpness(_ y: [Float], width w: Int, height h: Int) -> Float {
        guard w > 2, h > 2, y.count >= w * h else { return 0 }
        let n = w * h
        // s = √max(y, 0)
        var s = [Float](repeating: 0, count: n)
        y.withUnsafeBufferPointer { src in
            s.withUnsafeMutableBufferPointer { dst in
                var lo: Float = 0
                vDSP_vthr(src.baseAddress!, 1, &lo, dst.baseAddress!, 1, vDSP_Length(n))
                var count = Int32(n)
                vvsqrtf(dst.baseAddress!, dst.baseAddress!, &count)
            }
        }
        let inner = w - 2
        var gx = [Float](repeating: 0, count: inner)
        var gy = [Float](repeating: 0, count: inner)
        var energy: Double = 0
        var mean: Double = 0
        s.withUnsafeBufferPointer { sp in
            gx.withUnsafeMutableBufferPointer { gxp in
                gy.withUnsafeMutableBufferPointer { gyp in
                    let base = sp.baseAddress!
                    let len = vDSP_Length(inner)
                    for row in 1..<(h - 1) {
                        let c = base + row * w + 1          // primer píxel interior de la fila
                        // vDSP_vsub(B, A) = A − B
                        vDSP_vsub(c - 1, 1, c + 1, 1, gxp.baseAddress!, 1, len)
                        vDSP_vsub(c - w, 1, c + w, 1, gyp.baseAddress!, 1, len)
                        var ex: Float = 0, ey: Float = 0, sum: Float = 0
                        vDSP_svesq(gxp.baseAddress!, 1, &ex, len)
                        vDSP_svesq(gyp.baseAddress!, 1, &ey, len)
                        vDSP_sve(c, 1, &sum, len)
                        energy += Double(ex) + Double(ey)
                        mean += Double(sum)
                    }
                }
            }
        }
        let count = Double(inner * (h - 2))
        mean /= count
        return Float(energy / count / max(mean * mean, 1e-9))
    }
}
