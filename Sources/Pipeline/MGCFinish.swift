import Foundation
import Metal

/// Acabado final de libgcam MGC 6.1 (FinishRawHalide, closure c8f684) sobre la salida
/// lineal del LTM: dehaze por histograma, curva raw, nitidez de 3 bandas, corrección de
/// aberración cromática, chroma_lut por defecto, saturación por luminosidad y dither a 8 bits.
/// Verificado contra la lib emulada (MAPA_PIPELINE.md §5.18.z y §5.18.t; Etapa3.cs, Tablas34.cs).
/// La tabla de dither es dato de Google: viaja en el pack local (`mgc_dither.bin`).
final class MGCFinish {
    struct Params {
        var w: Int32, h: Int32, dw: Int32, dh: Int32
        var band: (Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32,
                   Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32,
                   Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32)
        var caK: Int32, caMult: Int32, caThr: Int32
        var satHi: Int32, satLo: Int32
    }

    /// Ajustes del acabado (tuning de walleye = Pixel 2, el que usa MGC RN8P por defecto).
    struct Settings {
        /// Nitidez por SNR (Tuning+0x140+0x48): {snr, [banda][punto](x, y)}.
        var sharpen: [(snr: Float, bands: [[Float]])] = [
            (4, [[0, 0, 0.006, 0.0075, 0.02, 0.05, 1.02, 1.05],
                 [0, 0, 0.0048, 0.00432, 0.02, 0.036, 1.02, 1.036],
                 [0, 0, 0.002, 0.0012, 0.02, 0.024, 1.02, 1.024]]),
            (12, [[0, 0, 0.002, 0.0039, 0.02, 0.078, 1.02, 1.078],
                  [0, 0, 0.0016, 0.00152, 0.02, 0.038, 1.02, 1.038],
                  [0, 0, 0.001, 0.00065, 0.02, 0.026, 1.02, 1.026]]),
            (36, [[0, 0, 0.0004, 0.00096, 0.02, 0.096, 1.02, 1.096],
                  [0, 0, 0.00032, 0.000336, 0.02, 0.042, 1.02, 1.042],
                  [0, 0, 0.0002, 0.00014, 0.02, 0.028, 1.02, 1.028]]),
        ]
        var caLuma: Float = 0.33, caChroma: Float = 0.35, caSuppression: Float = 4
        var highlightSaturation: Float = 1.0, shadowSaturation: Float = 1.67
    }

    private let metal: MetalContext
    private let dither: MTLBuffer

    init?(metal: MetalContext) {
        guard let url = GCamPack.url(for: .mgcDither), let d = try? Data(contentsOf: url), d.count == 2048,
              let buf = d.withUnsafeBytes({ metal.device.makeBuffer(bytes: $0.baseAddress!, length: 2048, options: .storageModeShared) })
        else { return nil }
        self.metal = metal
        dither = buf
    }

    // MARK: - Tablas (port de c7d044, Tablas34.cs)

    /// Curva por SNR interpolada linealmente → bandas (umbrales, pendientes Q8, offsets) en 0..4095.
    static func bands(_ s: Settings, snr: Float) -> [[Int32]] {
        let t = s.sharpen
        var b = t[0].bands
        if snr >= t[t.count - 1].snr {
            b = t[t.count - 1].bands
        } else if snr > t[0].snr {
            for i in 1..<t.count where snr <= t[i].snr {
                let f = (snr - t[i - 1].snr) / (t[i].snr - t[i - 1].snr)
                b = (0..<3).map { k in (0..<8).map { t[i - 1].bands[k][$0] + f * (t[i].bands[k][$0] - t[i - 1].bands[k][$0]) } }
                break
            }
        }
        return b.map { c in
            let X = (0..<4).map { Int32((c[2 * $0] * 4095).rounded()) }
            let Y = (0..<4).map { Int32((c[2 * $0 + 1] * 4095).rounded()) }
            var o: [Int32] = [X[1], X[2]]
            var pend: [Int32] = []
            for k in 0..<3 {
                pend.append(Int32((Float(Y[k + 1] - Y[k]) / Float(max(X[k + 1] - X[k], 1)) * 256).rounded()))
            }
            o += pend
            for k in 0..<3 { o.append(Int32((Float(Y[k]) - Float(pend[k]) * Float(X[k]) / 256).rounded())) }
            return o
        }
    }

    /// LUT de dehaze (11524 Q14, índice 10923 + media): negro por percentil 0,1 % del histograma.
    static func dehaze(hist: [UInt32], normalizedMaxExposure nme: Float) -> [Int16] {
        var c = [Int](repeating: 0, count: 256)
        var acc = 0
        for k in 0..<256 { acc += Int(hist[k]); c[k] = acc }
        var b = 0
        for k in 1..<256 where c[k] <= Int(Float(c[255]) * 0.001) { b = k }
        let u = max(0, min(288, Int((Int64(2 * b + 1) * 0x55555556) >> 32)))
        let s = max(0, min(1, -0.4272727 + 0.00018181818 * nme))
        let B = Float(u) + s * 10
        let a = 600 / (8649 + 186 * (527 - B)), a2 = a * 8649
        var g = [Int32](repeating: 0, count: 512)
        for i in 0..<512 {
            let m = i * 4095 / 511, x = Float(m)
            var lin = a2 + (x - B - 73) * ((600 - a2) / (527 - B))
            if m > 599 { lin = x }
            var q = a * (x - B + 20) * (x - B + 20)
            if B + 73 <= x { q = lin }
            let f: Float = B - 20 <= x ? q : 0
            g[i] = Int32(max(-32768, min(32767, (f / Float(max(m, 1)) * 16384).rounded(.toNearestOrEven))))
        }
        return (0..<11524).map { j in
            let v = Int32(Int16(truncatingIfNeeded: j - 0x2aab))
            let idx = v >> 3, lo = Int(max(0, min(511, idx))), hi = Int(max(0, min(511, idx + 1)))
            return Int16(truncatingIfNeeded: g[lo] + (((v & 7) * (g[hi] - g[lo]) + 4) >> 3))
        }
    }

    /// Curva 808 (índice 0x8000 + v): raw_sat_curve_ muestreada en 256 nodos e interpolada en pasos de 16.
    static func curve(rawForward f: [Float]) -> [Int16] {
        var T = [Int32](repeating: 0, count: 256)
        for p in 0..<128 {
            let u = UInt64(p) &* 0x100f0f0f1efe
            T[2 * p] = Int32(f[Int((u >> 38) & 0x3fffffe) / 2])
            T[2 * p + 1] = Int32(f[Int(((u &+ 0x80787878f7f) >> 38) & 0x3fffffe) / 2])
        }
        return (0..<0x9000).map { i in
            let v = Int32(i - 0x8000), idx = v >> 4
            let lo = Int(max(0, min(255, idx))), hi = Int(max(0, min(255, idx + 1)))
            return Int16(truncatingIfNeeded: T[lo] + (((v & 15) * (T[hi] - T[lo]) + 8) >> 4))
        }
    }

    // MARK: - Ejecución

    /// `source`: salida lineal del LTM (rgba16Uint, 0..4095), ya encodada en `cb` (que aquí se envía).
    /// Devuelve un command buffer nuevo, sin enviar, con el acabado escrito en `destination`.
    func apply(source: MTLTexture, destination: MTLTexture, raw: MGCRawSat, snr: Float,
               normalizedMaxExposure nme: Float, settings s: Settings = Settings(),
               commandBuffer cb: MTLCommandBuffer) throws -> (MTLCommandBuffer, String) {
        let w = source.width, h = source.height
        let histBuf = try metal.makeSharedBuffer(length: 256 * 4, label: "hist MGC")
        memset(histBuf.contents(), 0, 256 * 4)
        guard let e0 = cb.makeComputeCommandEncoder() else { throw PipelineError.allocation("encoder") }
        e0.setTexture(source, index: 0)
        e0.setBuffer(histBuf, offset: 0, index: 0)
        if w >= 4 && h >= 4 { metal.dispatch(e0, "mf_hist", width: w / 4, height: h / 4) }
        e0.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        let hp = histBuf.contents().bindMemory(to: UInt32.self, capacity: 256)
        let hist = (0..<256).map { hp[$0] }

        let dh = Self.dehaze(hist: hist, normalizedMaxExposure: nme)
        let cv = Self.curve(rawForward: raw.forward)
        let bd = Self.bands(s, snr: snr).flatMap { $0 }
        guard let dhBuf = metal.device.makeBuffer(bytes: dh, length: dh.count * 2, options: .storageModeShared),
              let cvBuf = metal.device.makeBuffer(bytes: cv, length: cv.count * 2, options: .storageModeShared),
              let next = metal.queue.makeCommandBuffer(),
              let enc = next.makeComputeCommandEncoder() else { throw PipelineError.allocation("tablas acabado MGC") }

        let dw = (w + 1) / 2, dhh = (h + 1) / 2
        var p = Params(w: Int32(w), h: Int32(h), dw: Int32(dw), dh: Int32(dhh),
                       band: (bd[0], bd[1], bd[2], bd[3], bd[4], bd[5], bd[6], bd[7],
                              bd[8], bd[9], bd[10], bd[11], bd[12], bd[13], bd[14], bd[15],
                              bd[16], bd[17], bd[18], bd[19], bd[20], bd[21], bd[22], bd[23]),
                       caK: Int32((s.caLuma * 4095).rounded()), caMult: Int32((s.caSuppression * 16).rounded()),
                       caThr: Int32((s.caChroma * 4095).rounded()),
                       satHi: Int32((s.highlightSaturation * 4096).rounded()),
                       satLo: Int32((s.shadowSaturation * 4096).rounded()))
        let ew = w + 16, eh = h + 16
        let E = try metal.makeTexture(.rgba16Sint, width: ew, height: eh)
        let tmp = try metal.makeTexture(.r16Sint, width: ew, height: eh)
        let L = try (0..<3).map { _ in try metal.makeTexture(.r16Sint, width: ew, height: eh) }
        let D = try metal.makeTexture(.rgba16Sint, width: dw + 8, height: dhh + 8)
        let C = try metal.makeTexture(.rg16Sint, width: dw + 8, height: dhh + 8)

        enc.setTexture(source, index: 0)
        enc.setTexture(E, index: 1)
        enc.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        enc.setBuffer(dhBuf, offset: 0, index: 1)
        enc.setBuffer(cvBuf, offset: 0, index: 2)
        metal.dispatch(enc, "mf_tone", width: ew, height: eh)

        // Pirámide de nitidez: L1 = B(Y0, 1), L2 = B(L1, 2), L3 = B(L2, 4); cada B = vertical y luego horizontal.
        var prev: MTLTexture = E
        for (i, st) in [1, 2, 4].enumerated() {
            var v = SIMD2<Int32>(0, Int32(st)), hz = SIMD2<Int32>(Int32(st), 0)
            enc.setTexture(prev, index: 0)
            enc.setTexture(tmp, index: 1)
            enc.setBytes(&v, length: 8, index: 0)
            metal.dispatch(enc, "mf_blur", width: ew, height: eh)
            enc.setTexture(tmp, index: 0)
            enc.setTexture(L[i], index: 1)
            enc.setBytes(&hz, length: 8, index: 0)
            metal.dispatch(enc, "mf_blur", width: ew, height: eh)
            prev = L[i]
        }

        enc.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        enc.setTexture(E, index: 0)
        enc.setTexture(D, index: 1)
        metal.dispatch(enc, "mf_down", width: dw + 8, height: dhh + 8)
        enc.setTexture(D, index: 0)
        enc.setTexture(C, index: 1)
        metal.dispatch(enc, "mf_ca", width: dw + 8, height: dhh + 8)

        enc.setTexture(E, index: 0)
        enc.setTexture(L[0], index: 1)
        enc.setTexture(L[1], index: 2)
        enc.setTexture(L[2], index: 3)
        enc.setTexture(C, index: 4)
        enc.setTexture(destination, index: 5)
        enc.setBuffer(dither, offset: 0, index: 1)
        metal.dispatch(enc, "mf_final", width: w, height: h)
        enc.endEncoding()

        let negro = Int(dh[10923 + 1])
        return (next, String(format: "acabado MGC: snr %.1f nme %.0f bandaA %d/%d/%d g(1) %d", snr, nme, bd[2], bd[3], bd[4], negro))
    }
}
