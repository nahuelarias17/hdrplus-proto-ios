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
    case pixelHDR = "Video HDR Pixel"     // Apple Log → HLG con el tono de Pixel 10
    case pixelStable = "Video estable Pixel" // lib_eis de Pixel 10 (giroscopio + anticipación)
    case pixelBokeh = "Video retrato Pixel"  // real_time_bokeh de Pixel 10

    var id: String { rawValue }

    static let carousel: [CaptureMode] = [.night, .portrait, .photo, .video]
    static let more: [CaptureMode] = [.panorama, .photosphere, .slowMotion, .timelapse, .longExposure,
                                      .highRes, .macro, .nightVideo, .cinematicPan, .magicZoom, .pixelHDR,
                                      .pixelStable, .pixelBokeh]

    enum Pipeline { case raw, movie, frames, stitch }

    var pipeline: Pipeline {
        switch self {
        case .night, .portrait, .photo, .longExposure, .highRes, .macro: return .raw
        case .video, .slowMotion, .cinematicPan: return .movie
        case .timelapse, .nightVideo, .magicZoom, .pixelHDR, .pixelStable, .pixelBokeh: return .frames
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
        case .pixelHDR: return "sun.max.fill"
        case .pixelStable: return "gyroscope"
        case .pixelBokeh: return "camera.aperture"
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
        case .magicZoom: return "Efecto vértigo, en horizontal o en vertical (las franjas de cine se eligen arriba y van en horizontal): la cara queda igual y el fondo se acerca. Empezá cerca, grabá y caminá despacio hacia atrás (o empezá con 2× y caminá hacia adelante)."
        case .pixelHDR: return "Video HDR con el tono de Pixel: graba en Apple Log (iPhone 15 Pro o posterior) y lo pasa a HDR con la curva de Pixel 10. El visor se ve plano; el video final no."
        case .pixelStable: return "Estabilización de Pixel 10: usa el giroscopio y mira unos cuadros hacia adelante para que la imagen quede quieta y los paneos salgan suaves. Recorta un poco el borde."
        case .pixelBokeh: return "Fondo desenfocado en video, como el de Pixel 10: usa la profundidad de la cámara (o la silueta de la persona) y sigue el foco con suavidad. Se ve en vivo; arriba elegís la intensidad y ves qué detecta; tocá la pantalla para elegir qué queda nítido."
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
    /// Mbps (0 = el de iOS). La tabla es la de LMC 8.4 (IsoTime.getBitrate).
    var bitrate = 0
    var aspect: VideoAspect = .native
    var audioMode: AudioMode = .standard
    var mic: MicInput = .auto
    /// Reducción de ruido de viento (iOS 18).
    var windReduction = true
    /// Zoom mágico en horizontal: franjas de cine 2.39:1 (MIUI: isCinematicAspectRatioEnabled).
    var cinemaBars = true
    /// Retrato de video: intensidad del desenfoque (1 = la de Pixel).
    var bokehStrength: Double = 1

    static let bitrateSteps = [0, 8, 12, 16, 20, 24, 28, 32, 36, 40, 48, 56, 64, 72, 80, 96, 120]
}

extension VideoSettings {
    /// Tolerante: lo guardado por versiones anteriores sigue cargando.
    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        resolution = (try? c.decodeIfPresent(VideoResolution.self, forKey: .resolution)) ?? resolution
        fps = (try? c.decodeIfPresent(Int.self, forKey: .fps)) ?? fps
        stabilization = (try? c.decodeIfPresent(VideoStabilization.self, forKey: .stabilization)) ?? stabilization
        hevc = (try? c.decodeIfPresent(Bool.self, forKey: .hevc)) ?? hevc
        slowMotionFps = (try? c.decodeIfPresent(Int.self, forKey: .slowMotionFps)) ?? slowMotionFps
        timelapseSpeed = (try? c.decodeIfPresent(TimelapseSpeed.self, forKey: .timelapseSpeed)) ?? timelapseSpeed
        bitrate = (try? c.decodeIfPresent(Int.self, forKey: .bitrate)) ?? bitrate
        aspect = (try? c.decodeIfPresent(VideoAspect.self, forKey: .aspect)) ?? aspect
        audioMode = (try? c.decodeIfPresent(AudioMode.self, forKey: .audioMode)) ?? audioMode
        mic = (try? c.decodeIfPresent(MicInput.self, forKey: .mic)) ?? mic
        windReduction = (try? c.decodeIfPresent(Bool.self, forKey: .windReduction)) ?? windReduction
        cinemaBars = (try? c.decodeIfPresent(Bool.self, forKey: .cinemaBars)) ?? cinemaBars
        bokehStrength = (try? c.decodeIfPresent(Double.self, forKey: .bokehStrength)) ?? bokehStrength
    }
}

/// Formato del video (pref_video_aspect_ratio de LMC): recorte al guardar.
enum VideoAspect: String, CaseIterable, Identifiable, Codable {
    case native = "16:9"
    case fourThree = "4:3"
    case square = "1:1"
    case cinema = "2,39:1 (cine)"
    var id: String { rawValue }
    /// Lado largo / lado corto (nil = sin recorte).
    var ratio: CGFloat? {
        switch self {
        case .native: return nil
        case .fourThree: return 4.0 / 3.0
        case .square: return 1
        case .cinema: return 2.39
        }
    }
}

/// Sonido del video: estándar, estéreo (pref_imax_audio_enabled) o zoom de audio
/// (pref_audio_zoom_key): micrófono direccional hacia la cámara activa que gana
/// sensibilidad al acercar.
enum AudioMode: String, CaseIterable, Identifiable, Codable {
    case standard = "Estándar"
    case stereo = "Estéreo"
    case directional = "Zoom de audio"
    var id: String { rawValue }
    var detail: String {
        switch self {
        case .standard: return "Mono, como lo configura iOS."
        case .stereo: return "Dos canales con los micrófonos del iPhone (AAC 48 kHz)."
        case .directional: return "Micrófono cardioide apuntando a donde mira la cámara; al hacer zoom sube la ganancia y el sonido se acerca."
        }
    }
}

enum MicInput: String, CaseIterable, Identifiable, Codable {
    case auto = "Automático"
    case builtIn = "Del iPhone"
    case external = "Externo (USB, cable o Bluetooth)"
    var id: String { rawValue }
}

/// Duración total de la toma astro (GCam: hasta 4 min en trípode).
enum AstroDuration: Int, CaseIterable, Identifiable {
    case oneMin = 60
    case twoMin = 120
    case fourMin = 240
    var id: Int { rawValue }
    var label: String { "\(rawValue / 60) min" }
}
