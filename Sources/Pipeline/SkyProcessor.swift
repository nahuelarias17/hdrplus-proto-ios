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
        guard let prob, prob.reduce(0, +) / Float(prob.count) > 0.02 else { return nil }
        // Refinado del borde (GCam: SkyMaskGuidedFilter en mask_refinement.cc): filtro
        // guiado por el color de la foto a 1/4 de resolución, así la máscara sigue el
        // contorno real de árboles y techos en vez del escalón de la máscara de 256 px.
        let gw = max(source.width / 4, 1), gh = max(source.height / 4, 1)
        var mask = Self.upsample(prob, n: n, width: gw, height: gh)
        if let guide = bridge.rgb(image, width: gw, height: gh) {
            // Radio ≈ 20 px a 1/4 de 3024 px de ancho y afinado sigmoide (k = 12), medidos en
            // analisis_rn8p/Guiado.cs: el cielo sin tratar junto al borde baja de 9,7 % a 0,7 %.
            let r = max(4, Int((Float(min(gw, gh)) * 20 / 756).rounded()))
            mask = Self.guidedFilter(guide: guide, mask: mask, width: gw, height: gh, radius: r, eps: 1e-4)
                .map { (v: Float) -> Float in 1 / (1 + exp(-12 * (v - 0.5))) }
            how += " + borde guiado"
        }
        // colorManaged: false → los valores llegan tal cual (antes se linealizaban y un
        // 50 % de cielo quedaba en ~21 %, dejando sin tratar la franja junto a los bordes).
        guard let maskImg = bridge.ciImage(map: mask, width: gw, height: gh, colorManaged: false) else { return nil }
        let maskTex = try bridge.texture(from: maskImg, width: gw, height: gh, metal: metal)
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

extension SkyProcessor {
    /// Máscara n×n → w×h, bilineal.
    static func upsample(_ m: [Float], n: Int, width w: Int, height h: Int) -> [Float] {
        var out = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            let fy = min(max((Float(y) + 0.5) * Float(n) / Float(h) - 0.5, 0), Float(n - 1))
            let y0 = Int(fy), y1 = min(y0 + 1, n - 1), ay = fy - Float(y0)
            for x in 0..<w {
                let fx = min(max((Float(x) + 0.5) * Float(n) / Float(w) - 0.5, 0), Float(n - 1))
                let x0 = Int(fx), x1 = min(x0 + 1, n - 1), ax = fx - Float(x0)
                let a = m[y0 * n + x0] * (1 - ax) + m[y0 * n + x1] * ax
                let b = m[y1 * n + x0] * (1 - ax) + m[y1 * n + x1] * ax
                out[y * w + x] = a * (1 - ay) + b * ay
            }
        }
        return out
    }

    /// Media en ventana (2r+1)² con imagen integral (bordes recortados).
    private static func boxMean(_ v: [Float], width w: Int, height h: Int, radius r: Int) -> [Float] {
        var s = [Double](repeating: 0, count: (w + 1) * (h + 1))
        for y in 0..<h {
            var row = 0.0
            for x in 0..<w {
                row += Double(v[y * w + x])
                s[(y + 1) * (w + 1) + x + 1] = s[y * (w + 1) + x + 1] + row
            }
        }
        var out = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            let y0 = max(y - r, 0), y1 = min(y + r + 1, h)
            for x in 0..<w {
                let x0 = max(x - r, 0), x1 = min(x + r + 1, w)
                let sum = s[y1 * (w + 1) + x1] - s[y0 * (w + 1) + x1] - s[y1 * (w + 1) + x0] + s[y0 * (w + 1) + x0]
                out[y * w + x] = Float(sum / Double((y1 - y0) * (x1 - x0)))
            }
        }
        return out
    }

    /// Filtro guiado con guía de color (He, Sun y Tang 2010): q = a·I + b por ventana.
    static func guidedFilter(guide rgb: [Float], mask p: [Float], width w: Int, height h: Int,
                             radius r: Int, eps: Float) -> [Float] {
        let n = w * h
        var I = [[Float]](repeating: [Float](repeating: 0, count: n), count: 3)
        for i in 0..<n { for c in 0..<3 { I[c][i] = rgb[i * 3 + c] } }
        func box(_ v: [Float]) -> [Float] { boxMean(v, width: w, height: h, radius: r) }
        func mul(_ a: [Float], _ b: [Float]) -> [Float] { (0..<n).map { a[$0] * b[$0] } }
        let mI = I.map { box($0) }
        let mp = box(p)
        let mIp = (0..<3).map { box(mul(I[$0], p)) }
        // Covarianzas de la guía: rr rg rb gg gb bb
        let pairs = [(0, 0), (0, 1), (0, 2), (1, 1), (1, 2), (2, 2)]
        let cov = pairs.map { (a, b) -> [Float] in
            let m = box(mul(I[a], I[b]))
            return (0..<n).map { m[$0] - mI[a][$0] * mI[b][$0] }
        }
        var A = [[Float]](repeating: [Float](repeating: 0, count: n), count: 3)
        var B = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let s00 = cov[0][i] + eps, s01 = cov[1][i], s02 = cov[2][i]
            let s11 = cov[3][i] + eps, s12 = cov[4][i], s22 = cov[5][i] + eps
            let c0 = mIp[0][i] - mI[0][i] * mp[i]
            let c1 = mIp[1][i] - mI[1][i] * mp[i]
            let c2 = mIp[2][i] - mI[2][i] * mp[i]
            // Inversa de la 3×3 simétrica.
            let i00 = s11 * s22 - s12 * s12, i01 = s02 * s12 - s01 * s22, i02 = s01 * s12 - s02 * s11
            let i11 = s00 * s22 - s02 * s02, i12 = s01 * s02 - s00 * s12, i22 = s00 * s11 - s01 * s01
            let det = s00 * i00 + s01 * i01 + s02 * i02
            let d = abs(det) > 1e-12 ? 1 / det : 0
            let a0 = (i00 * c0 + i01 * c1 + i02 * c2) * d
            let a1 = (i01 * c0 + i11 * c1 + i12 * c2) * d
            let a2 = (i02 * c0 + i12 * c1 + i22 * c2) * d
            A[0][i] = a0; A[1][i] = a1; A[2][i] = a2
            var bi: Float = mp[i]
            bi -= a0 * mI[0][i]
            bi -= a1 * mI[1][i]
            bi -= a2 * mI[2][i]
            B[i] = bi
        }
        let mA = A.map { box($0) }
        let mB = box(B)
        var q = [Float](repeating: 0, count: n)
        for i in 0..<n {
            var v: Float = mB[i]
            v += mA[0][i] * I[0][i]
            v += mA[1][i] * I[1][i]
            v += mA[2][i] * I[2][i]
            q[i] = min(max(v, 0), 1)
        }
        return q
    }
}
