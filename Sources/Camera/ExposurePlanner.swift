import AVFoundation

struct ExposurePlan {
    let duration: CMTime
    let iso: Float
    /// Ganancia analógica relativa al ISO base del formato (g del modelo de ruido).
    let analogGain: Float
    /// Cuánto hay que subir en digital después de fusionar para volver a la exposición del visor.
    let restoreGain: Float
}

/// Plan de exposición estilo HDR+: tomar la exposición total (TET = tiempo × ISO) que
/// eligió el AE del visor, subexponer un poco para proteger las altas luces y
/// repartir el TET corto entre tiempo e ISO, prefiriendo ISO bajo.
enum ExposurePlanner {
    static func plan(device: AVCaptureDevice, tuning: Tuning) -> ExposurePlan {
        let format = device.activeFormat
        let minISO = format.minISO
        let maxISO = min(format.maxISO, minISO * tuning.maxOverallGain)
        let minDur = CMTimeGetSeconds(format.minExposureDuration)
        let maxDur = min(tuning.maxHandheldExposureMs / 1000, CMTimeGetSeconds(format.maxExposureDuration))

        let autoDur = CMTimeGetSeconds(device.exposureDuration)
        let autoISO = device.iso
        let autoTET = max(autoDur * Double(autoISO), minDur * Double(minISO))

        // El ratio entre el TET del visor y el corto no puede pasar max_hdr_ratio (GCam: 9.8).
        let ratio = min(pow(2, Double(tuning.underexposureEV)), Double(tuning.maxHdrRatio))
        let shortTET = autoTET / ratio

        // ISO lo más bajo posible; el tiempo se estira hasta el tope de mano alzada.
        var duration = min(max(shortTET / Double(minISO), minDur), maxDur)
        var iso = Float(shortTET / duration)
        iso = min(max(iso, minISO), maxISO)
        // Si el ISO quedó en el tope, recalcular el tiempo con el ISO real.
        duration = min(max(shortTET / Double(iso), minDur), maxDur)

        let achievedTET = duration * Double(iso)
        let restore = Float(autoTET / max(achievedTET, 1e-9))
        return ExposurePlan(duration: CMTime(seconds: duration, preferredTimescale: 1_000_000_000),
                            iso: iso,
                            analogGain: iso / minISO,
                            restoreGain: max(restore, 1))
    }
}
