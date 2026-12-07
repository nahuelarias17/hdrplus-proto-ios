import CoreImage
import Foundation

/// Parámetros del kernel rn8p_match (mismo orden que en Finish.metal).
struct RN8PParams {
    /// Exponente de tono sobre la luma (y^k).
    var toneK: Float = 1
    /// Corrimiento de blancos en Cb/Cr, proporcional a la luma.
    var whiteCb: Float = 0
    var whiteCr: Float = 0
    /// Corrimiento de la piel en Cb/Cr (pesado por la probabilidad de piel).
    var skinCb: Float = 0
    var skinCr: Float = 0
    /// Factor de croma global y en piel.
    var satGlobal: Float = 1
    var satSkin: Float = 1
}

/// Look de los retratos del Redmi Note 8 Pro con MGC 6.1 (config Wyroczen),
/// medido en 575 retratos de D:\Camera (día, interior y noche dan casi igual):
/// luma mediana 0,41-0,43, p95 0,77, piel Y 0,45 con Cb −0,06 / Cr 0,092 y
/// saturación 0,42, blancos casi neutros, saturación media 0,36-0,39.
/// Se mide la foto terminada y se corrige hacia esos valores, en parte (75 %)
/// y con topes, para no forzar escenas que de verdad son distintas.
enum RN8PLook {
    static let medianY: Float = 0.415
    static let p95Max: Float = 0.80
    static let skinY: Float = 0.45
    static let skinCb: Float = -0.060
    static let skinCr: Float = 0.092
    static let skinSat: Float = 0.42
    static let globalSat: Float = 0.37
    static let whiteCb: Float = 0.005
    static let whiteCr: Float = 0.005
    static let strength: Float = 0.75

    struct Stats {
        var median: Float = 0, p95: Float = 0
        var sat: Float = 0
        var skinFrac: Float = 0, skinY: Float = 0, skinCb: Float = 0, skinCr: Float = 0, skinSat: Float = 0
        var whiteFrac: Float = 0, whiteCb: Float = 0, whiteCr: Float = 0
    }

    /// Mide la foto (sRGB) a ~384 px, con las mismas reglas que el analizador
    /// de las fotos del RN8P (analisis_rn8p/Analizar.cs).
    static func measure(_ img: CIImage, context: CIContext) -> Stats? {
        let e = img.extent
        guard e.width > 8, e.height > 8 else { return nil }
        let s = 384 / max(e.width, e.height)
        let small = img.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: s, kCIInputAspectRatioKey: 1])
        let w = Int(small.extent.width), h = Int(small.extent.height)
        guard w > 4, h > 4 else { return nil }
        var px = [Float](repeating: 0, count: w * h * 4)
        context.render(small, toBitmap: &px, rowBytes: w * 16,
                       bounds: CGRect(x: small.extent.minX, y: small.extent.minY, width: CGFloat(w), height: CGFloat(h)),
                       format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        var lum = [Float](); lum.reserveCapacity(w * h)
        var st = Stats()
        var satSum: Float = 0, satN: Float = 0
        var skN: Float = 0, wN: Float = 0
        for i in 0..<(w * h) {
            let r = min(max(px[i * 4], 0), 1), g = min(max(px[i * 4 + 1], 0), 1), b = min(max(px[i * 4 + 2], 0), 1)
            let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
            lum.append(y)
            let mx = max(r, g, b), mn = min(r, g, b)
            let sat = mx > 1e-4 ? (mx - mn) / mx : 0
            let cb = (b - y) * 0.564, cr = (r - y) * 0.713
            if y > 0.08 && y < 0.95 { satSum += sat; satN += 1 }
            let d = (cr - 0.095) * (cr - 0.095) / (0.065 * 0.065) + (cb + 0.085) * (cb + 0.085) / (0.07 * 0.07)
            if exp(-0.5 * d) > 0.5 && y > 0.15 && y < 0.9 {
                st.skinY += y; st.skinCb += cb; st.skinCr += cr; st.skinSat += sat; skN += 1
            }
            if y > 0.7 && y < 0.97 && sat < 0.18 { st.whiteCb += cb; st.whiteCr += cr; wN += 1 }
        }
        lum.sort()
        let n = Float(w * h)
        st.median = lum[lum.count / 2]
        st.p95 = lum[min(lum.count - 1, Int(Float(lum.count) * 0.95))]
        st.sat = satN > 0 ? satSum / satN : 0
        st.skinFrac = skN / n
        if skN > 0 { st.skinY /= skN; st.skinCb /= skN; st.skinCr /= skN; st.skinSat /= skN }
        st.whiteFrac = wN / n
        if wN > 0 { st.whiteCb /= wN; st.whiteCr /= wN }
        return st
    }

    static func params(_ s: Stats) -> RN8PParams {
        var p = RN8PParams()
        let k = strength
        func clamp(_ v: Float, _ lo: Float, _ hi: Float) -> Float { min(max(v, lo), hi) }

        // Tono: la piel manda (60 %) y la mediana acompaña; tope para no quemar.
        var lnK = log(log(medianY) / log(clamp(s.median, 0.03, 0.97)))
        if s.skinFrac > 0.01 {
            let ks = log(log(skinY) / log(clamp(s.skinY, 0.05, 0.95)))
            lnK = 0.6 * ks + 0.4 * lnK
        }
        var toneK = clamp(exp(lnK * k), 0.6, 1.4)
        if toneK < 1, s.p95 > 0.05 {
            // Que el p95 no pase del de las fotos del RN8P.
            let lim = log(p95Max) / log(min(s.p95, 0.99))
            if s.p95 < p95Max { toneK = max(toneK, lim) } else { toneK = max(toneK, 1) }
        }
        p.toneK = clamp(toneK, 0.6, 1.4)

        // Blancos casi neutros.
        if s.whiteFrac > 0.005 {
            p.whiteCb = clamp((whiteCb - s.whiteCb) * k, -0.03, 0.03)
            p.whiteCr = clamp((whiteCr - s.whiteCr) * k, -0.03, 0.03)
        }
        // Piel: color del RN8P (después del corrimiento de blancos a su luma).
        if s.skinFrac > 0.01 {
            let wy = s.skinY / 0.83
            p.skinCb = clamp((skinCb - (s.skinCb + p.whiteCb * wy)) * k, -0.04, 0.04)
            p.skinCr = clamp((skinCr - (s.skinCr + p.whiteCr * wy)) * k, -0.04, 0.04)
            if s.skinSat > 0.02 { p.satSkin = clamp(1 + (skinSat / s.skinSat - 1) * k, 0.8, 1.3) }
        }
        if s.sat > 0.02 { p.satGlobal = clamp(1 + (globalSat / s.sat - 1) * k, 0.8, 1.3) }
        if s.skinFrac <= 0.01 { p.satSkin = p.satGlobal }
        return p
    }

    static func describe(_ s: Stats, _ p: RN8PParams) -> String {
        String(format: "RN8P medido Y %.2f p95 %.2f sat %.2f piel %.0f%% Y %.2f Cb %.3f Cr %.3f sat %.2f blancos Cb %.3f Cr %.3f → k %.2f blanco %.3f/%.3f piel %.3f/%.3f sat ×%.2f piel ×%.2f",
               s.median, s.p95, s.sat, s.skinFrac * 100, s.skinY, s.skinCb, s.skinCr, s.skinSat, s.whiteCb, s.whiteCr,
               p.toneK, p.whiteCb, p.whiteCr, p.skinCb, p.skinCr, p.satGlobal, p.satSkin)
    }
}
