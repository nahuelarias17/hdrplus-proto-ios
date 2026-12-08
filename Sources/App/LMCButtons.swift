import Foundation

/// Opciones de los botones rápidos de LMC 8.4 (com/custom/Button*.java y MC/UI/Button).
/// En LMC cada uno es un interruptor de dos estados que escribe una opción. Acá los de uso
/// a mano (AF, EXP±, TF) van en el panel "•••" de cada modo y los de procesado son
/// interruptores de Configuración. Los que ya tienen su control en el modo (cuadros,
/// estabilización) o en la config (LDR/PRO = perfil) no se repiten.
enum LMCButton: String, Codable, CaseIterable, Identifiable {
    case af, expSlide, exp, awb, leica, ldr, pro, jawb, pat, hdrnet, tf, upscale

    var id: String { rawValue }

    /// En el panel "•••" del visor.
    static let trayButtons: [LMCButton] = [.af, .expSlide, .tf]
    /// Interruptores de Configuración.
    static let settingsToggles: [LMCButton] = [.exp, .awb, .leica, .jawb, .pat, .hdrnet, .upscale]

    var title: String {
        switch self {
        case .af: return "Enfoque manual"
        case .expSlide: return "EXP±"
        case .exp: return "EXP de la config"
        case .awb: return "AWB"
        case .leica: return "Leica"
        case .ldr: return "LDR"
        case .pro: return "PRO"
        case .jawb: return "JAWB"
        case .pat: return "PAT"
        case .hdrnet: return "HDRnet en el visor"
        case .tf: return "Seguir sujeto"
        case .upscale: return "Upscale"
        }
    }

    var detail: String {
        switch self {
        case .af: return "Rueda de enfoque manual en el visor."
        case .expSlide: return "Barra de exposición siempre visible, sin tocar la pantalla."
        case .exp: return "Exposición propia de la config para cada modo y lente (retrato, noche, frontal, gran angular, tele)."
        case .awb: return "Recalcula el balance de blancos sobre la foto fusionada en vez de usar el del visor."
        case .leica: return "Sin corrección de sombreado de la lente: viñeta natural, como el modo Leica."
        case .ldr: return "Usa el juego de ajustes LDR de la config (pensado para poca luz)."
        case .pro: return "Usa el juego de ajustes PRO de la config."
        case .jawb: return "Aplica la saturación y el tono por color de la config (ColorMod)."
        case .pat: return "Aplica el procesado de la config. Apagalo para comparar con la foto sin config."
        case .hdrnet: return "HDR en vivo en el visor."
        case .tf: return "Seguimiento de foco: el foco y la exposición siguen al sujeto que tocaste."
        case .upscale: return "Agranda la foto final con Lanczos (súper resolución)."
        }
    }

    var symbol: String {
        switch self {
        case .af: return "scope"
        case .expSlide: return "sun.max"
        case .exp: return "plusminus"
        case .awb: return "circle.lefthalf.filled"
        case .leica: return "camera.aperture"
        case .ldr: return "moon"
        case .pro: return "dial.high"
        case .jawb: return "paintpalette"
        case .pat: return "wand.and.stars"
        case .hdrnet: return "circle.righthalf.filled"
        case .tf: return "viewfinder"
        case .upscale: return "arrow.up.left.and.arrow.down.right"
        }
    }

    /// Opción que el botón escribe en LMC (para tomar el estado de la config).
    var prefKey: String {
        switch self {
        case .af: return "pref_mf_key"
        case .expSlide: return "pref_pro_key"
        case .exp: return "auto_exp_key"
        case .awb: return "pref_awbrec_key"
        case .leica: return "pref_shading_mode_key"
        case .ldr: return "pref_enable_ldr_key"
        case .pro: return "pref_enable_pro_key"
        case .jawb: return "pref_autocct_key"
        case .pat: return "pref_enable_patcher_key"
        case .hdrnet: return "pref_hdrnet_key"
        case .tf: return "pref_track_focus_key"
        case .upscale: return "pref_upscaleon_key"
        }
    }

    /// Si tiene sentido en este modo: el seguimiento de sujeto solo en foto.
    func applies(to mode: CaptureMode) -> Bool {
        self == .tf ? mode.isPhoto : true
    }
}

/// Estado de los interruptores. Se guarda con las opciones de la app.
struct LMCButtons: Codable, Equatable {
    /// Los que están prendidos (AF vive en manualFocusControl; LDR/PRO en el perfil de la config).
    var on: Set<LMCButton> = [.pat, .jawb]
    var upscale: Float = 1.5

    static let upscaleSteps: [Float] = [1.25, 1.5, 2]

    init() {}

    private enum CodingKeys: String, CodingKey { case on, upscale }

    /// Tolera opciones guardadas con botones que ya no existen (cuadros, OIS).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let raw = try? c.decodeIfPresent([String].self, forKey: .on) {
            on = Set(raw.compactMap(LMCButton.init(rawValue:)))
        }
        upscale = (try? c.decodeIfPresent(Float.self, forKey: .upscale)) ?? upscale
    }
}
