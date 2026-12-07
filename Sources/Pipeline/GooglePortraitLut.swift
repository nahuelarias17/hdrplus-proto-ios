import Foundation

/// Tabla de radios de desenfoque del Retrato de Google con una sola cámara
/// (libgcastartup MGC 9.7: DepthBlurHelpers::CreatePortraitModeBlurRadiusLutMonocular,
/// FUN_0263b35c → FUN_02999404, FUN_02998cd0, FUN_02638e10, FUN_026392d8; MAPA §5.20.1).
/// Valores por defecto del tuning (constructores FUN_046b7cc0 y default 0x7d92ed8):
/// topes 15 px, pendiente 1 px por nivel de disparidad, máscara > 5, mezcla 0,7, percentiles 0,1/0,9.
enum GooglePortraitLut {
    static let maxBackBlur: Float = 15, maxFrontBlur: Float = 15
    static var maxBlur: Float { max(maxBackBlur, maxFrontBlur) }
    static let backSlope: Float = 1, frontRatio: Float = 1
    static let maskThreshold: UInt8 = 5
    static let blend: Float = 0.7, radiusFraction: Float = 100
    static let lowPercentile: Float = 0.1, highPercentile: Float = 0.9

    struct Result { var radii: [Float]; var inFocus: Float; var lo: Float; var hi: Float }

    /// disparity: 0…1 (1 = cerca); confidence: 0…1; mask: 0…1 (sujeto). ROI = imagen completa.
    static func build(disparity: [Float], confidence: [Float], mask: [Float], width W: Int, height H: Int) -> Result {
        let n = W * H
        let d8 = disparity.map { Float(UInt8(min(max(($0 * 255).rounded(), 0), 255))) }
        let m8 = mask.map { UInt8(min(max(($0 * 255).rounded(), 0), 255)) }
        // FUN_02999404: A = dentro del círculo y máscara > umbral; B = todo el ROI. Peso conf·máscara.
        let side = Float(max(W, H)), cx = Float(W) / 2, cy = Float(H) / 2
        let r2 = radiusFraction * radiusFraction * side * side
        var wa: Float = 1e-6, sa: Float = 0, wb: Float = 1e-6, sb: Float = 0
        for y in 0..<H {
            let dy = Float(y) - cy
            for x in 0..<W {
                let i = y * W + x
                let w = confidence[i] * Float(m8[i])
                wb += w; sb += w * d8[i]
                let dx = Float(x) - cx
                if blend < 1, dx * dx + dy * dy <= r2, m8[i] > maskThreshold { wa += w; sa += w * d8[i] }
            }
        }
        let a = blend < 1 ? sa / wa : 0, b = sb / wb
        let f = (1 - blend) * a + blend * b
        // FUN_02998cd0: percentiles de disparidad de los píxeles de sujeto con confianza > 0.
        var vals: [Float] = []
        vals.reserveCapacity(n)
        for i in 0..<n where m8[i] > maskThreshold && confidence[i] > 0 { vals.append(d8[i]) }
        var lo = f, hi = f
        if !vals.isEmpty {
            vals.sort()
            func pct(_ p: Float) -> Float { vals[min(Int(p * Float(vals.count - 1) + 0.5), vals.count - 1)] }
            lo = pct(lowPercentile); hi = pct(highPercentile)
        }
        let hb = max(f - lo, 0), hf = max(hi - f, 0)
        let front = backSlope * frontRatio
        // Puntos (f−hb−1, −back), (f−hb, 0), (f+hf, 0), (f+hf+1, front); extrapolación lineal y topes.
        let radii: [Float] = (0..<256).map { i in
            let x = Float(i)
            let v: Float
            if x < f - hb { v = -backSlope * (f - hb - x) }
            else if x > f + hf { v = front * (x - f - hf) }
            else { v = 0 }
            return min(max(v, -maxBackBlur), maxFrontBlur)
        }
        return Result(radii: radii, inFocus: f, lo: lo, hi: hi)
    }
}
