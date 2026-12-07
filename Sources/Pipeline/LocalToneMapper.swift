import Metal

struct FusionParams {
    var gain: Float
    var ev0: Float
    var ev1: Float
    var ev2: Float
    var sigma: Float
    var saturation: Float
    var blackLevel: Float
    var contrast: Float
    var useLUT: UInt32 = 0
}

struct FusionLevelParams {
    var isTop: UInt32
}

/// Tono local estilo hdr_raw.cc de GCam: exposiciones sintéticas fusionadas con
/// pirámides laplacianas. El nivel 0 no se guarda (se recalcula en `fusion_apply`),
/// así que la memoria extra es ~1/3 de una imagen rgba16 en cada pirámide.
final class LocalToneMapper {
    private let metal: MetalContext

    init(metal: MetalContext) {
        self.metal = metal
    }

    private lazy var dummy: MTLBuffer? = metal.device.makeBuffer(length: 16, options: .storageModeShared)

    /// `mgc`: tabla de MGCTone.makeBuffer. Con ella, las exposiciones sintéticas y sus
    /// pesos son los de libgcam y no se agregan la curva S ni el negro propios.
    func apply(source: MTLTexture, destination: MTLTexture, gain: Float, style: ToneStyle,
               mgc: MTLBuffer? = nil, commandBuffer cb: MTLCommandBuffer) throws {
        var p = FusionParams(gain: gain, ev0: style.ev.0, ev1: style.ev.1, ev2: style.ev.2,
                             sigma: style.sigma, saturation: style.saturation,
                             blackLevel: style.blackLevel, contrast: style.contrast)
        if mgc != nil {
            p.useLUT = 1
            p.contrast = 0
            p.blackLevel = 0
            p.saturation = 1
        }
        let lut = mgc ?? dummy

        // Niveles 1..n hasta que el lado menor quede en ~8 px.
        var sizes: [(Int, Int)] = []
        var w = (source.width + 1) / 2, h = (source.height + 1) / 2
        while true {
            sizes.append((w, h))
            if min(w, h) <= 8 || sizes.count >= 10 { break }
            w = (w + 1) / 2
            h = (h + 1) / 2
        }
        let e = try sizes.map { try metal.makeTexture(.rgba16Float, width: $0.0, height: $0.1) }
        let wt = try sizes.map { try metal.makeTexture(.rgba16Float, width: $0.0, height: $0.1) }
        let c = try sizes.map { try metal.makeTexture(.r16Float,width: $0.0, height: $0.1) }

        guard let enc = cb.makeComputeCommandEncoder() else { throw PipelineError.allocation("encoder") }
        enc.setTexture(source, index: 0)
        enc.setTexture(e[0], index: 1)
        enc.setTexture(wt[0], index: 2)
        enc.setBytes(&p, length: MemoryLayout<FusionParams>.stride, index: 0)
        enc.setBuffer(lut, offset: 0, index: 1)
        metal.dispatch(enc, "fusion_down0", width: sizes[0].0, height: sizes[0].1)

        for i in 1..<sizes.count {
            for pyr in [e, wt] {
                enc.setTexture(pyr[i - 1], index: 0)
                enc.setTexture(pyr[i], index: 1)
                metal.dispatch(enc, "pyr_down", width: sizes[i].0, height: sizes[i].1)
            }
        }

        let top = sizes.count - 1
        for i in stride(from: top, through: 0, by: -1) {
            var lp = FusionLevelParams(isTop: i == top ? 1 : 0)
            let up = min(i + 1, top)
            enc.setTexture(e[i], index: 0)
            enc.setTexture(wt[i], index: 1)
            enc.setTexture(e[up], index: 2)
            // En el tope no se lee cUp: se enlaza otra textura para no leer y escribir la misma.
            enc.setTexture(i == top ? wt[top] : c[up], index: 3)
            enc.setTexture(c[i], index: 4)
            enc.setBytes(&lp, length: MemoryLayout<FusionLevelParams>.stride, index: 0)
            metal.dispatch(enc, "fusion_level", width: sizes[i].0, height: sizes[i].1)
        }

        enc.setTexture(source, index: 0)
        enc.setTexture(e[0], index: 1)
        enc.setTexture(c[0], index: 2)
        enc.setTexture(destination, index: 3)
        enc.setBytes(&p, length: MemoryLayout<FusionParams>.stride, index: 0)
        enc.setBuffer(lut, offset: 0, index: 1)
        metal.dispatch(enc, "fusion_apply", width: destination.width, height: destination.height)
        enc.endEncoding()
    }
}
