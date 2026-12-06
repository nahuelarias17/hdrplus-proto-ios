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
                     clipped: Float = 0) -> ExposurePlan {
        let format = device.activeFormat
        let minISO = format.minISO
        let maxISO = min(format.maxISO, minISO * tuning.maxOverallGain)
        let minDur = CMTimeGetSeconds(format.minExposureDuration)
        let sensorMax = CMTimeGetSeconds(format.maxExposureDuration)

        let autoDur = viewfinder?.duration ?? CMTimeGetSeconds(device.exposureDuration)
        let autoISO = viewfinder?.iso ?? device.iso
        let viewTET = max(autoDur * Double(autoISO), minDur * Double(minISO))
        // Compensación de exposición del modo (pref_expcomp_* de AGC, pref_exposure
        // de MGC). Como en HDR+, cambia el brillo final; si es positiva, la captura
        // no se aclara (seguiría protegiendo las luces) y el resto lo pone la ganancia.
        let ev = Double(tuning.shotEV)
        let autoTET = viewTET * pow(2, ev)
        let captureTET = viewTET * pow(2, min(ev, 0))
        // Luces quemadas en el visor (lámparas, ventanas): más subexposición.
        let protect = Double(HighlightMeter.extraEV(clipped))

        let targetTET: Double
        let shortTET: Double
        let maxDur: Double
        var frames: Int
        switch kind {
        case .normal:
            let ratio = min(pow(2, Double(tuning.underexposureEV) + protect), Double(tuning.maxHdrRatio))
            targetTET = autoTET
            shortTET = captureTET / ratio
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
            // ISO moderado: el brillo sale de sumar muchos frames, no de la ganancia.
            shortTET = min(targetTET, maxDur * Double(min(maxISO, minISO * tuning.astroMaxGain)))
            frames = 1
        }

        // ISO lo más bajo posible; el tiempo se estira hasta el tope del modo.
        var duration = min(max(shortTET / Double(minISO), minDur), maxDur)
        var iso = Float(shortTET / duration)
        iso = min(max(iso, minISO), maxISO)
        duration = min(max(shortTET / Double(iso), minDur), maxDur)

        // Antibanding: con luces de red, un tiempo que no es múltiplo del medio
        // ciclo deja franjas que cambian de frame a frame y el merge las mezcla.
        // Se redondea hacia abajo y el ISO compensa (lo que falte, restoreGain).
        if kind != .astro, let period = tuning.antibanding.period, duration > period {
            duration = max((duration / period).rounded(.down) * period, period)
            iso = min(max(Float(shortTET / duration), minISO), maxISO)
        }

        if kind == .longExposure {
            frames = min(max(Int((tuning.longExposureSeconds / max(duration, 0.01)).rounded()), 8), 40)
        }
        if kind == .astro {
            frames = max(2, Int((Double(astroSeconds) / max(duration, 0.05)).rounded()))
            frames = min(frames, tuning.astroMaxFrames)
        }

        let achievedTET = duration * Double(iso)
        let restore = Float(targetTET / max(achievedTET, 1e-9))
        return ExposurePlan(kind: kind,
                            duration: CMTime(seconds: duration, preferredTimescale: 1_000_000_000),
                            iso: iso,
                            analogGain: iso / minISO,
                            restoreGain: max(restore, 1),
                            frameCount: frames)
    }
}
