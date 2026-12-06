import Foundation

// MARK: - MGC 6.1 (Wyroczen, RN8P Edition)
//
// Claves de las configs de Wyroczen para MGC 6.1, con las unidades del APK
// MGC_6.1_RN8P_Edition_4.8:
// - lib_luma/chroma/sharpness/aberration: libPatcher.setValue escribe un double
//   en la librería: 125 → 0,125, 1000 → 1, 1500 → 1,5 (milésimas). −1 = no tocar.
// - lib_curve_*: libPatcher.getCurveToneArr, curva de tono de 14 puntos hecha
//   con una Catmull-Rom centrípeta (CatmullRomSpline, alpha 0,5, 10 pasos).
// - lib_curve_black: libPatcher.getCurveGammaArr, se suma a la gamma (solo si
//   gamma_factor_key no es 0).
// - shadow_b/highlight_b (_uw, _f): FixBSG.setSat, saturación de sombras y
//   luces de ColorSatAdj = valor / 10.
// - pref_exposure_key: compensación del AE en pasos de Android (1/6 EV).
// - exp_key: exposición máxima en ms × 10 (FixBSG.setMaxExp).
// - frames_min/max_key: cuadros de la ráfaga (FixBSG.CalculatePayloadFrames).
// - pref_awb_enh_key ≠ 0: recompute_wb_on_base_frame (cne).

/// Port de defpackage/CatmullRomSpline (abierta, sin cerrar).
enum CatmullRom {
    struct P { var x: Float; var y: Float }

    /// P2D: x en % de `scale`, y tal cual.
    static func p2d(_ percent: Float, _ y: Float, _ scale: Float) -> P {
        P(x: min(scale, max(0, percent * scale / 100)), y: y)
    }

    static func interpolated(_ pts: [P], steps: Int = 10, alpha: Float = 0.5) -> [P] {
        guard pts.count >= 2 else { return pts }
        // Puntos de control: uno extra a cada lado, reflejado.
        var c = [P(x: 0, y: 0)] + pts + [P(x: 0, y: 0)]
        c[0] = P(x: 2 * c[1].x - c[2].x, y: 2 * c[1].y - c[2].y)
        let n = c.count
        c[n - 1] = P(x: 2 * c[n - 2].x - c[n - 3].x, y: 2 * c[n - 2].y - c[n - 3].y)

        var out = [P](repeating: P(x: 0, y: 0), count: (pts.count - 1) * steps + 1)
        let segments = c.count - 3
        for s in 0..<segments {
            let last = s == segments - 1
            let count = last ? steps + 1 : steps
            let div = last ? count - 1 : count
            let p0 = c[s], p1 = c[s + 1], p2 = c[s + 2], p3 = c[s + 3]
            var t1: Float = 1, t2: Float = 2, t3: Float = 3
            if alpha != 0 {
                let a = alpha * 0.5
                func d(_ u: P, _ v: P) -> Float { pow((v.x - u.x) * (v.x - u.x) + (v.y - u.y) * (v.y - u.y), a) }
                t1 = d(p0, p1)
                t2 = d(p1, p2) + t1
                t3 = d(p2, p3) + t2
            }
            let step = 1 / Float(div)
            for i in 0..<count {
                out[steps * s + i] = point(p0, p1, p2, p3, 0, t1, t2, t3, t1 + Float(i) * step * (t2 - t1))
            }
        }
        return out
    }

    /// Barry-Goldman, igual que CatmullRomSpline.interpolate.
    private static func point(_ p0: P, _ p1: P, _ p2: P, _ p3: P,
                              _ t0: Float, _ t1: Float, _ t2: Float, _ t3: Float, _ t: Float) -> P {
        func lerp(_ a: P, _ b: P, _ ta: Float, _ tb: Float) -> P {
            let wa = (tb - t) / (tb - ta), wb = (t - ta) / (tb - ta)
            return P(x: a.x * wa + b.x * wb, y: a.y * wa + b.y * wb)
        }
        let a1 = lerp(p0, p1, t0, t1), a2 = lerp(p1, p2, t1, t2), a3 = lerp(p2, p3, t2, t3)
        let b1 = lerp(a1, a2, t0, t2), b2 = lerp(a2, a3, t1, t3)
        return lerp(b1, b2, t1, t2)
    }

    /// convertToDoubleList: muestrea la spline en x = 0, 1, 2… hasta `limit`.
    static func sampled(_ list: [P], limit: Float) -> [Float] {
        guard let first = list.first else { return [] }
        var rest = list
        var knots = [first]
        var fx = first.x, fy = first.y
        while let p = rest.first {
            if p.x > limit { break }
            if p.x < 1 + fx {
                rest.removeFirst()
            } else {
                let slope = (p.y - fy) / (p.x - fx)
                let r = p.x.rounded()
                fy += slope * (r - fx)
                knots.append(P(x: r, y: fy))
                fx = r
            }
        }
        var out = [knots[0].y]
        var i = 0
        var last = knots[0].y
        for k in knots.dropFirst() {
            if k.x == Float(i) + 1 {
                i = Int(k.x); last = k.y; out.append(last)
            } else {
                let gap = Int(k.x) - i
                if gap > 0 {
                    let slope = (k.y - last) / Float(gap)
                    for j in 1...gap { out.append(Float(j) * slope + last) }
                }
                i = Int(k.x); last = k.y
            }
        }
        return out
    }
}

enum MGC61 {
    /// getCurveToneArr: 15 puntos (x = i/14), o nil si la curva está apagada.
    static func toneCurve(range: Float, offset: Float, shadows: Float, midtones: Float, highlights: Float) -> [Float]? {
        let off = { (v: Float) in v == 0 || v == -100 }
        if off(shadows) && off(highlights) && offset == 0 && off(midtones) { return nil }
        var pts = [CatmullRom.p2d(0, offset, 14)]
        if range > 0 && shadows != -100 { pts.append(CatmullRom.p2d(range / 2, shadows + offset, 14)) }
        if range > 0 && range < 100 {
            pts.append(CatmullRom.p2d(range, (midtones != -100 ? midtones : 0) + offset, 14))
        }
        if range < 100 && highlights != -100 {
            pts.append(CatmullRom.p2d(range + (100 - range) / 2, highlights + offset, 14))
        }
        pts.append(CatmullRom.p2d(100, offset, 14))

        var d: [Float]
        if pts.count < 3 {
            d = [Float](repeating: offset, count: 15)
        } else {
            d = CatmullRom.sampled(CatmullRom.interpolated(pts), limit: 14)
            while d.count < 15 { d.append(0) }
        }
        var y = (0..<15).map { i in min(max(Float(i) / 14 + d[i] / 500, 0), 1) }
        y[0] = 0
        // GCam guarda 14 valores; el último punto queda en el blanco.
        y[14] = 1
        return y
    }

    /// getCurveGammaArr: lo que lib_curve_black suma a la gamma (256 valores).
    static func blackLift(_ black: Float) -> [Float]? {
        guard black != 0 else { return nil }
        let pts = [CatmullRom.p2d(0, black, 255), CatmullRom.p2d(33, 0, 255), CatmullRom.p2d(100, 0, 255)]
        var d = CatmullRom.sampled(CatmullRom.interpolated(pts), limit: 255)
        while d.count < 256 { d.append(0) }
        // getCurveGamma_string: máximo acumulado de la gamma + la rampa.
        var top: Float = 0
        return (0..<256).map { i in
            top = max(top, min(1, max(0, pow(Float(i) / 255, 1 / 2.2) + d[i] / 100)))
            return top
        }
    }
}

extension XMLAdapters {
    /// Lentes de MGC 6.1: principal sin sufijo, auxiliar ("_aux") = gran angular.
    static func mgc61(_ v: [String: String], _ b: inout XMLBuilder, _ used: inout Set<String>) {
        func take(_ key: String) -> Float? {
            guard !used.contains(key), let s = v[key] else { return nil }
            used.insert(key)
            return XMLValue.number(s)
        }
        for (lens, s) in [(GCamXMLConfig.Lens.main, ""), (.wide, "_aux")] {
            // Milésimas reales (hashMap de libPatcher); −1 = la librería queda igual.
            func lib(_ name: String) -> Float? {
                guard let x = take("lib_\(name)\(s)_key") else { return nil }
                guard x >= 0 else { b.unchanged(); return nil }
                return x / 1000
            }
            if let x = lib("sharpness") { b.add(lens, .sharpen, x) }
            if let x = lib("luma") { b.add(lens, .luma, x) }
            if let x = lib("chroma") { b.add(lens, .chroma, x) }
            if take("lib_aberration\(s)_key") != nil {
                b.skip("Corrección de aberración cromática (en iOS la hace el ISP)")
            }

            let range = take("lib_curve_shadow_range\(s)_key")
            let offset = take("lib_curve_offset\(s)_key")
            let sh = take("lib_curve_shadows\(s)_key")
            let mid = take("lib_curve_midtones\(s)_key")
            let hi = take("lib_curve_highlights\(s)_key")
            if range != nil || sh != nil || mid != nil || hi != nil {
                if let c = MGC61.toneCurve(range: range ?? 0, offset: offset ?? 0, shadows: sh ?? 0,
                                           midtones: mid ?? 0, highlights: hi ?? 0) {
                    b.toneCurve(lens, c, label: "Curva de tono (MGC)")
                } else {
                    b.unchanged()
                }
            }
            // La rampa de negros va dentro de la gamma: sin gamma_factor no se usa.
            let black = take("lib_curve_black\(s)_key")
            let white = take("lib_curve_white\(s)_key")
            let factor = XMLValue.number(v["gamma\(s)_factor_key"]) ?? 0
            if let black, black != 0 {
                if factor != 0, let g = MGC61.blackLift(black) {
                    b.gammaCurve(lens, g)
                } else {
                    b.unchanged()
                }
            } else if black != nil || white != nil {
                b.unchanged()
            }
        }

        // Saturación de sombras y luces (FixBSG.setSat).
        let sat: [(GCamXMLConfig.Lens, [String], [String])] = [
            (.main, ["shadow_b_key", "shadow_key"], ["highlight_b_key", "highlight_key"]),
            (.wide, ["shadow_b_uw_key", "shadow_aux_b_key", "shadow_wide_key"],
             ["highlight_b_uw_key", "highlight_aux_b_key", "highlight_wide_key"]),
            (.tele, ["shadow_2ndaux_b_key", "shadow_tele_key"], ["highlight_2ndaux_b_key", "highlight_tele_key"]),
            (.mp48, ["shadow_48_key"], ["highlight_48_key"]),
            (.front, ["shadow_f_key"], ["highlight_f_key"]),
        ]
        for (lens, shKeys, hiKeys) in sat {
            let shv = shKeys.compactMap { take($0) }.first
            let hiv = hiKeys.compactMap { take($0) }.first
            if let x = shv, x >= 0, x <= 40 { b.add(lens, .satShadows, x / 10) }
            if let x = hiv, x >= 0, x <= 40 { b.add(lens, .satHighlights, x / 10) }
        }
    }
}

extension GCamXMLConfig {
    /// Exposición, tope de exposición, cuadros y AWB de MGC 6.1.
    func applyMGC61Prefs(to t: inout Tuning) {
        // Pasos del AE de Android (1/6 EV en los Xiaomi con Helio G90T).
        // En MGC la misma compensación vale para foto y retrato (solo Noche tiene la suya).
        if let v = number("pref_exposure_key") {
            t.evPhoto = min(max(v / 6, -2), 2)
            t.evPortrait = t.evPhoto
        }
        if let v = number("ns_pref_exposure_key") { t.evNight = min(max(v / 6, -2), 2) }
        // exp_key: ms × 10; solo cuenta con pref_exposure_max_time_key prendido.
        if (number("pref_exposure_max_time_key") ?? 1) != 0, let v = number("exp_key"), v > 0 {
            let ms = min(max(Double(v) / 10, 10), 1000)
            t.maxHandheldExposureMs = ms
            t.maxExposureMs = max(t.maxExposureMs, ms)
        }
        if (number("ns_pref_exposure_max_time_key") ?? 1) != 0, let v = number("ns_exp_key"), v > 0 {
            t.nightHandheldMaxMs = min(max(Double(v) / 10, 33), 1000)
        }
        // exp_ns_key: tope en trípode (640000 → 64 s por cuadro).
        if let v = number("exp_ns_key"), v > 0 { t.astroMaxFrameSeconds = min(max(Double(v) / 10000, 1), 64) }
        func frames(_ p: String) -> Int? {
            let lo = number("\(p)frames_min_key").map(Int.init), hi = number("\(p)frames_max_key").map(Int.init)
            guard let f = [lo, hi].compactMap({ $0 }).max(), f > 0 else { return nil }
            return f
        }
        // En MGC los mismos cuadros valen también para Retrato.
        if let f = frames("") {
            t.burstCount = min(max(f, 2), 30)
            t.portraitFrameCount = t.burstCount
        }
        if let f = frames("ns_") { t.nightFrameCount = min(max(f, 4), 60) }
        if let v = number("pref_awb_enh_key") { t.recomputeWB = v != 0 }
    }

    static let mgc61Keys: Set<String> = [
        "pref_exposure_key", "ns_pref_exposure_key", "exp_key", "ns_exp_key", "exp_ns_key", "ns_exp_ns_key",
        "pref_exposure_max_time_key", "ns_pref_exposure_max_time_key", "frames_min_key", "frames_max_key",
        "ns_frames_min_key", "ns_frames_max_key", "pref_awb_enh_key", "ns_pref_awb_enh_key",
        "calculate_frames_key", "ns_calculate_frames_key",
    ]
}
