import Foundation
import Metal

/// Etapas 1-2 de FinishRawHalide de libgcam MGC 6.1 (c864e8 + c88654): RGB → yuv de 15 bits,
/// pirámide de denoise bilateral de 3 niveles y vuelta a RGB de 12 bits.
/// Verificado contra la lib emulada (MAPA_PIPELINE.md §5.17, §5.19; Etapa2E.cs, Ruido2.cs).
/// La entrada de iCam ya trae balance y CCM de Apple: ganancias y CCM de la lib en identidad.
final class MGCDenoise {
    struct Params {
        var w: Int32, h: Int32
        var k: (Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32,
                Int32, Int32, Int32, Int32, Int32, Int32, Int32)
    }

    /// Fuerzas por SNR del tuning de walleye (Tuning F+0x08): luma (3 niveles), croma (2), revert (3).
    static let table: [(snr: Float, luma: [Float], chroma: [Float], revert: [Float])] = [
        (6, [2.8, 1.8, 1.2], [5, 5], [0.2, 0.1, 0]),
        (16, [2.4, 1.5, 0.7], [5, 5], [0.2, 0.1, 0]),
        (36, [1.4, 0.6, 0.5], [5, 5], [0.25, 0, 0]),
    ]

    private let metal: MetalContext
    init(metal: MetalContext) { self.metal = metal }

    static func lerp(_ snr: Float) -> (luma: [Float], chroma: [Float], revert: [Float]) {
        let t = table
        if snr <= t[0].snr { return (t[0].luma, t[0].chroma, t[0].revert) }
        if snr >= t[t.count - 1].snr { let l = t[t.count - 1]; return (l.luma, l.chroma, l.revert) }
        for i in 1..<t.count where snr <= t[i].snr {
            let a = t[i - 1], b = t[i], f = (snr - a.snr) / (b.snr - a.snr)
            func m(_ x: [Float], _ y: [Float]) -> [Float] { zip(x, y).map { $0 + f * ($1 - $0) } }
            return (m(a.luma, b.luma), m(a.chroma, b.chroma), m(a.revert, b.revert))
        }
        return (t[0].luma, t[0].chroma, t[0].revert)
    }

    /// Port exacto de Ruido2.Calc (c7d044): A0 B0 cu cv rev0 rev1 rev2 Ac1 Bc1 AL1 BL1 Ac2 Bc2 AL2 BL2.
    static func constants(g: [Float], shot: [Float], read: [Float],
                          luma: [Float], chroma: [Float], revert: [Float]) -> [Int32] {
        let M: [Float] = [1.701112, -6.298888, 1.701112, 5.72135, 5.72135, 5.72135, 0.5775384, 0.5775384, -7.4224615]
        let N: [Float] = [0.125, 0.125, 0.125, -0.125, 0.037165876, 0, 0, 0.012618, -0.125]
        func Q(_ x: Float) -> Int32 { Int32(min(max(x, 0), 32767)) }
        func QI(_ x: Float, _ lim: Float) -> Int32 { lim <= x ? Int32.max : Int32(max(x, 0)) }
        func sq(_ x: Float) -> Float { x * x }
        let a19 = sq(M[3] * g[1]), a23 = sq(M[4] * g[1]), a38 = sq(M[6] * g[2]), a42 = sq(M[7] * g[2])
        let a06 = sq(M[0] * g[0]), a11 = sq(M[1] * g[0])
        let f430 = g[1] * M[5] * g[1] * M[5], f479 = g[0] * M[2] * g[0] * M[2], f405 = g[2] * M[8] * g[2] * M[8]
        let f443 = N[1] * (1 / g[1]), f418 = N[0] * (1 / g[0]), f483 = N[2] * (1 / g[2])
        let K0 = a19 * shot[1] * f443 + a06 * shot[0] * f418 + a38 * shot[2] * f483
        let l0 = sq(luma[0])
        let A0 = Q(l0 * 512 * K0 + 0.5)
        let V0 = read[1] * a19 + read[0] * a06 + read[2] * a38
        let t = l0 * V0
        let B0 = QI(t + t + 0.5, 1.0737418e9)
        let V1 = max(read[1] * a23 + read[0] * a11 + read[2] * a42, 1e-6)
        let cu = Int32(max(min((V0 / V1).squareRoot() * 256, 32767), 0))
        let V2 = max(read[1] * f430 + f479 * read[0] + f405 * read[2], 1e-6)
        let cv = Int32(max(min((V0 / V2).squareRoot() * 256, 32767), 0))
        let rv = revert.map { Int32(max(min($0 * 65535, 32767), 0)) }
        let c1 = sq(chroma[0]), l1 = sq(luma[1]), c2 = sq(chroma[1]), l2 = sq(luma[2])
        let Ac1 = Q(c1 * 36 * K0 + 0.5), Bc1 = QI(V0 * c1 * 0.140625 + 0.5, 1.5270995e10)
        let AL1 = Q(l1 * 72 * K0 + 0.5), BL1 = QI(V0 * l1 * 0.28125 + 0.5, 7.6354975e9)
        let Bc2 = QI(0.01977539 * (V0 * c2) + 0.5, 1.0859374e11), Ac2 = Q(5.0625 * K0 * c2 + 0.5)
        let AL2 = Q(10.125 * K0 * l2 + 0.5), BL2 = QI(0.03955078 * (V0 * l2) + 0.5, 5.429687e10)
        return [A0, B0, cu, cv, rv[0], rv[1], rv[2], Ac1, Bc1, AL1, BL1, Ac2, Bc2, AL2, BL2]
    }

    /// source: RGB lineal 0..1 (con balance y CCM) → destination: RGB lineal 0..1 sin ruido.
    /// shot/read: modelo de ruido de la imagen fusionada (varianza = shot·x + read, x en 0..1).
    func apply(source: MTLTexture, destination: MTLTexture, shot: Float, read: Float, snr: Float,
               commandBuffer cb: MTLCommandBuffer) throws -> String {
        let w = destination.width, h = destination.height
        let s = MGCDenoise.lerp(snr)
        let k = MGCDenoise.constants(g: [4095, 4095, 4095], shot: [shot, shot, shot], read: [read, read, read],
                                     luma: s.luma, chroma: s.chroma, revert: s.revert)
        var p = Params(w: Int32(w), h: Int32(h),
                       k: (k[0], k[1], k[2], k[3], k[4], k[5], k[6], k[7], k[8], k[9], k[10], k[11], k[12], k[13], k[14]))
        let w1 = (w + 1) / 2, h1 = (h + 1) / 2, w2 = (w1 + 1) / 2, h2 = (h1 + 1) / 2
        let F = try metal.makeTexture(.rgba16Sint, width: w + 96, height: h + 96)
        let L0 = try metal.makeTexture(.r16Sint, width: w + 96, height: h + 96)
        let Dm = try metal.makeTexture(.rgba16Sint, width: w1 + 48, height: h1 + 48)
        let S1 = try metal.makeTexture(.rgba16Sint, width: w1 + 48, height: h1 + 48)
        let N1 = try metal.makeTexture(.rgba16Sint, width: w1 + 48, height: h1 + 48)
        let D2 = try metal.makeTexture(.rgba16Sint, width: w2 + 24, height: h2 + 24)
        let F2 = try metal.makeTexture(.rgba16Sint, width: w2 + 24, height: h2 + 24)
        guard let enc = cb.makeComputeCommandEncoder() else { throw PipelineError.allocation("encoder MGC denoise") }
        let ps = MemoryLayout<Params>.stride

        enc.setTexture(source, index: 0); enc.setTexture(F, index: 1)
        enc.setBytes(&p, length: ps, index: 0)
        metal.dispatch(enc, "md_yuv", width: F.width, height: F.height)

        enc.setTexture(F, index: 0); enc.setTexture(L0, index: 1)
        enc.setBytes(&p, length: ps, index: 0)
        metal.dispatch(enc, "md_blf0", width: F.width, height: F.height)

        enc.setTexture(L0, index: 0); enc.setTexture(F, index: 1); enc.setTexture(Dm, index: 2)
        metal.dispatch(enc, "md_down", width: Dm.width, height: Dm.height)

        var n1: Int32 = 1
        enc.setTexture(Dm, index: 0); enc.setTexture(S1, index: 1)
        enc.setBytes(&p, length: ps, index: 0); enc.setBytes(&n1, length: 4, index: 1)
        metal.dispatch(enc, "md_blf", width: S1.width, height: S1.height)

        enc.setTexture(S1, index: 0); enc.setTexture(S1, index: 1); enc.setTexture(D2, index: 2)
        metal.dispatch(enc, "md_down", width: D2.width, height: D2.height)

        var n2: Int32 = 2
        enc.setTexture(D2, index: 0); enc.setTexture(F2, index: 1)
        enc.setBytes(&p, length: ps, index: 0); enc.setBytes(&n2, length: 4, index: 1)
        metal.dispatch(enc, "md_blf", width: F2.width, height: F2.height)

        enc.setTexture(S1, index: 0); enc.setTexture(F2, index: 1); enc.setTexture(D2, index: 2); enc.setTexture(N1, index: 3)
        metal.dispatch(enc, "md_n1", width: N1.width, height: N1.height)

        enc.setTexture(L0, index: 0); enc.setTexture(N1, index: 1); enc.setTexture(Dm, index: 2); enc.setTexture(destination, index: 3)
        enc.setBytes(&p, length: ps, index: 0)
        metal.dispatch(enc, "md_final", width: w, height: h)
        enc.endEncoding()
        return "MGC denoise: snr \(String(format: "%.1f", snr)) k " + k.map(String.init).joined(separator: " ")
    }
}
