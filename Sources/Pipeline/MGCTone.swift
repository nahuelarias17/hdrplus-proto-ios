import Foundation
import Metal

/// Curvas de tono y peso del tono local de libgcam (MGC 6.1, la lib del RN8P).
/// Port de BuildTonemapAndWeightCurves (FUN_00cd3590) y de su rampa de pesos
/// (FUN_00cd45b4), verificado contra la lib ejecutada en un emulador: diferencia 0
/// en tono y pesos para relaciones HDR de 1 a 16 (gcam-ios/MAPA_PIPELINE.md §5.12).
///
/// La curva base 2 (spline de la lib) es dato de Google: no viaja en el repo, se
/// lee del pack local (`mgc_tone_base.bin`, 4096 uint16).
enum MGCTone {
    static let n = 4096

    /// Curva 1 (FUN_00cd7260): log2(x + 0,1) normalizada entre 0,1 y 1,1.
    static let curve1: [Int32] = (0..<4096).map { i -> Int32 in
        let lo: Double = log2(0.1)
        let k: Double = 1 / (log2(1.1) - lo)
        let x: Double = Double(i) / 4095 + 0.1
        var v: Double = (log2(x) - lo) * k * 4095 + 0.5
        v = min(v, 4095)
        if v <= 0 { v = 0 }
        return Int32(v)
    }

    /// Curva 2 desde el pack local; nil si no está importada.
    static func loadCurve2() -> [Int32]? {
        guard let url = GCamPack.url(for: .mgcToneBase),
              let d = try? Data(contentsOf: url), d.count == n * 2 else { return nil }
        return d.withUnsafeBytes { raw in
            (0..<n).map { Int32(raw.load(fromByteOffset: $0 * 2, as: UInt16.self)) }
        }
    }

    private static func clamp01(_ v: Float) -> Float { let m = min(v, 1); return m <= 0 ? 0 : m }

    /// Lectura interpolada de una tabla de 4096 (truncada como en el original).
    private static func interp(_ t: [Int32], _ x0: Float) -> Int32 {
        var x = min(x0, 4095)
        if x <= 0 { x = 0 }
        let i = Int(x)
        let i0 = max(min(i, 4095), 0), i1 = max(min(i + 1, 4095), 0)
        let f = x - Float(i0)
        return Int32((1 - f) * Float(t[i0]) + f * Float(t[i1]))
    }

    /// Rampa de pesos: 1 hasta (150/255 + s)·N, 0 desde 245/255·N, suavizada dos veces.
    static func ramp(_ shift: Float) -> [Int32] {
        let nf = Float(n)
        let p = shift + 0.5882353, F = nf * 0.9607843
        var a = [Float](repeating: 0, count: n), b = a
        for i in 0..<n {
            let v = (1 / (F - p * nf)) * (F - Float(i))
            a[i] = v >= 1 ? 1 : (v <= 0 ? 0 : v)
        }
        let r = Int(nf / 40)
        func pass(_ src: [Float], _ dst: inout [Float]) {
            var sum: Float = 0, cnt = 0
            for k in 0..<(n + r) {
                let j = k - 2 * r
                if j > 0 && j <= n { cnt -= 1; sum -= src[k - 2 * r - 1] }
                if k < n { cnt += 1; sum += src[k] }
                if k - r >= 0 { dst[k - r] = sum / Float(cnt) }
            }
        }
        pass(a, &b)
        pass(b, &a)
        return a.map { Int32(Int16(truncatingIfNeeded: Int32(clamp01($0) * 4096))) }
    }

    struct Curves {
        var tones: [[Int32]]
        var weights: [[Int32]]
    }

    /// hdr = relación entre la exposición objetivo y la capturada; p2 = parámetro
    /// de la toma (+0x9d4, 0,7 = constantes base); flag = vector de +0x1d0 no vacío;
    /// nexp = exposiciones sintéticas.
    static func build(hdr: Float, p2: Float = 0.7, flag: Bool = false, nexp: Int = 3,
                      t1: [Int32] = curve1, t2: [Int32]) -> Curves {
        let a = clamp01((hdr - 1.01) / 0.13)
        if nexp == 1 || a == 0 {
            let tone = (0..<n).map { interp(t2, Float($0) * hdr) }
            return Curves(tones: [tone], weights: [[Int32](repeating: 4096, count: n)])
        }
        var s: Float = 0
        if flag {
            let l = log2(hdr), l0 = log2(Float(2.46)), l8 = log2(Float(8))
            s = clamp01((l - l0) / (l8 - l0)) * 0.2
        }
        let w0r = ramp(0), w1r = ramp(s)
        let t = clamp01((p2 - 0.75) * 4)
        let g = pow(1 / (t * 1.15 + (1 - t) * 1.07), hdr)
        let u = clamp01((p2 - 0.65) / -0.1)
        let h = pow(u * 1.031 + (1 - u) * 1.01, hdr - 1)
        if nexp != 2 {
            let e3 = clamp01(hdr - 2.3)
            if e3 != 0 {
                let m = pow(hdr, Float(0.3))
                let c0 = (0..<n).map { interp(t1, g * Float($0)) }
                let c1 = (0..<n).map { interp(t1, m * Float($0)) }
                let c2 = (0..<n).map { interp(t2, h * hdr * Float($0)) }
                var w0 = [Int32](repeating: 0, count: n), w1 = w0, w2 = w0
                for i in 0..<n {
                    let wc2 = w1r[Int(c2[i])]
                    let rest = 4096 - wc2
                    let x = Int32(e3 * Float(w0r[Int(c1[i])]) + 0.5)
                    let wc1 = x <= Int32(Int16(truncatingIfNeeded: rest)) ? x : rest
                    w2[i] = wc2
                    w1[i] = Int32(Int16(truncatingIfNeeded: wc1))
                    w0[i] = Int32(Int16(truncatingIfNeeded: rest - wc1))
                }
                return Curves(tones: [c0, c1, c2], weights: [w0, w1, w2])
            }
        }
        let c0 = (0..<n).map { interp(t1, ((1 - a) + a * g) * Float($0)) }
        let c1 = (0..<n).map { interp(t2, ((1 - a) + a * h) * hdr * Float($0)) }
        var w0 = [Int32](repeating: 0, count: n), w1 = w0
        for i in 0..<n {
            let v = Int32(Int16(truncatingIfNeeded: Int32(a * Float(4096 - w1r[Int(c1[i])]) + 0.5)))
            w0[i] = v
            w1[i] = Int32(Int16(truncatingIfNeeded: 4096 - v))
        }
        return Curves(tones: [c0, c1], weights: [w0, w1])
    }

    /// Tabla para Metal: 4096 × (tono xyz, —) seguido de 4096 × (peso xyz, —),
    /// normalizados a 0…1. Con menos de 3 exposiciones, las que faltan pesan 0.
    static func makeBuffer(_ c: Curves, device: MTLDevice) -> MTLBuffer? {
        var lut = [SIMD4<Float>](repeating: .zero, count: n * 2)
        for i in 0..<n {
            var tv = SIMD4<Float>(0, 0, 0, 0), wv = SIMD4<Float>(0, 0, 0, 0)
            for k in 0..<3 {
                let kk = min(k, c.tones.count - 1)
                tv[k] = Float(c.tones[kk][i]) / 4095
                wv[k] = k < c.weights.count ? Float(c.weights[k][i]) / 4096 : 0
            }
            lut[i] = tv
            lut[n + i] = wv
        }
        return device.makeBuffer(bytes: lut, length: MemoryLayout<SIMD4<Float>>.stride * lut.count,
                                 options: .storageModeShared)
    }
}
