import Foundation

/// Botones rápidos del visor de LMC 8.4 (com/custom/Button*.java y MC/UI/Button).
/// En LMC cada uno es un interruptor de dos estados que escribe una opción y se
/// muestra si `pref_show_button_<x>` no es 0. Acá hacen lo mismo con el
/// equivalente de iOS.
enum LMCButton: String, Codable, CaseIterable, Identifiable {
    case af, expSlide, exp, awb, frames, leica, ldr, pro, jawb, pat, hdrnet, tf, upscale, ois

    var id: String { rawValue }

    var title: String {
        switch self {
        case .af: return "AF"
        case .expSlide: return "EXP±"
        case .exp: return "EXP"
        case .awb: return "AWB"
        case .frames: return "Cuadros"
        case .leica: return "Leica"
        case .ldr: return "LDR"
        case .pro: return "PRO"
        case .jawb: return "JAWB"
        case .pat: return "PAT"
        case .hdrnet: return "HDRnet"
        case .tf: return "TF"
        case .upscale: return "Upscale"
        case .ois: return "OIS"
        }
    }

    var detail: String {
        switch self {
        case .af: return "Rueda de enfoque manual en el visor."
        case .expSlide: return "Barra de exposición siempre visible, sin tocar la pantalla."
        case .exp: return "Exposición propia de la config para cada modo y lente (retrato, noche, frontal, gran angular, tele)."
        case .awb: return "Recalcula el balance de blancos sobre la foto fusionada en vez de usar el del visor."
        case .frames: return "Cantidad de cuadros por toma: automático o fija (1 a 28). Tocá para cambiar."
        case .leica: return "Sin corrección de sombreado de la lente: viñeta natural, como el modo Leica."
        case .ldr: return "Usa el juego de ajustes LDR de la config (pensado para poca luz)."
        case .pro: return "Usa el juego de ajustes PRO de la config."
        case .jawb: return "Aplica la saturación y el tono por color de la config (ColorMod)."
        case .pat: return "Aplica el procesado de la config. Apagalo para comparar con la foto sin config."
        case .hdrnet: return "HDR en vivo en el visor."
        case .tf: return "Seguimiento de foco: el foco y la exposición siguen al sujeto que tocaste."
        case .upscale: return "Agranda la foto final con Lanczos (súper resolución)."
        case .ois: return "Estabilización del video."
        }
    }

    var symbol: String {
        switch self {
        case .af: return "scope"
        case .expSlide: return "sun.max"
        case .exp: return "plusminus"
        case .awb: return "circle.lefthalf.filled"
        case .frames: return "square.stack.3d.up"
        case .leica: return "camera.aperture"
        case .ldr: return "moon"
        case .pro: return "dial.high"
        case .jawb: return "paintpalette"
        case .pat: return "wand.and.stars"
        case .hdrnet: return "circle.righthalf.filled"
        case .tf: return "viewfinder"
        case .upscale: return "arrow.up.left.and.arrow.down.right"
        case .ois: return "hand.raised"
        }
    }

    /// Opción que el botón escribe en LMC (para tomar el estado de la config).
    var prefKey: String? {
        switch self {
        case .af: return "pref_mf_key"
        case .expSlide: return "pref_pro_key"
        case .exp: return "auto_exp_key"
        case .awb: return "pref_awbrec_key"
        case .frames: return nil
        case .leica: return "pref_shading_mode_key"
        case .ldr: return "pref_enable_ldr_key"
        case .pro: return "pref_enable_pro_key"
        case .jawb: return "pref_autocct_key"
        case .pat: return "pref_enable_patcher_key"
        case .hdrnet: return "pref_hdrnet_key"
        case .tf: return "pref_track_focus_key"
        case .upscale: return "pref_upscaleon_key"
        case .ois: return nil
        }
    }

    var showKeys: [String] {
        switch self {
        case .frames: return ["pref_show_button_framecount"]
        case .expSlide: return ["pref_show_button_expslide"]
        default: return ["pref_show_button_\(rawValue)"]
        }
    }

    /// Si el botón tiene sentido en este modo: la estabilización solo en video,
    /// los de procesado de foto solo en foto, el resto en todos.
    func applies(to mode: CaptureMode) -> Bool {
        switch self {
        case .ois: return mode.pipeline == .movie
        case .af, .expSlide, .exp, .hdrnet: return true
        default: return mode.isPhoto
        }
    }

    /// Solo tienen sentido en los modos de foto.
    var photoOnly: Bool {
        switch self {
        case .af, .expSlide, .exp, .hdrnet, .ois: return false
        default: return true
        }
    }
}

/// Botones elegidos y su estado. Se guarda con las opciones de la app.
struct LMCButtons: Codable, Equatable {
    /// Los que se muestran en el visor (los de las configs de Hasli por defecto).
    var visible: [LMCButton] = [.af, .expSlide, .exp, .awb, .frames, .leica]
    /// Los que están prendidos (AF, EXP±, OIS y LDR/PRO viven en otras opciones).
    var on: Set<LMCButton> = [.pat, .jawb]
    /// 0 = automático.
    var frames = 0
    var upscale: Float = 1.5

    static let frameSteps = [0, 4, 6, 8, 10, 12, 15, 20, 28]
    static let upscaleSteps: [Float] = [1.25, 1.5, 2]
}
