import CoreImage
import Foundation
import Metal
import Vision

/// Curvas raw de libgcam MGC 6.1 (raw_sat_curve_ = FUN_00cd796c y su inversa
/// FUN_00cd74f8). Son datos de Google: viajan en el pack local (`mgc_raw_sat.bin`,
/// 4096 uint16 directa + 4096 uint16 inversa), no en el repo.
struct MGCRawSat {
    let forward: [Float]
    let inverse: [Int32]

    static func load() -> MGCRawSat? {
        guard let url = GCamPack.url(for: .mgcRawSat),
              let d = try? Data(contentsOf: url), d.count == 8192 * 2 else { return nil }
        let v: [UInt16] = d.withUnsafeBytes { raw in
            (0..<8192).map { raw.load(fromByteOffset: $0 * 2, as: UInt16.self) }
        }
        return MGCRawSat(forward: v[0..<4096].map { Float($0) },
                         inverse: v[4096..<8192].map { Int32($0) })
    }

    /// Tabla T de dbbbb0 (4501 entradas), verificada contra la lib (Final.cs):
    /// extensión a 8192 con la pendiente del final, 256 nodos y reconstrucción en pasos de 32.
    func outputTable() -> [Float] {
        let inv = inverse
        var ext = [Int32](repeating: 0, count: 8192)
        let s = inv[4095] - inv[4064]
        for i in 0..<8192 {
            let i0 = min(i, 4095), d = max(i - 4095, 0)
            var f = min(Float(0.032258064) * Float(d) * Float(s) + 0.5, 65535)
            f = max(f, 0)
            ext[i] = Int32(Int16(truncatingIfNeeded: inv[i0] + Int32(Int16(truncatingIfNeeded: Int32(f)))))
        }
        var node = [Int32](repeating: 0, count: 256)
        var acc: UInt64 = 0
        for k in stride(from: 0, to: 256, by: 2) {
            node[k] = ext[Int(((acc >> 0x26) & 0x3fffffe) / 2)]
            node[k + 1] = ext[Int((((acc &+ 0x100f8f8f9f7f) >> 0x26) & 0x3fffffe) / 2)]
            acc &+= 0x201f1f1f3efe
        }
        return (0..<0x1195).map { i -> Float in
            let j = min(i >> 5, 0xff), j1 = min((i >> 5) + 1, 0xff)
            return Float(Int16(truncatingIfNeeded: node[j] + (((Int32(i & 31) * (node[j1] - node[j])) + 0x10) >> 5)))
        }
    }
}

/// Tono local de libgcam MGC 6.1 (RunHdrAndLcaRaw): pirámides de las exposiciones
/// sintéticas y sus pesos, fusión de arriba hacia abajo y ganancia por píxel con la
/// curva raw inversa. Cada kernel replica uno de la lib verificado en el emulador
/// (MAPA_PIPELINE.md §5.13–5.13.4).
final class MGCLtm {
    struct Params {
        var nexp: UInt32
        var usa: UInt32
        var vari: UInt32
        var lcf: Float
        var mapW: UInt32 = 0
        var mapH: UInt32 = 0
    }

    /// Cara como FaceInfo de GCam: centro normalizado (origen arriba-izq.) y tamaño =
    /// promedio de ancho y alto del recuadro dividido por el lado mayor de la imagen.
    struct Face {
        var x: Float
        var y: Float
        var size: Float
    }

    /// Caras de la imagen fusionada (lineal, exposición de la captura) con Vision, en el
    /// formato de FaceInfo (MetadataConverter.updateFaceInfo de MGC): centro y
    /// tamaño = ((ancho + alto) / 2) / lado mayor. Core Image ve las texturas Metal
    /// invertidas en vertical: se endereza para Vision y y queda con origen arriba.
    static func detectFaces(_ tex: MTLTexture, gain: Float, context: CIContext) -> [Face] {
        guard let lin = CGColorSpace(name: CGColorSpace.linearSRGB),
              let base = CIImage(mtlTexture: tex, options: [.colorSpace: lin]) else { return [] }
        let img = base.oriented(.downMirrored)
            .applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: log2(max(gain, 1))])
        let req = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(ciImage: img, options: [.ciContext: context])
        try? handler.perform([req])
        let W = Float(tex.width), H = Float(tex.height), mx = max(W, H)
        return (req.results ?? []).compactMap { o in
            let b = o.boundingBox
            let f = Face(x: Float(b.midX), y: 1 - Float(b.midY),
                         size: (Float(b.width) * W + Float(b.height) * H) / 2 / mx)
            // Mismo filtro de rango que MGC antes de pasarlas a la lib.
            guard (0...1).contains(f.x), (0...1).contains(f.y), (0...1).contains(f.size) else { return nil }
            return f
        }
    }

    /// lcf_lerp_map de FinishRaw (FUN_002b5648 + d89f04 + b74514), idéntico a la lib en el
    /// emulador (dif. 0 en 64×48 y 48×64, caras cortadas y superpuestas; MAPA §5.13.6).
    static func lcfMap(width w: Int, height h: Int, faces: [Face]) -> (map: [UInt8], w: Int, h: Int) {
        let mx = max(w, h)
        let W = max((mx / 2 + w * 64) / mx, 1), H = max((mx / 2 + h * 64) / mx, 1)
        var ch = [Float](repeating: 0, count: W * H)
        func cl(_ v: Float) -> Float { min(max(v, 0), 1) }
        for f in faces {
            let s = f.size * 1.6
            let sx: Float, sy: Float
            if H < W { sx = s; sy = s * Float(W) / Float(H) } else { sx = s * Float(H) / Float(W); sy = s }
            let X0 = cl(f.x - sx * 0.5) * Float(W), X1 = cl(f.x + sx * 0.5) * Float(W)
            let Y0 = cl(f.y - sy * 0.5) * Float(H), Y1 = cl(f.y + sy * 0.5) * Float(H)
            let cx0 = max(Int(X0), 0), cx1 = min(Int(X1), W - 1), cy0 = max(Int(Y0), 0), cy1 = min(Int(Y1), H - 1)
            guard cx0 <= cx1, cy0 <= cy1 else { continue }
            let hx = (X1 - X0) * 0.5, hy = (Y1 - Y0) * 0.5
            let r2 = max(hx * hx + hy * hy, 1), mx0 = (X0 + X1) * 0.5, my0 = (Y0 + Y1) * 0.5
            for y in cy0...cy1 {
                for x in cx0...cx1 {
                    let dx = Float(x) + 0.5 - mx0, dy = Float(y) + 0.5 - my0
                    let m = 1 - min(max((dx * dx + dy * dy) / r2, 0), 1)
                    ch[y * W + x] = max(ch[y * W + x], m)
                }
            }
        }
        let map = ch.map { v -> UInt8 in
            let f = (1 - v) * 255
            let q = f <= 0 ? -Int(0.5 - f) : Int(f + 0.5)
            return UInt8(min(max(q, 0), 255))
        }
        return (map, W, H)
    }

    private let metal: MetalContext
    private var tableCache: (inv: [Int32], buffer: MTLBuffer)?

    init(metal: MetalContext) {
        self.metal = metal
    }

    /// Flags por nivel según el lado mayor (constantes ed7f18..ed7f24 de la lib).
    static func flags(maxSide: Int) -> (usa: Bool, vari: Bool) {
        let r = 1 / Float(maxSide)
        return (r >= 7.4110675e-4 && r <= 0.011857708, r >= 0.0014822135 && r <= 0.094861664)
    }

    /// Niveles con Laplaciano: ⌊máx(log2(lado menor / 4,9), 1)⌋.
    static func levelCount(width: Int, height: Int) -> Int {
        let f = max(log2(Float(min(width, height)) / 4.9), 1)
        return Int(f)
    }

    /// `lcf`: valor del lcf_lerp_map (255 = foto sin caras, como arma FinishRaw).
    @discardableResult
    func apply(source: MTLTexture, destination: MTLTexture, curves: MGCTone.Curves, raw: MGCRawSat,
               lcf: Float = 255, faces: [Face] = [], linear: Bool = false,
               commandBuffer cb: MTLCommandBuffer) throws -> String {
        let nexp = min(curves.tones.count, 3)
        // Nodos: tonos 0..2 y pesos 0..1, 64 por curva (nodo j = curva[mín(65j, 4095)]).
        var nodes = [Float](repeating: 0, count: 5 * 64)
        for j in 0..<64 {
            let i = min(65 * j, 4095)
            for k in 0..<nexp { nodes[k * 64 + j] = Float(curves.tones[k][i]) }
            for k in 0..<max(nexp - 1, 0) { nodes[(3 + k) * 64 + j] = Float(curves.weights[k][i]) }
        }
        guard let nodeBuf = metal.device.makeBuffer(bytes: nodes, length: nodes.count * 4, options: .storageModeShared),
              let fwdBuf = metal.device.makeBuffer(bytes: raw.forward, length: raw.forward.count * 4,
                                                   options: .storageModeShared) else {
            throw PipelineError.allocation("tablas MGC")
        }
        // Mapa lcf: con caras, el de FinishRaw; sin caras, 255 constante (mapW = 0).
        let lm = faces.isEmpty ? nil : Self.lcfMap(width: source.width, height: source.height, faces: faces)
        let mapBytes = lm?.map ?? [255]
        guard let mapBuf = metal.device.makeBuffer(bytes: mapBytes, length: mapBytes.count, options: .storageModeShared) else {
            throw PipelineError.allocation("mapa lcf")
        }
        let tBuf: MTLBuffer
        if let c = tableCache, c.inv == raw.inverse {
            tBuf = c.buffer
        } else {
            let t = raw.outputTable()
            guard let b = metal.device.makeBuffer(bytes: t, length: t.count * 4, options: .storageModeShared) else {
                throw PipelineError.allocation("tabla T MGC")
            }
            tableCache = (raw.inverse, b)
            tBuf = b
        }

        let w0 = source.width, h0 = source.height
        let levels = Self.levelCount(width: w0, height: h0)
        // Tamaños de los niveles 1..levels (⌈W/2^l⌉).
        var sizes: [(Int, Int)] = []
        var w = w0, h = h0
        for _ in 0..<levels {
            w = (w + 1) / 2
            h = (h + 1) / 2
            sizes.append((w, h))
        }
        let gt = try sizes.map { try metal.makeTexture(.rgba16Float, width: $0.0, height: $0.1) }
        let gw = try sizes.map { try metal.makeTexture(.rgba16Float, width: $0.0, height: $0.1) }
        let c = try sizes.map { try metal.makeTexture(.r32Float, width: $0.0, height: $0.1) }

        func params(level: Int) -> Params {
            let side = level == 0 ? max(w0, h0) : max(sizes[level - 1].0, sizes[level - 1].1)
            let f = Self.flags(maxSide: side)
            return Params(nexp: UInt32(nexp), usa: f.usa ? 1 : 0, vari: f.vari ? 1 : 0, lcf: lcf,
                          mapW: UInt32(lm?.w ?? 0), mapH: UInt32(lm?.h ?? 0))
        }

        guard let enc = cb.makeComputeCommandEncoder() else { throw PipelineError.allocation("encoder") }
        var p0 = params(level: 0)
        enc.setTexture(source, index: 0)
        enc.setTexture(gt[0], index: 1)
        enc.setTexture(gw[0], index: 2)
        enc.setBytes(&p0, length: MemoryLayout<Params>.stride, index: 0)
        enc.setBuffer(nodeBuf, offset: 0, index: 1)
        metal.dispatch(enc, "mgc_down0", width: sizes[0].0, height: sizes[0].1)

        for i in 1..<levels {
            for pyr in [gt, gw] {
                enc.setTexture(pyr[i - 1], index: 0)
                enc.setTexture(pyr[i], index: 1)
                metal.dispatch(enc, "mgc_down", width: sizes[i].0, height: sizes[i].1)
            }
        }

        let top = levels - 1
        enc.setTexture(gt[top], index: 0)
        enc.setTexture(gw[top], index: 1)
        enc.setTexture(c[top], index: 2)
        metal.dispatch(enc, "mgc_top", width: sizes[top].0, height: sizes[top].1)

        var flagsLog: [String] = []
        // Niveles l = top−1 … 1 (índice de textura l−1): C_l desde T_l, W_l, T_l+1 y C_l+1.
        for l in stride(from: levels - 1, through: 1, by: -1) {
            var p = params(level: l)
            flagsLog.append("\(l)\(p.usa != 0 ? "c" : "")\(p.vari != 0 ? "v" : "")")
            enc.setTexture(gt[l - 1], index: 0)
            enc.setTexture(gw[l - 1], index: 1)
            enc.setTexture(gt[l], index: 2)
            enc.setTexture(c[l], index: 3)
            enc.setTexture(c[l - 1], index: 4)
            enc.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
            enc.setBuffer(mapBuf, offset: 0, index: 4)
            metal.dispatch(enc, "mgc_level", width: sizes[l - 1].0, height: sizes[l - 1].1)
        }

        enc.setTexture(source, index: 0)
        enc.setTexture(gt[0], index: 1)
        enc.setTexture(c[0], index: 2)
        enc.setTexture(destination, index: 3)
        enc.setBytes(&p0, length: MemoryLayout<Params>.stride, index: 0)
        enc.setBuffer(nodeBuf, offset: 0, index: 1)
        enc.setBuffer(tBuf, offset: 0, index: 2)
        enc.setBuffer(fwdBuf, offset: 0, index: 3)
        enc.setBuffer(mapBuf, offset: 0, index: 4)
        // linear: salida 0..4095 entera (rgba16Uint) para el acabado MGCFinish.
        metal.dispatch(enc, linear ? "mgc_final_lin" : "mgc_final", width: destination.width, height: destination.height)
        enc.endEncoding()
        let lcfInfo = lm.map { "caras \(faces.count) mapa \($0.w)x\($0.h)" } ?? "lcf \(Int(lcf))"
        return "niveles \(levels) [\(flagsLog.reversed().joined(separator: " "))] " + lcfInfo
    }
}
