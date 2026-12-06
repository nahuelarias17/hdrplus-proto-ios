import CoreImage
import Metal

struct SkyParams {
    var darken: Float
    var denoise: Float
    var desaturate: Float
    var pad: Float = 0
}

/// Optimización de cielo de Noche/Astro (sky_optimization.cc de GCam): máscara de
/// cielo con el segmentador de GCam del pack y, si no está, con una estimación
/// propia (región conectada desde arriba, lisa y sin bordes). Después corre
/// `sky_finish` (denoise que respeta estrellas, oscurecer y quitar ruido de color).
final class SkyProcessor {
    private let metal: MetalContext
    private let bridge: ImageBridge
    private lazy var segmenter = SkySegmenter()

    init(metal: MetalContext, ciContext: CIContext) {
        self.metal = metal
        bridge = ImageBridge(ciContext: ciContext)
    }

    /// Devuelve "modelo GCam", "estimado" o nil si no hubo cielo.
    func process(source: MTLTexture, destination: MTLTexture, kind: ShotKind, tuning: Tuning) throws -> String? {
        guard let image = bridge.ciImage(source) else { throw PipelineError.output }
        let n = SkySegmenter.size
        var prob: [Float]?
        var how = "modelo GCam"
        if let segmenter {
            prob = segmenter.segment(image, bridge: bridge)
        }
        if prob == nil, let rgb = bridge.rgb(image, width: n, height: n) {
            prob = Self.estimate(rgb, n: n)
            how = "estimado"
        }
        guard let prob, prob.reduce(0, +) / Float(prob.count) > 0.02,
              let maskImg = bridge.ciImage(map: prob, width: n, height: n) else { return nil }
        let maskTex = try bridge.texture(from: maskImg, width: max(source.width / 4, 1),
                                         height: max(source.height / 4, 1), metal: metal)
        var p = kind == .astro
            ? SkyParams(darken: tuning.astroSkyDarken, denoise: 0.035, desaturate: 0.6)
            : SkyParams(darken: tuning.astroSkyDarken * 0.5, denoise: 0.025, desaturate: 0.35)
        guard let cb = metal.queue.makeCommandBuffer(),
              let enc = cb.makeComputeCommandEncoder() else { throw PipelineError.allocation("command buffer") }
        enc.setTexture(source, index: 0)
        enc.setTexture(maskTex, index: 1)
        enc.setTexture(destination, index: 2)
        enc.setBytes(&p, length: MemoryLayout<SkyParams>.stride, index: 0)
        metal.dispatch(enc, "sky_finish", width: destination.width, height: destination.height)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        return how
    }

    /// Cielo estimado: por columna, desde arriba, mientras la imagen sea lisa y no
    /// haya un salto fuerte de luma (horizonte, árboles, edificios).
    static func estimate(_ rgb: [Float], n: Int) -> [Float] {
        var y = [Float](repeating: 0, count: n * n)
        for i in 0..<(n * n) {
            y[i] = 0.2126 * rgb[i * 3] + 0.7152 * rgb[i * 3 + 1] + 0.0722 * rgb[i * 3 + 2]
        }
        var m = [Float](repeating: 0, count: n * n)
        for x in 0..<n {
            var ref = y[x]
            for row in 0..<n {
                let i = row * n + x
                let gx = x > 0 && x < n - 1 ? abs(y[i + 1] - y[i - 1]) : 0
                let gy = row > 0 && row < n - 1 ? abs(y[i + n] - y[i - n]) : 0
                if gx + gy > 0.08 || abs(y[i] - ref) > 0.12 { break }
                ref = ref * 0.9 + y[i] * 0.1
                m[i] = 1
            }
        }
        // Suavizado separable para que la transición no se note.
        for _ in 0..<3 {
            var t = m
            for r in 0..<n {
                for c in 1..<(n - 1) { t[r * n + c] = (m[r * n + c - 1] + m[r * n + c] + m[r * n + c + 1]) / 3 }
            }
            for r in 1..<(n - 1) {
                for c in 0..<n { m[r * n + c] = (t[(r - 1) * n + c] + t[r * n + c] + t[(r + 1) * n + c]) / 3 }
            }
        }
        return m
    }
}
