import Metal

struct AlignParams {
    var tileSize: UInt32
    var radius: Int32
    var gridW: UInt32
    var gridH: UInt32
    var prevGridW: UInt32
    var prevGridH: UInt32
    var scale: UInt32
    var useL2: UInt32
    var hasPrev: UInt32
}

/// Pirámide de luma (sqrt) a media resolución y 3 niveles más gruesos.
/// Factores entre niveles: 2, 4, 4 (como el alineado del paper HDR+).
struct LumaPyramid {
    static let factors: [Int] = [2, 4, 4]
    let levels: [MTLTexture]   // levels[0] = el más fino (media resolución)
}

final class Aligner {
    private let metal: MetalContext
    private let tileSize: Int
    private let radius: Int
    private let dummy: MTLBuffer

    init(metal: MetalContext, tileSize: Int, radius: Int) throws {
        self.metal = metal
        self.tileSize = tileSize
        self.radius = radius
        dummy = try metal.makeBuffer(length: 16, label: "dummy offsets")
    }

    /// `pool`: con él, los niveles salen del reciclador del disparo (devolverlos con
    /// `pool.recycle(pyr.levels)` cuando la GPU terminó).
    func buildPyramid(from rgb: MTLTexture, commandBuffer cb: MTLCommandBuffer,
                      pool: TexturePool? = nil) throws -> LumaPyramid {
        func tex(_ w: Int, _ h: Int) throws -> MTLTexture {
            try pool?.take(.r32Float, width: w, height: h) ?? metal.makeTexture(.r32Float, width: w, height: h)
        }
        var levels: [MTLTexture] = []
        let w0 = (rgb.width + 1) / 2, h0 = (rgb.height + 1) / 2
        let l0 = try tex(w0, h0)
        guard let enc = cb.makeComputeCommandEncoder() else { throw PipelineError.allocation("encoder") }
        enc.setTexture(rgb, index: 0)
        enc.setTexture(l0, index: 1)
        metal.dispatch(enc, "luma_half", width: w0, height: h0)
        levels.append(l0)

        var prev = l0
        for f in LumaPyramid.factors {
            let w = max(1, (prev.width + f - 1) / f), h = max(1, (prev.height + f - 1) / f)
            let lv = try tex(w, h)
            var factor = UInt32(f)
            enc.setTexture(prev, index: 0)
            enc.setTexture(lv, index: 1)
            enc.setBytes(&factor, length: MemoryLayout<UInt32>.stride, index: 0)
            metal.dispatch(enc, "downsample_box", width: w, height: h)
            levels.append(lv)
            prev = lv
        }
        enc.endEncoding()
        return LumaPyramid(levels: levels)
    }

    /// Devuelve los desplazamientos por tile del nivel fino (en píxeles de media resolución)
    /// y el tamaño de la grilla.
    func align(reference ref: LumaPyramid, alternate alt: LumaPyramid,
               commandBuffer cb: MTLCommandBuffer) throws -> (offsets: MTLBuffer, gridW: Int, gridH: Int) {
        var prevBuf: MTLBuffer?
        var prevW = 1, prevH = 1
        var result: (MTLBuffer, Int, Int)?

        guard let enc = cb.makeComputeCommandEncoder() else { throw PipelineError.allocation("encoder") }
        for level in stride(from: ref.levels.count - 1, through: 0, by: -1) {
            let r = ref.levels[level], a = alt.levels[level]
            let gw = max(1, (r.width + tileSize - 1) / tileSize)
            let gh = max(1, (r.height + tileSize - 1) / tileSize)
            let out = try metal.makeBuffer(length: gw * gh * MemoryLayout<SIMD2<Int32>>.stride,
                                           label: "offsets L\(level)")
            // El factor entre este nivel y el anterior (más grueso).
            let scale = level < LumaPyramid.factors.count ? LumaPyramid.factors[level] : 1
            var p = AlignParams(tileSize: UInt32(tileSize),
                                radius: Int32(radius),
                                gridW: UInt32(gw), gridH: UInt32(gh),
                                prevGridW: UInt32(prevW), prevGridH: UInt32(prevH),
                                scale: UInt32(scale),
                                useL2: level == 0 ? 0 : 1,
                                hasPrev: prevBuf == nil ? 0 : 1)
            enc.setTexture(r, index: 0)
            enc.setTexture(a, index: 1)
            enc.setBuffer(prevBuf ?? dummy, offset: 0, index: 0)
            enc.setBuffer(out, offset: 0, index: 1)
            enc.setBytes(&p, length: MemoryLayout<AlignParams>.stride, index: 2)
            metal.dispatch(enc, "align_tiles", width: gw, height: gh)
            // Metal serializa los dispatch del mismo encoder que tocan el mismo buffer
            // (el modo por defecto es "serial"), así que el nivel siguiente ve este resultado.
            prevBuf = out
            prevW = gw
            prevH = gh
            result = (out, gw, gh)
        }
        enc.endEncoding()
        guard let r = result else { throw PipelineError.allocation("offsets") }
        return (r.0, r.1, r.2)
    }
}
