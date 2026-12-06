import AVFoundation

/// Modos del carrusel, en el mismo orden que GCam (enum `iig` del APK:
/// NIGHT, PORTRAIT, NONE = Foto, y el video aparte con `glj.VIDEO`).
enum CaptureMode: String, CaseIterable, Identifiable {
    case night = "Noche"
    case portrait = "Retrato"
    case photo = "Foto"
    case video = "Video"

    var id: String { rawValue }
    var isPhoto: Bool { self != .video }
}

/// Estabilización de video. Son las 4 opciones de GCam (enum `hbq` del APK:
/// DEFAULT, CINEMATIC, LOCKED, ACTIVE) más "apagada", llevadas a los modos de iOS.
enum VideoStabilization: String, CaseIterable, Identifiable {
    case off = "Apagada"
    case standard = "Estándar"
    case cinematic = "Cinemática"
    case active = "Activa"
    case locked = "Bloqueada"

    var id: String { rawValue }

    var detail: String {
        switch self {
        case .off: return "Sin estabilización electrónica."
        case .standard: return "La de GCam por defecto: corrige la vibración de la mano."
        case .cinematic: return "Movimientos suaves de cámara, para paneos lentos."
        case .active: return "Para caminar o correr: más recorte, más estabilidad."
        case .locked: return "Fija el encuadre sobre lo que apuntás (usa zoom 2×)."
        }
    }

    /// Modo de iOS equivalente, del más fuerte al más débil según disponibilidad.
    var candidates: [AVCaptureVideoStabilizationMode] {
        switch self {
        case .off: return [.off]
        case .standard: return [.standard, .auto]
        case .cinematic: return [.cinematic, .standard]
        case .active: return [.cinematicExtended, .cinematic, .standard]
        case .locked:
            if #available(iOS 18.0, *) {
                return [.cinematicExtendedEnhanced, .cinematicExtended, .cinematic]
            }
            return [.cinematicExtended, .cinematic]
        }
    }

    var zoom: CGFloat { self == .locked ? 2.0 : 1.0 }
}

enum VideoResolution: String, CaseIterable, Identifiable {
    case hd1080 = "1080p"
    case uhd4k = "4K"
    var id: String { rawValue }
    var width: Int32 { self == .uhd4k ? 3840 : 1920 }
}

struct VideoSettings: Equatable {
    var resolution: VideoResolution = .uhd4k
    var fps: Int = 30
    var stabilization: VideoStabilization = .standard
    var hevc = true
}

/// Duración total de la toma astro (GCam: hasta 4 min en trípode).
enum AstroDuration: Int, CaseIterable, Identifiable {
    case oneMin = 60
    case twoMin = 120
    case fourMin = 240
    var id: Int { rawValue }
    var label: String { "\(rawValue / 60) min" }
}
