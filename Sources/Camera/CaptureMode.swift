import AVFoundation

/// Modos de GCam (enum `iig` del APK + `glj.VIDEO`). Los cuatro principales van en
/// el carrusel; el resto, en "Más", como en la app original.
enum CaptureMode: String, CaseIterable, Identifiable {
    case night = "Noche"
    case portrait = "Retrato"
    case photo = "Foto"
    case video = "Video"
    // "Más"
    case panorama = "Panorama"            // iig.PANORAMA
    case photosphere = "Photo Sphere"     // iig.PHOTOSPHERE
    case slowMotion = "Cámara lenta"      // fzw SLOW_MOTION
    case timelapse = "Timelapse"          // iig.TIMELAPSE
    case longExposure = "Larga exposición" // iig.LANDSCAPE (motion blur)
    case highRes = "Alta resolución"      // iig.HIGH_RESOLUTION
    case macro = "Macro"                  // iig.MACRO_FOCUS
    case nightVideo = "Video nocturno"    // iig.VIDEO_NIGHT_SIGHT
    case cinematicPan = "Paneo cinemático" // iig.CINEMATIC
    case magicZoom = "Zoom mágico"        // dolly zoom (Magic Zoom de Xiaomi)

    var id: String { rawValue }

    static let carousel: [CaptureMode] = [.night, .portrait, .photo, .video]
    static let more: [CaptureMode] = [.panorama, .photosphere, .slowMotion, .timelapse, .longExposure,
                                      .highRes, .macro, .nightVideo, .cinematicPan, .magicZoom]

    enum Pipeline { case raw, movie, frames, stitch }

    var pipeline: Pipeline {
        switch self {
        case .night, .portrait, .photo, .longExposure, .highRes, .macro: return .raw
        case .video, .slowMotion, .cinematicPan: return .movie
        case .timelapse, .nightVideo, .magicZoom: return .frames
        case .panorama, .photosphere: return .stitch
        }
    }

    var isPhoto: Bool { pipeline == .raw }

    var icon: String {
        switch self {
        case .night: return "moon.fill"
        case .portrait: return "person.crop.circle"
        case .photo: return "camera"
        case .video: return "video"
        case .panorama: return "pano"
        case .photosphere: return "globe"
        case .slowMotion: return "slowmo"
        case .timelapse: return "timelapse"
        case .longExposure: return "water.waves"
        case .highRes: return "48.square"
        case .macro: return "camera.macro"
        case .nightVideo: return "moon.stars"
        case .cinematicPan: return "video.badge.waveform"
        case .magicZoom: return "arrow.up.left.and.arrow.down.right"
        }
    }

    var detail: String {
        switch self {
        case .panorama: return "Girá despacio de izquierda a derecha."
        case .photosphere: return "Apuntá en todas direcciones: se captura sola."
        case .slowMotion: return "Graba a 120/240 fps y guarda el video ralentizado."
        case .timelapse: return "Acelera la escena ×5 a ×120."
        case .longExposure: return "Desenfoca lo que se mueve (agua, autos) con el fondo nítido."
        case .highRes: return "Foto de máxima resolución del sensor."
        case .macro: return "Enfoque cercano con la ultra gran angular."
        case .nightVideo: return "Video con poca luz: exposición larga y denoise temporal."
        case .cinematicPan: return "Paneos muy suaves y a mitad de velocidad."
        case .magicZoom: return "Efecto vértigo, en horizontal y con franjas de cine: la cara queda igual y el fondo se acerca. Empezá cerca, grabá y caminá despacio hacia atrás (o empezá con 2× y caminá hacia adelante)."
        default: return ""
        }
    }
}

/// Velocidad del timelapse (GCam: auto, 5×, 10×, 30×, 120×).
enum TimelapseSpeed: Int, CaseIterable, Identifiable, Codable {
    case x5 = 5, x10 = 10, x30 = 30, x120 = 120
    var id: Int { rawValue }
    var label: String { "\(rawValue)×" }
}

/// Estabilización de video. Son las 4 opciones de GCam (enum `hbq` del APK:
/// DEFAULT, CINEMATIC, LOCKED, ACTIVE) más "apagada", llevadas a los modos de iOS.
enum VideoStabilization: String, CaseIterable, Identifiable, Codable {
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

enum VideoResolution: String, CaseIterable, Identifiable, Codable {
    case hd1080 = "1080p"
    case uhd4k = "4K"
    var id: String { rawValue }
    var width: Int32 { self == .uhd4k ? 3840 : 1920 }
}

struct VideoSettings: Equatable, Codable {
    var resolution: VideoResolution = .uhd4k
    var fps: Int = 30
    var stabilization: VideoStabilization = .standard
    var hevc = true
    var slowMotionFps: Int = 240
    var timelapseSpeed: TimelapseSpeed = .x10
}

/// Duración total de la toma astro (GCam: hasta 4 min en trípode).
enum AstroDuration: Int, CaseIterable, Identifiable {
    case oneMin = 60
    case twoMin = 120
    case fourMin = 240
    var id: Int { rawValue }
    var label: String { "\(rawValue / 60) min" }
}
