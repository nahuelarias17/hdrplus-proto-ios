import AVFoundation

/// Tipo de toma: decide el plan de exposición y cuántos frames se piden.
enum ShotKind: String {
    case normal = "HDR+"
    case night = "Noche"
    case astro = "Astro"
    case longExposure = "Larga exposición"
    case highRes = "Alta resolución"
}

struct ExposurePlan {
    let kind: ShotKind
    let duration: CMTime
    let iso: Float
    /// Ganancia analógica relativa al ISO base del formato (g del modelo de ruido).
    let analogGain: Float
    /// Cuánto hay que subir en digital después de fusionar para volver a la exposición objetivo.
    let restoreGain: Float
    /// Frames a capturar.
    let frameCount: Int
    /// EV que la exposición larga (sombras) quedó por encima del AE del visor.
    var shadowBoostEV: Float = 0

    var durationSeconds: Double { CMTimeGetSeconds(duration) }
}

/// Plan de exposición estilo HDR+ / Night Sight:
/// - normal: TET del visor, subexpuesto para proteger luces (max_hdr_ratio 9.8).
/// - noche: frames largos a mano alzada (tope `nightHandheldMaxMs`), muchos frames,
///   y un poco más claro que el AE (Night Sight ilumina más que el visor).
/// - astro (trípode): frames del máximo que permite el sensor (iPhone ≈ 1 s; Pixel 16 s),
///   repetidos hasta llenar el tiempo total elegido.
enum ExposurePlanner {
    static func plan(device: AVCaptureDevice, tuning: Tuning, kind: ShotKind,
                     astroSeconds: Int = 120, viewfinder: (duration: Double, iso: Float)? = nil,
                     clipped: Float = 0, shadowLevel: Float = -1, bias: Float = 0) -> ExposurePlan {
        let format = device.activeFormat
        let minISO = format.minISO
        let maxISO = min(format.maxISO, minISO * tuning.maxOverallGain)
        let minDur = CMTimeGetSeconds(format.minExposureDuration)
        let sensorMax = CMTimeGetSeconds(format.maxExposureDuration)

        // Durante un cambio de modo o de lente iOS puede dar una exposición inválida (NaN):
        // antes se propagaba hasta `Int(NaN)` en Astro y la app se cerraba (crash del
        // 10/12, timer de 1 s → estimatePlan). Se cae al mínimo del formato.
        var autoDur = viewfinder?.duration ?? CMTimeGetSeconds(device.exposureDuration)
        var autoISO = viewfinder?.iso ?? device.iso
        if !autoDur.isFinite || autoDur <= 0 { autoDur = CMTimeGetSeconds(format.minExposureDuration) }
        if !autoISO.isFinite || autoISO <= 0 { autoISO = format.minISO }
        let viewTET = max(autoDur * Double(autoISO), minDur * Double(minISO))
        // Compensación de exposición del modo (pref_expcomp_* de AGC, pref_exposure
        // de MGC). Como en HDR+, cambia el brillo final; si es positiva, la captura
        // no se aclara (seguiría protegiendo las luces) y el resto lo pone la ganancia.
        let ev = Double(tuning.shotEV)
        let autoTET = viewTET * pow(2, ev)
        let captureTET = viewTET * pow(2, min(ev, 0))
        // Luces quemadas en el visor (lámparas, ventanas): más subexposición.
        let protect = Double(HighlightMeter.extraEV(clipped))

        var shadowBoost: Float = 0
        let targetTET: Double
        let shortTET: Double
        let maxDur: Double
        var frames: Int
        switch kind {
        case .normal:
            // Exposición larga de HDR+ (la de las sombras): sobre el AE del visor si las
            // sombras quedan oscuras, sin que larga/corta pase max_hdr_ratio.
            let want = HighlightMeter.shadowBoostEV(level: shadowLevel, bias: bias,
                                                    target: tuning.shadowTargetLinear,
                                                    maxEV: tuning.maxShadowBoostEV)
            var under = Double(tuning.underexposureEV)
            var ratio = min(pow(2, under + protect), Double(tuning.maxHdrRatio))
            var room = Float(log2(Double(tuning.maxHdrRatio) / ratio))
            // Contraluz: si las sombras piden más de lo que deja max_hdr_ratio (9.8), el
            // tope se extiende hasta backlitMaxHdrRatio (16, rango verificado del tono MGC)
            // y la subexposición base baja hasta 0,5 EV (la corta se aclara; las luces
            // quemadas siguen protegidas por `protect`). Si no hace falta, nada cambia.
            if Double(want) > Double(room) {
                let cap = Double(max(tuning.maxHdrRatio, tuning.backlitMaxHdrRatio))
                under -= min(max(Double(want - room), 0), max(under - 0.5, 0))
                // Contraluz con una cara (Retrato): como la medición por caras de Pixel, la
                // cara manda y las luces quemadas (ventana, cielo) se protegen 1 EV menos.
                let shield = tuning.faceBacklitPriority ? max(protect - 1, 0) : protect
                ratio = min(pow(2, under + shield), cap)
                room = Float(log2(cap / ratio))
            }
            shadowBoost = min(want, max(room, 0))
            targetTET = autoTET * pow(2, Double(shadowBoost))
            // Contraluz con cara: la captura se expone más (objetivo / ≤ ×5 en vez de visor /
            // relación) para que la luz de la cara sea real y no ganancia digital (ruido,
            // posterizado, tinte). Cielo y ventana se queman más, como la medición por caras de Pixel.
            if tuning.faceBacklitPriority && shadowBoost > 0.5 {
                shortTET = max(captureTET / ratio, targetTET / Double(tuning.faceBacklitMaxRatio))
            } else {
                shortTET = captureTET / ratio
            }
            maxDur = min(tuning.maxHandheldExposureMs / 1000, sensorMax)
            frames = tuning.burstCount
        case .night:
            targetTET = autoTET * Double(tuning.nightBrightening)
            // Night Sight subexpone poco: se apoya en la cantidad de frames.
            // La captura nunca más clara que el visor: el brillo extra de Noche lo
            // pone la ganancia, antes del tono local que comprime las luces.
            shortTET = captureTET / pow(2, Double(tuning.nightUnderexposureEV) + protect)
            maxDur = min(tuning.nightHandheldMaxMs / 1000, sensorMax)
            frames = tuning.nightFrameCount
        case .longExposure:
            // Muchos frames cortos durante ~2.5 s: al promediarlos lo que se mueve queda
            // corrido y lo quieto, nítido (GCam "Long Exposure").
            targetTET = autoTET
            shortTET = captureTET
            maxDur = min(1.0 / 15.0, sensorMax)
            frames = 1
        case .highRes:
            targetTET = autoTET
            shortTET = captureTET / 1.4
            maxDur = min(tuning.maxHandheldExposureMs / 1000, sensorMax)
            frames = 1
        case .astro:
            targetTET = autoTET * Double(tuning.astroBrightening)
            maxDur = min(tuning.astroMaxFrameSeconds, sensorMax)
            shortTET = targetTET
            frames = 1
        }

        // ISO lo más bajo posible; el tiempo se estira hasta el tope del modo.
        var duration = min(max(shortTET / Double(minISO), minDur), maxDur)
        var iso = Float(shortTET / duration)
        iso = min(max(iso, minISO), maxISO)
        duration = min(max(shortTET / Double(iso), minDur), maxDur)
        if kind == .night {
            let s = handheldNightSchedule(tet: shortTET, minISO: minISO, maxISO: maxISO, minDur: minDur, maxDur: maxDur)
            duration = s.duration
            iso = s.iso
        }
        if kind == .astro {
            let s = tripodSchedule(tet: shortTET, minISO: minISO, maxISO: maxISO, minDur: minDur, maxDur: maxDur)
            duration = s.duration
            iso = s.iso
        }

        // Antibanding: con luces de red, un tiempo que no es múltiplo del medio
        // ciclo deja franjas que cambian de frame a frame y el merge las mezcla.
        // Se redondea hacia abajo y el ISO compensa (lo que falte, restoreGain).
        if kind != .astro, let period = tuning.antibanding.period, duration > period {
            duration = max((duration / period).rounded(.down) * period, period)
            iso = min(max(Float(shortTET / duration), minISO), maxISO)
        }

        if kind == .longExposure {
            let n = tuning.longExposureSeconds / max(duration.isFinite ? duration : 0.01, 0.01)
            frames = min(max(n.isFinite ? Int(min(n, 1000).rounded()) : 8, 8), 40)
        }
        if kind == .astro {
            let n = Double(astroSeconds) / max(duration.isFinite ? duration : 1, 0.05)
            frames = max(2, n.isFinite ? Int(min(n, 10_000).rounded()) : 2)
            frames = min(frames, tuning.astroMaxFrames)
        }

        let achievedTET = duration * Double(iso)
        let restore = Float(targetTET / max(achievedTET, 1e-9))
        return ExposurePlan(kind: kind,
                            duration: CMTime(seconds: duration, preferredTimescale: 1_000_000_000),
                            iso: iso,
                            analogGain: iso / minISO,
                            restoreGain: max(restore, 1),
                            frameCount: frames,
                            shadowBoostEV: shadowBoost)
    }

    /// Calendario de Night Sight a mano de GCam (libgcastartup FUN_034231e8, modo 4; puntos
    /// leídos del binario en DAT_007b2b40…DAT_007b1a70): (tiempo ms, ganancia) (0,1) (8,1) (8,4)
    /// (100,24) (200,42) (300,64) (400,86) (800,256) (máx(99999, tope), máx(256, ganancia máx)).
    /// Pixel prefiere cuadros más cortos con más ganancia que estirar el tiempo con ISO bajo:
    /// menos movido por cuadro y el ruido lo baja la fusión. Lo que la ganancia analógica del
    /// iPhone no llega a dar queda como ganancia digital (restoreGain).
    static func handheldNightSchedule(tet: Double, minISO: Float, maxISO: Float, minDur: Double, maxDur: Double)
        -> (duration: Double, iso: Float) {
        let maxMs = maxDur * 1000
        let maxGain = Double(maxISO / minISO)
        let pts: [(Double, Double)] = [(0, 1), (8, 1), (8, 4), (100, 24), (200, 42), (300, 64), (400, 86), (800, 256),
                                       (max(99999, maxMs), max(256, maxGain))]
        let (t, g) = walk(pts, target: tet / Double(minISO) * 1000)
        var duration = min(max(t / 1000, minDur), maxDur)
        var iso = min(max(Float(g) * minISO, minISO), maxISO)
        // Tope de tiempo a mano (nightHandheldMaxMs) o del sensor: la ganancia completa el TET.
        iso = min(max(Float(tet / duration), iso), maxISO)
        duration = min(max(tet / Double(iso), minDur), maxDur)
        return (duration, iso)
    }

    /// Recorre un calendario (tiempo ms, ganancia) lineal por tramos hasta que tiempo·ganancia = objetivo.
    static func walk(_ pts: [(Double, Double)], target: Double) -> (Double, Double) {
        var t = pts[pts.count - 1].0, g = pts[pts.count - 1].1
        for i in 0..<(pts.count - 1) {
            let (t0, g0) = pts[i], (t1, g1) = pts[i + 1]
            guard t1 * g1 >= target, t1 * g1 > t0 * g0 else { continue }
            let dt = t1 - t0, dg = g1 - g0
            let A = dt * dg, B = t0 * dg + g0 * dt, C = t0 * g0 - target
            var a: Double
            if abs(A) < 1e-12 { a = B != 0 ? -C / B : 0 } else { a = (-B + sqrt(max(B * B - 4 * A * C, 0))) / (2 * A) }
            a = min(max(a, 0), 1)
            t = t0 + a * dt
            g = g0 + a * dg
            break
        }
        return (t, g)
    }

    /// Calendario fijo de trípode de GCam (libgcastartup FUN_053900c4, MAPA §5.15): puntos
    /// (tiempo ms, ganancia) (0,1) (1000,1) (1000,2) (4000,4) (máx(4000, tope), 4)
    /// (máx(99999, tope), máx(256, ganancia máx)). Se recorre hasta que tiempo·ganancia = TET;
    /// si el tiempo pasa el tope del sensor (iPhone ≈ 1 s), se fija el tope con ganancia ≤ 4.
    static func tripodSchedule(tet: Double, minISO: Float, maxISO: Float, minDur: Double, maxDur: Double)
        -> (duration: Double, iso: Float) {
        let maxMs = maxDur * 1000
        let maxGain = Double(maxISO / minISO)
        let pts: [(Double, Double)] = [(0, 1), (1000, 1), (1000, 2), (4000, 4), (max(4000, maxMs), 4),
                                       (max(99999, maxMs), max(256, maxGain))]
        let target = tet / Double(minISO) * 1000   // ms × ganancia
        var t = pts[pts.count - 1].0, g = pts[pts.count - 1].1
        for i in 0..<(pts.count - 1) {
            let (t0, g0) = pts[i], (t1, g1) = pts[i + 1]
            guard t1 * g1 >= target, t1 * g1 > t0 * g0 else { continue }
            // Producto a lo largo del segmento: (t0 + a·dt)(g0 + a·dg) = target → cuadrática en a.
            let dt = t1 - t0, dg = g1 - g0
            let A = dt * dg, B = t0 * dg + g0 * dt, C = t0 * g0 - target
            var a: Double
            if abs(A) < 1e-12 { a = B != 0 ? -C / B : 0 } else { a = (-B + sqrt(max(B * B - 4 * A * C, 0))) / (2 * A) }
            a = min(max(a, 0), 1)
            t = t0 + a * dt
            g = g0 + a * dg
            break
        }
        var duration = min(max(t / 1000, minDur), maxDur)
        var iso = Float(g) * minISO
        // El iPhone no pasa de ~1 s por cuadro: GCam mantiene la ganancia en ≤ 4 mientras el
        // tiempo puede crecer; lo que falta lo dan la suma de cuadros y la ganancia digital.
        if t / 1000 > maxDur { iso = Float(min(target / (maxDur * 1000), 4)) * minISO }
        iso = min(max(iso, minISO), maxISO)
        duration = min(max(tet / Double(iso), minDur), maxDur)
        return (duration, iso)
    }
}
