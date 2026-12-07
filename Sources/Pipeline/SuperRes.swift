import Metal
import ImageIO
import CoreVideo
import simd

/// Mosaico Bayer crudo de una foto (copiado del pixelBuffer de AVCapturePhoto).
struct BayerFrame {
    let data: Data          // UInt16 por píxel, filas sin relleno
    let width: Int
    let height: Int
    /// 0 RGGB, 1 GRBG, 2 GBRG, 3 BGGR
    let cfa: Int

    static func from(_ pb: CVPixelBuffer) -> BayerFrame? {
        let cfa: Int
        switch CVPixelBufferGetPixelFormatType(pb) {
        case kCVPixelFormatType_14Bayer_RGGB: cfa = 0
        case kCVPixelFormatType_14Bayer_GRBG: cfa = 1
        case kCVPixelFormatType_14Bayer_GBRG: cfa = 2
        case kCVPixelFormatType_14Bayer_BGGR: cfa = 3
        default: return nil
        }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let rb = CVPixelBufferGetBytesPerRow(pb)
        var data = Data(count: w * h * 2)
        data.withUnsafeMutableBytes { dst in
            guard let d = dst.baseAddress else { return }
            for y in 0..<h { memcpy(d + y * w * 2, base + y * rb, w * 2) }
        }
        return BayerFrame(data: data, width: w, height: h, cfa: cfa)
    }
}

struct SRParams {
    var black = SIMD4<Float>(repeating: 0)
    var gain = SIMD4<Float>(repeating: 1)
    var chan = SIMD4<Int32>(0, 1, 1, 2)
    var sw: UInt32 = 0, sh: UInt32 = 0
    var qw: UInt32 = 0, qh: UInt32 = 0
    var ow: UInt32 = 0, oh: UInt32 = 0
    var center = SIMD2<Float>(0, 0)
    var zoom: Float = 1
    var tile: UInt32 = 16
    var gridW: UInt32 = 1, gridH: UInt32 = 1
    var frameWeight: Float = 1
    var isBase: UInt32 = 0
    var blurThreshold: Float = 1
    var blurScale: Float = 0.25
    var cov1 = SIMD4<Float>(repeating: 1)
    var cov2 = SIMD2<Float>(repeating: 1)
    var greenImpact: Float = 0.5
    var shot: Float = 0
    var read: Float = 0
    var rejMul: Float = 1
    var rejThr: Float = 1
}

struct SRPlace {
    var m0 = SIMD4<Float>(1, 0, 0, 0)
    var m1 = SIMD4<Float>(0, 1, 0, 0)
    var m2 = SIMD4<Float>(0, 0, 1, 0)
    var r0 = SIMD2<Int32>(1, 0)
    var r1 = SIMD2<Int32>(0, 1)
    var W: UInt32 = 0, H: UInt32 = 0
    var sw: UInt32 = 0, sh: UInt32 = 0
    var zoom: Float = 1
    var clip = SIMD3<Float>(repeating: 1)
    var blocks: UInt32 = 48
}

/// Zoom por superresolución sobre la ráfaga Bayer (Super Res Zoom / SABRE de GCam).
final class SuperRes {
    static let minZoom: Float = 1.2

    /// Tabla del núcleo de SABRE en libgcam MGC 6.1 (DAT_00ed8ea0…, ed3e00, ed7ff0):
    /// (tamaño base, multiplicador de desenfoque, corte de gradiente, transición, estirado, encogido),
    /// de menos a más ruido. Se interpola por la ganancia analógica.
    static let kernelTable: [[Float]] = [
        [1.0, 4.8, 3.1, 2.1, 5, 5],
        [3.0, 2.8, 1.8, 1.2, 5, 5],
        [6.0, 2.8, 1.8, 1.2, 5, 5],
        [16.0, 2.4, 1.5, 0.7, 5, 5],
        [36.0, 1.4, 0.6, 0.5, 5, 5],
    ]

    private let metal: MetalContext
    private let aligner: Aligner
    private var p = SRParams()
    private var place = SRPlace()
    private let bayerW: Int, bayerH: Int, cfa: Int
    private var baseBayer: MTLTexture
    private var baseCov: MTLTexture
    private var baseGuide: MTLTexture
    private var basePyr: LumaPyramid
    private let accC: MTLBuffer
    private let accW: MTLBuffer
    private let dummyFlow: MTLBuffer
    private(set) var frames = 1
    private(set) var log: String

    // MARK: arranque

    /// Prepara la superresolución con el frame base. Devuelve nil (y el motivo) si no se puede.
    static func start(metal: MetalContext, base: CapturedFrame, reference: MTLTexture, decoder: RawDecoder,
                      zoom: Float, analogGain: Float, noise: NoiseModel, tile: Int, radius: Int) -> (SuperRes?, String) {
        guard let bayer = base.bayer else { return (nil, "SR: sin Bayer") }
        guard let meta = dngLevels(base.dng) else { return (nil, "SR: el DNG no trae BlackLevel/WhiteLevel") }
        // Control: el nivel de blanco tiene que coincidir con los valores del buffer.
        let (mx, mn) = bayerRange(bayer)
        let black0 = meta.black.min() ?? 0
        guard meta.white > black0 + 64, Float(mx) <= meta.white * 1.05 + 4 else {
            return (nil, String(format: "SR: niveles raros (negro %.0f blanco %.0f máx %d mín %d)", black0, meta.white, mx, mn))
        }
        guard let geo = findGeometry(bayer: bayer, black: meta.black, white: meta.white, dng: base.dng,
                                     decoder: decoder, refW: reference.width, refH: reference.height) else {
            return (nil, "SR: no se pudo ubicar el Bayer respecto de la imagen")
        }
        do {
            let sr = try SuperRes(metal: metal, bayer: bayer, meta: meta, geo: geo, refW: reference.width,
                                  refH: reference.height, zoom: zoom, analogGain: analogGain, noise: noise,
                                  tile: tile, radius: radius)
            return (sr, sr.log)
        } catch {
            return (nil, "SR: \(error.localizedDescription)")
        }
    }

    private init(metal: MetalContext, bayer: BayerFrame, meta: DNGLevels, geo: Geometry, refW: Int, refH: Int,
                 zoom: Float, analogGain: Float, noise: NoiseModel, tile: Int, radius: Int) throws {
        self.metal = metal
        aligner = try Aligner(metal: metal, tileSize: tile, radius: radius)
        bayerW = bayer.width
        bayerH = bayer.height
        cfa = bayer.cfa
        var prm = SRParams()
        var plc = SRPlace()

        let chans: [[Int32]] = [[0, 1, 1, 2], [1, 0, 2, 1], [1, 2, 0, 1], [2, 1, 1, 0]]
        let ch = chans[bayer.cfa]
        let blk: [Float] = meta.black.count >= 4 ? Array(meta.black.prefix(4)) : Array(repeating: meta.black.first ?? 0, count: 4)
        var wb: [Float] = [1, 1, 1]
        if let n = meta.neutral, n.count >= 3, n[0] > 0, n[1] > 0, n[2] > 0 { wb = [n[1] / n[0], 1, n[1] / n[2]] }
        prm.chan = SIMD4(ch[0], ch[1], ch[2], ch[3])
        prm.black = SIMD4(blk[0], blk[1], blk[2], blk[3])
        prm.gain = SIMD4((0..<4).map { wb[Int(ch[$0])] / max(meta.white - blk[$0], 1) })
        prm.sw = UInt32(bayer.width); prm.sh = UInt32(bayer.height)
        prm.qw = UInt32(bayer.width / 2); prm.qh = UInt32(bayer.height / 2)
        // Grilla de salida en ejes del sensor.
        let swap = geo.r0.x == 0
        let ow = swap ? refH : refW, oh = swap ? refW : refH
        prm.ow = UInt32(ow); prm.oh = UInt32(oh)
        prm.center = geo.center
        prm.zoom = zoom
        prm.tile = UInt32(tile)
        let g = max(analogGain, 1)
        prm.shot = noise.ks * g + noise.os
        prm.read = noise.kr2 * g * g + noise.kr
        let k = SuperRes.kernelParams(gain: g)
        // covariance_parameters1/2 de GCam (FUN_00822dd0).
        prm.cov1 = SIMD4(k[5] / k[0], 1 / (k[0] * k[4]), k[2], 1 / k[0])
        prm.cov2 = SIMD2(1 / (k[0] * k[1]), 1 / k[3])

        plc.r0 = geo.r0
        plc.r1 = geo.r1
        plc.W = UInt32(refW); plc.H = UInt32(refH)
        plc.sw = UInt32(ow); plc.sh = UInt32(oh)
        plc.zoom = zoom
        plc.clip = SIMD3(wb[0], wb[1], wb[2])

        accC = try metal.makeBuffer(length: ow * oh * 16, label: "SR color")
        accW = try metal.makeBuffer(length: ow * oh * 16, label: "SR peso")
        dummyFlow = try metal.makeBuffer(length: 16, label: "SR flujo vacío")
        guard let cb = metal.queue.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() else {
            throw PipelineError.allocation("SR")
        }
        blit.fill(buffer: accC, range: 0..<accC.length, value: 0)
        blit.fill(buffer: accW, range: 0..<accW.length, value: 0)
        blit.fill(buffer: dummyFlow, range: 0..<dummyFlow.length, value: 0)
        blit.endEncoding()
        let maps = try SuperRes.analyze(metal: metal, bayer: bayer, p: prm, cb: cb)
        cb.commit()
        cb.waitUntilCompleted()
        p = prm
        place = plc
        baseBayer = maps.bayer
        baseCov = maps.cov
        baseGuide = maps.guide
        basePyr = maps.pyr

        log = String(format: "SR: zoom %.2f, Bayer %dx%d cfa %d, negro %.0f blanco %.0f, wb %.2f/%.2f, orient (%d,%d|%d,%d) centro (%.1f,%.1f) corr %.3f, núcleo base %.2f",
                     zoom, bayer.width, bayer.height, bayer.cfa, blk[0], meta.white, wb[0], wb[2],
                     geo.r0.x, geo.r0.y, geo.r1.x, geo.r1.y, geo.center.x, geo.center.y, geo.score, k[0])
    }

    static func kernelParams(gain: Float) -> [Float] {
        let t = kernelTable
        if gain <= t[0][0] { return t[0] }
        for i in 0..<(t.count - 1) where gain <= t[i + 1][0] {
            let f = (gain - t[i][0]) / (t[i + 1][0] - t[i][0])
            return (0..<6).map { t[i][$0] + (t[i + 1][$0] - t[i][$0]) * f }
        }
        return t[t.count - 1]
    }

    // MARK: mapas por cuadro

    private struct Maps {
        let bayer: MTLTexture, cov: MTLTexture, guide: MTLTexture, pyr: LumaPyramid
    }

    private static func upload(metal: MetalContext, _ b: BayerFrame) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Uint, width: b.width, height: b.height,
                                                            mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = metal.device.makeTexture(descriptor: desc) else { throw PipelineError.allocation("Bayer") }
        b.data.withUnsafeBytes { raw in
            tex.replace(region: MTLRegionMake2D(0, 0, b.width, b.height), mipmapLevel: 0,
                        withBytes: raw.baseAddress!, bytesPerRow: b.width * 2)
        }
        return tex
    }

    private static func analyze(metal: MetalContext, bayer b: BayerFrame, p: SRParams, cb: MTLCommandBuffer) throws -> Maps {
        var p = p
        let tex = try upload(metal: metal, b)
        let qw = Int(p.qw), qh = Int(p.qh)
        let quads = try metal.makeTexture(.rgba32Float, width: qw, height: qh)
        let grey = try metal.makeTexture(.r32Float, width: qw, height: qh)
        let cov = try metal.makeTexture(.rgba16Float, width: qw, height: qh)
        let guide = try metal.makeTexture(.rgba16Float, width: qw, height: qh)
        guard let enc = cb.makeComputeCommandEncoder() else { throw PipelineError.allocation("encoder") }
        enc.setTexture(tex, index: 0)
        enc.setTexture(quads, index: 1)
        enc.setTexture(grey, index: 2)
        enc.setBytes(&p, length: MemoryLayout<SRParams>.stride, index: 0)
        metal.dispatch(enc, "sr_quads", width: qw, height: qh)
        enc.setTexture(quads, index: 0)
        enc.setTexture(cov, index: 1)
        enc.setTexture(guide, index: 2)
        metal.dispatch(enc, "sr_maps", width: qw, height: qh)
        // Pirámide del gris para el alineado de HDR+ (factores 2, 4, 4).
        var levels = [grey]
        var prev = grey
        for f in LumaPyramid.factors {
            let w = max(1, (prev.width + f - 1) / f), h = max(1, (prev.height + f - 1) / f)
            let lv = try metal.makeTexture(.r32Float, width: w, height: h)
            var factor = UInt32(f)
            enc.setTexture(prev, index: 0)
            enc.setTexture(lv, index: 1)
            enc.setBytes(&factor, length: MemoryLayout<UInt32>.stride, index: 0)
            metal.dispatch(enc, "downsample_box", width: w, height: h)
            levels.append(lv)
            prev = lv
        }
        enc.endEncoding()
        return Maps(bayer: tex, cov: cov, guide: guide, pyr: LumaPyramid(levels: levels))
    }

    // MARK: acumulación

    /// Alinea un cuadro con el base (tiles + refinado subpíxel), calcula su robustez y lo acumula.
    func add(_ frame: CapturedFrame, frameWeight: Float) throws {
        guard let b = frame.bayer, b.width == bayerW, b.height == bayerH, b.cfa == cfa else { return }
        try autoreleasepool {
            guard let cb = metal.queue.makeCommandBuffer() else { throw PipelineError.allocation("command buffer") }
            let m = try SuperRes.analyze(metal: metal, bayer: b, p: p, cb: cb)
            let al = try aligner.align(reference: basePyr, alternate: m.pyr, commandBuffer: cb)
            var q = p
            q.gridW = UInt32(al.gridW)
            q.gridH = UInt32(al.gridH)
            q.frameWeight = frameWeight
            q.isBase = 0
            let flow = try metal.makeBuffer(length: al.gridW * al.gridH * 8, label: "SR flujo")
            let rej = try metal.makeTexture(.r16Float, width: Int(p.qw), height: Int(p.qh))
            let wgt = try metal.makeTexture(.r16Float, width: Int(p.qw), height: Int(p.qh))
            guard let enc = cb.makeComputeCommandEncoder() else { throw PipelineError.allocation("encoder") }
            enc.setTexture(basePyr.levels[0], index: 0)
            enc.setTexture(m.pyr.levels[0], index: 1)
            enc.setBuffer(al.offsets, offset: 0, index: 0)
            enc.setBuffer(flow, offset: 0, index: 1)
            enc.setBytes(&q, length: MemoryLayout<SRParams>.stride, index: 2)
            metal.dispatch(enc, "sr_refine", width: al.gridW, height: al.gridH)

            enc.setTexture(baseGuide, index: 0)
            enc.setTexture(m.guide, index: 1)
            enc.setTexture(rej, index: 2)
            enc.setBuffer(flow, offset: 0, index: 0)
            enc.setBytes(&q, length: MemoryLayout<SRParams>.stride, index: 1)
            metal.dispatch(enc, "sr_robust", width: Int(p.qw), height: Int(p.qh))

            enc.setTexture(rej, index: 0)
            enc.setTexture(wgt, index: 1)
            enc.setBytes(&q, length: MemoryLayout<SRParams>.stride, index: 0)
            metal.dispatch(enc, "sr_dilate", width: Int(p.qw), height: Int(p.qh))

            enc.setTexture(m.bayer, index: 0)
            enc.setTexture(m.cov, index: 1)
            enc.setTexture(wgt, index: 2)
            enc.setBuffer(accC, offset: 0, index: 0)
            enc.setBuffer(accW, offset: 0, index: 1)
            enc.setBuffer(flow, offset: 0, index: 2)
            enc.setBytes(&q, length: MemoryLayout<SRParams>.stride, index: 3)
            metal.dispatch(enc, "sr_accum", width: Int(p.ow), height: Int(p.oh))
            enc.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            frames += 1
        }
    }

    /// Suma el base (último, con núcleo más ancho donde faltan muestras), normaliza,
    /// ajusta el color a la referencia de Apple y escribe la imagen final ya ampliada.
    func finish(reference: MTLTexture, destination: MTLTexture) throws -> String {
        let ow = Int(p.ow), oh = Int(p.oh)
        let S = try metal.makeTexture(.rgba16Float, width: ow, height: oh)
        let n = Int(place.blocks)
        let pairs = try metal.makeSharedBuffer(length: n * n * 32, label: "SR pares")
        guard let cb = metal.queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else {
            throw PipelineError.allocation("command buffer")
        }
        var q = p
        q.isBase = 1
        q.frameWeight = 1
        enc.setTexture(baseBayer, index: 0)
        enc.setTexture(baseCov, index: 1)
        enc.setTexture(baseCov, index: 2)   // sin uso en el base
        enc.setBuffer(accC, offset: 0, index: 0)
        enc.setBuffer(accW, offset: 0, index: 1)
        enc.setBuffer(dummyFlow, offset: 0, index: 2)
        enc.setBytes(&q, length: MemoryLayout<SRParams>.stride, index: 3)
        metal.dispatch(enc, "sr_accum", width: ow, height: oh)

        enc.setBuffer(accC, offset: 0, index: 0)
        enc.setBuffer(accW, offset: 0, index: 1)
        enc.setTexture(S, index: 0)
        enc.setBytes(&q, length: MemoryLayout<SRParams>.stride, index: 2)
        metal.dispatch(enc, "sr_normalize", width: ow, height: oh)

        enc.setTexture(S, index: 0)
        enc.setTexture(reference, index: 1)
        enc.setBuffer(pairs, offset: 0, index: 0)
        enc.setBytes(&place, length: MemoryLayout<SRPlace>.stride, index: 1)
        metal.dispatch(enc, "sr_pairs", width: n, height: n)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()

        // Ajuste de color: salida = M·[rgb, 1] por mínimos cuadrados sobre los bloques válidos.
        let ptr = pairs.contents().bindMemory(to: SIMD4<Float>.self, capacity: n * n * 2)
        var xs: [SIMD3<Float>] = [], ys: [SIMD3<Float>] = []
        for i in 0..<(n * n) {
            let s = ptr[i * 2], r = ptr[i * 2 + 1]
            if s.w > 0.5 { continue }
            xs.append(SIMD3(s.x, s.y, s.z))
            ys.append(SIMD3(r.x, r.y, r.z))
        }
        guard xs.count >= 24, let m = SuperRes.fitAffine(xs, ys) else {
            throw PipelineError.allocation("SR: pocos bloques para el color (\(xs.count))")
        }
        place.m0 = m[0]; place.m1 = m[1]; place.m2 = m[2]
        var err: Float = 0
        for (x, y) in zip(xs, ys) {
            let o = SIMD3(simd_dot(SIMD3(m[0].x, m[0].y, m[0].z), x) + m[0].w,
                          simd_dot(SIMD3(m[1].x, m[1].y, m[1].z), x) + m[1].w,
                          simd_dot(SIMD3(m[2].x, m[2].y, m[2].z), x) + m[2].w)
            err += simd_length(o - y) / max(simd_length(y), 1e-3)
        }

        guard let cb2 = metal.queue.makeCommandBuffer(), let enc2 = cb2.makeComputeCommandEncoder() else {
            throw PipelineError.allocation("command buffer")
        }
        enc2.setTexture(S, index: 0)
        enc2.setTexture(reference, index: 1)
        enc2.setTexture(destination, index: 2)
        enc2.setBytes(&place, length: MemoryLayout<SRPlace>.stride, index: 0)
        metal.dispatch(enc2, "sr_place", width: destination.width, height: destination.height)
        enc2.endEncoding()
        cb2.commit()
        cb2.waitUntilCompleted()
        return String(format: "SR: %d cuadros, color con %d bloques (error medio %.1f %%)",
                      frames, xs.count, 100 * err / Float(xs.count))
    }

    /// Mínimos cuadrados de y_c = a·x + b (4 incógnitas por canal), ecuaciones normales.
    static func fitAffine(_ xs: [SIMD3<Float>], _ ys: [SIMD3<Float>]) -> [SIMD4<Float>]? {
        var A = [[Double]](repeating: [Double](repeating: 0, count: 4), count: 4)
        var B = [[Double]](repeating: [Double](repeating: 0, count: 3), count: 4)
        for (x, y) in zip(xs, ys) {
            let v = [Double(x.x), Double(x.y), Double(x.z), 1]
            for i in 0..<4 {
                for j in 0..<4 { A[i][j] += v[i] * v[j] }
                B[i][0] += v[i] * Double(y.x); B[i][1] += v[i] * Double(y.y); B[i][2] += v[i] * Double(y.z)
            }
        }
        // Regularización leve para que no explote con pocos colores.
        for i in 0..<3 { A[i][i] += 1e-6 * Double(xs.count) }
        // Gauss-Jordan
        for c in 0..<4 {
            var piv = c
            for r in c..<4 where abs(A[r][c]) > abs(A[piv][c]) { piv = r }
            if abs(A[piv][c]) < 1e-12 { return nil }
            A.swapAt(c, piv); B.swapAt(c, piv)
            let d = A[c][c]
            for j in 0..<4 { A[c][j] /= d }
            for j in 0..<3 { B[c][j] /= d }
            for r in 0..<4 where r != c {
                let f = A[r][c]
                if f == 0 { continue }
                for j in 0..<4 { A[r][j] -= f * A[c][j] }
                for j in 0..<3 { B[r][j] -= f * B[c][j] }
            }
        }
        return (0..<3).map { k in SIMD4(Float(B[0][k]), Float(B[1][k]), Float(B[2][k]), Float(B[3][k])) }
    }

    // MARK: metadatos del DNG

    struct DNGLevels {
        var black: [Float]
        var white: Float
        var neutral: [Float]?
    }

    static func dngLevels(_ dng: Data) -> DNGLevels? {
        guard let src = CGImageSourceCreateWithData(dng as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any],
              let d = props[kCGImagePropertyDNGDictionary as String] as? [String: Any] else { return nil }
        func floats(_ v: Any?) -> [Float]? {
            if let a = v as? [NSNumber] { return a.map { $0.floatValue } }
            if let n = v as? NSNumber { return [n.floatValue] }
            return nil
        }
        guard let black = floats(d["BlackLevel"]), !black.isEmpty,
              let white = floats(d["WhiteLevel"])?.first else { return nil }
        let neutral = floats(d["AsShotNeutral"])
        return DNGLevels(black: black, white: white, neutral: neutral)
    }

    private static func bayerRange(_ b: BayerFrame) -> (UInt16, UInt16) {
        var mx: UInt16 = 0, mn: UInt16 = .max
        b.data.withUnsafeBytes { raw in
            let v = raw.bindMemory(to: UInt16.self)
            var i = 0
            while i < v.count { mx = max(mx, v[i]); mn = min(mn, v[i]); i += 997 }
        }
        return (mx, mn)
    }

    // MARK: geometría Bayer ↔ imagen de Apple

    struct Geometry {
        var r0: SIMD2<Int32>
        var r1: SIMD2<Int32>
        var center: SIMD2<Float>   // píxel del sensor que va al centro de la imagen
        var score: Float
    }

    /// Mide la orientación y el centro comparando miniaturas (1/8) del Bayer y de la
    /// decodificación de Apple: correlación normalizada en las 8 orientaciones posibles.
    static func findGeometry(bayer b: BayerFrame, black: [Float], white: Float, dng: Data, decoder: RawDecoder,
                             refW: Int, refH: Int) -> Geometry? {
        guard let thumb = decoder.lumaThumbnail(dng, scale: 0.125) else { return nil }
        let tw = b.width / 8, th = b.height / 8
        guard tw > 8, th > 8 else { return nil }
        let blk = black.first ?? 0
        var st = [Float](repeating: 0, count: tw * th)
        b.data.withUnsafeBytes { raw in
            let v = raw.bindMemory(to: UInt16.self)
            for y in 0..<th {
                for x in 0..<tw {
                    var s: Float = 0
                    for dy in 0..<8 { for dx in 0..<8 { s += Float(v[(y * 8 + dy) * b.width + x * 8 + dx]) } }
                    st[y * tw + x] = sqrt(max(s / 64 - blk, 0) / max(white - blk, 1))
                }
            }
        }
        let rw = thumb.width, rh = thumb.height
        let rv = thumb.values.map { sqrt(max($0, 0)) }
        let sx = Float(refW) / Float(rw), sy = Float(refH) / Float(rh)
        // Muestras de la miniatura de referencia (cada 2 px, sin el borde).
        var pts: [(Float, Float, Float)] = []
        var y = 2
        while y < rh - 2 {
            var x = 2
            while x < rw - 2 {
                pts.append(((Float(x) + 0.5) * sx - Float(refW) / 2, (Float(y) + 0.5) * sy - Float(refH) / 2, rv[y * rw + x]))
                x += 2
            }
            y += 2
        }
        let mr = pts.reduce(Float(0)) { $0 + $1.2 } / Float(pts.count)
        let vr = pts.reduce(Float(0)) { $0 + ($1.2 - mr) * ($1.2 - mr) }
        guard vr > 1e-6 else { return nil }

        func sample(_ px: Float, _ py: Float) -> Float? {
            let x = px / 8 - 0.5, y = py / 8 - 0.5
            guard x >= 0, y >= 0, x < Float(tw - 1), y < Float(th - 1) else { return nil }
            let x0 = Int(x), y0 = Int(y), fx = x - Float(x0), fy = y - Float(y0)
            let a = st[y0 * tw + x0] * (1 - fx) + st[y0 * tw + x0 + 1] * fx
            let c = st[(y0 + 1) * tw + x0] * (1 - fx) + st[(y0 + 1) * tw + x0 + 1] * fx
            return a * (1 - fy) + c * fy
        }
        func ncc(_ r0: SIMD2<Int32>, _ r1: SIMD2<Int32>, _ c: SIMD2<Float>) -> Float {
            var ss: [Float] = []
            ss.reserveCapacity(pts.count)
            var rs: [Float] = []
            rs.reserveCapacity(pts.count)
            for (vx, vy, r) in pts {
                let ux = Float(r0.x) * vx + Float(r1.x) * vy, uy = Float(r0.y) * vx + Float(r1.y) * vy
                guard let s = sample(c.x + ux, c.y + uy) else { continue }
                ss.append(s); rs.append(r)
            }
            guard ss.count > pts.count / 2 else { return -1 }
            let ms = ss.reduce(0, +) / Float(ss.count), m2 = rs.reduce(0, +) / Float(rs.count)
            var num: Float = 0, d1: Float = 0, d2: Float = 0
            for i in 0..<ss.count {
                let a = ss[i] - ms, bb = rs[i] - m2
                num += a * bb; d1 += a * a; d2 += bb * bb
            }
            return num / max(sqrt(d1 * d2), 1e-9)
        }

        let orients: [(SIMD2<Int32>, SIMD2<Int32>)] = [
            (SIMD2(1, 0), SIMD2(0, 1)), (SIMD2(-1, 0), SIMD2(0, -1)), (SIMD2(-1, 0), SIMD2(0, 1)), (SIMD2(1, 0), SIMD2(0, -1)),
            (SIMD2(0, -1), SIMD2(1, 0)), (SIMD2(0, 1), SIMD2(-1, 0)), (SIMD2(0, 1), SIMD2(1, 0)), (SIMD2(0, -1), SIMD2(-1, 0)),
        ]
        let sc = SIMD2<Float>(Float(b.width) / 2, Float(b.height) / 2)
        var best = Geometry(r0: orients[0].0, r1: orients[0].1, center: sc, score: -1)
        for (r0, r1) in orients {
            // Tamaño esperado: el de la imagen llevado a ejes del sensor.
            let swap = r0.x == 0
            let ew = Float(swap ? refH : refW), eh = Float(swap ? refW : refH)
            if abs(ew - Float(b.width)) > 0.08 * Float(b.width) || abs(eh - Float(b.height)) > 0.08 * Float(b.height) { continue }
            for dy in stride(from: -32, through: 32, by: 8) {
                for dx in stride(from: -32, through: 32, by: 8) {
                    let c = sc + SIMD2(Float(dx), Float(dy))
                    let s = ncc(r0, r1, c)
                    if s > best.score { best = Geometry(r0: r0, r1: r1, center: c, score: s) }
                }
            }
        }
        guard best.score > 0.7 else { return nil }
        // Refinado del centro: pasos de 2 px y parábola.
        for _ in 0..<2 {
            for axis in 0..<2 {
                var c = best.center
                let s0 = best.score
                c[axis] -= 2; let sm = ncc(best.r0, best.r1, c)
                c[axis] += 4; let sp = ncc(best.r0, best.r1, c)
                let den = sm - 2 * s0 + sp
                var off: Float = 0
                if sp > s0 && sp >= sm { off = 2 } else if sm > s0 { off = -2 }
                else if den < -1e-6 { off = max(-1, min(1, (sm - sp) / (2 * den))) * 2 }
                var nc = best.center
                nc[axis] += off
                let ns = ncc(best.r0, best.r1, nc)
                if ns >= s0 { best.center = nc; best.score = ns }
            }
        }
        return best
    }
}
