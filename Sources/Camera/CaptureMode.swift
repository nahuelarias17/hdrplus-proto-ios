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
    case longExposure = "Desenfoque de movimiento" // iig.LANDSCAPE (motion blur)
    case highRes = "Alta resolución"      // iig.HIGH_RESOLUTION
    case macro = "Macro"                  // iig.MACRO_FOCUS
    case nightVideo = "Video nocturno"    // iig.VIDEO_NIGHT_SIGHT
    case cinematicPan = "Paneo cinemático" // iig.CINEMATIC
    case magicZoom = "Zoom mágico"        // dolly zoom (Magic Zoom de Xiaomi)
    case pixelHDR = "Video HDR Pixel"     // Apple Log → HLG con el tono de Pixel 10
    case pixelStable = "Video estable Pixel" // lib_eis de Pixel 10 (giroscopio + anticipación)
    case pixelBokeh = "Video retrato Pixel"  // real_time_bokeh de Pixel 10
    // De la cámara de Xiaomi (MIUI Camera, ModeConstant)
    case ambilight = "Larga exposición"       // MODE_AMBILIGHT (AmbilightModule)
    case slowShutter = "Obturador lento"      // MODE_FILM_SLOWSHUTTER (207)
    case exposureDelay = "Exposición retardada" // MODE_FILM_EXPOSUREDELAY (208)
    case parallelWorld = "Mundo paralelo"     // MODE_FILM_PARALLELDREAM (212)
    case timeFreeze = "Congelar tiempo"       // MODE_FILM_TIME_FREEZE (213, FenShenCam TIMEFREEZE)
    case clone = "Clon"                       // CloneModule (FenShenCam PHOTO/VIDEO)
    case superMoon = "Superluna"              // SuperMoonModule
    case dualVideo = "Video doble"            // dualvideo/DualVideoRecordModule
    case vlog = "Vlog"                        // VlogViewModel / FilmDream

    var id: String { rawValue }

    static let carousel: [CaptureMode] = [.night, .portrait, .photo, .video]
    /// "Más": solo los modos con entidad propia. Las variantes (video nocturno, estable,
    /// retrato de video, paneo cinemático, 48 MP, Superluna y las larga exposición) son
    /// opciones dentro de su modo (ver `family`), como en MIUI.
    static let more: [CaptureMode] = [.panorama, .photosphere, .slowMotion, .timelapse, .ambilight,
                                      .macro, .magicZoom, .pixelHDR, .parallelWorld, .timeFreeze, .clone,
                                      .dualVideo, .vlog]

    /// Modo que se ve elegido en el carrusel o en "Más" (las variantes viven adentro de otro modo).
    var family: CaptureMode {
        switch self {
        case .nightVideo, .pixelStable, .pixelBokeh, .cinematicPan: return .video
        case .highRes: return .photo
        case .superMoon: return .night
        case .longExposure, .slowShutter, .exposureDelay: return .ambilight
        default: return self
        }
    }

    /// Estilos de Video (MIUI: botones de la barra de Video en vez de modos sueltos).
    static let videoStyles: [CaptureMode] = [.video, .pixelStable, .pixelBokeh, .cinematicPan]

    /// Nombre corto del estilo de Video, para quien no sabe de video.
    var videoStyleName: String {
        switch self {
        case .pixelStable: return "Súper estable"
        case .pixelBokeh: return "Fondo desenfocado"
        case .cinematicPan: return "Paneo suave (cámara lenta ½)"
        default: return "Normal"
        }
    }

    var videoStyleIcon: String {
        switch self {
        case .pixelStable: return "gyroscope"
        case .pixelBokeh: return "camera.aperture"
        case .cinematicPan: return "video.badge.waveform"
        default: return "video"
        }
    }

    /// Submodos de Larga exposición (MIUI: una lista de escenas dentro del modo).
    static let longExposureVariants: [CaptureMode] = [.longExposure, .slowShutter, .exposureDelay]

    var longExposureName: String {
        switch self {
        case .longExposure: return "Desenfoque de movimiento (foto HDR+)"
        case .slowShutter: return "Video con estela"
        case .exposureDelay: return "Timelapse de estelas"
        default: return rawValue
        }
    }

    /// Modos de Xiaomi que procesa XiaomiEngine (visor con el efecto en vivo).
    var isXiaomiEffect: Bool {
        [.ambilight, .slowShutter, .exposureDelay, .parallelWorld, .timeFreeze, .clone, .vlog].contains(self)
    }

    enum Pipeline { case raw, movie, frames, stitch }

    var pipeline: Pipeline {
        switch self {
        case .night, .portrait, .photo, .longExposure, .highRes, .macro, .superMoon: return .raw
        case .video, .slowMotion, .cinematicPan: return .movie
        case .timelapse, .nightVideo, .magicZoom, .pixelHDR, .pixelStable, .pixelBokeh, .ambilight, .slowShutter,
             .exposureDelay, .parallelWorld, .timeFreeze, .clone, .dualVideo, .vlog: return .frames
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
        case .ambilight: return "sparkles"
        case .slowShutter: return "figure.run"
        case .exposureDelay: return "car.rear.and.tire.marks"
        case .parallelWorld: return "rectangle.split.1x2"
        case .timeFreeze: return "pause.circle"
        case .clone: return "person.2"
        case .superMoon: return "moon.circle"
        case .dualVideo: return "rectangle.inset.topright.filled"
        case .vlog: return "film.stack"
        }
    }

    var detail: String {
        switch self {
        case .panorama: return "Girá despacio de izquierda a derecha."
        case .photosphere: return "Apuntá en todas direcciones: se captura sola."
        case .slowMotion: return "Graba a 120/240 fps y guarda el video ralentizado."
        case .timelapse: return "Cámara rápida (Xiaomi): ×4 a ×1800, con tope de duración opcional."
        case .longExposure: return "Desenfoca lo que se mueve (agua, autos) con el fondo nítido."
        case .highRes: return "Foto de máxima resolución del sensor."
        case .macro: return "Enfoque cercano con la ultra gran angular."
        case .nightVideo: return "Video nocturno: junta la luz de varios cuadros seguidos y les saca el ruido (como el Video nocturno de Pixel). El visor ya muestra cómo va a quedar; arriba elegís el brillo."
        case .cinematicPan: return "Paneos muy suaves y a mitad de velocidad."
        case .magicZoom: return "Efecto vértigo, en horizontal o en vertical (las franjas de cine se eligen arriba y van en horizontal): la cara queda igual y el fondo se acerca. Empezá cerca, grabá y caminá despacio hacia atrás (o empezá con 2× y caminá hacia adelante)."
        case .pixelHDR: return "Video HDR con el tono de Pixel: graba en Apple Log (iPhone 15 Pro o posterior) y lo pasa a HDR con la curva de Pixel 10. El visor se ve plano; el video final no."
        case .pixelStable: return "Estabilización de Pixel 10: usa el giroscopio y mira unos cuadros hacia adelante para que la imagen quede quieta y los paneos salgan suaves. Recorta un poco el borde."
        case .pixelBokeh: return "Fondo desenfocado en video, como el de Pixel 10: usa la profundidad de la cámara (o la silueta de la persona) y sigue el foco con suavidad. Se ve en vivo; arriba elegís la intensidad y ves qué detecta; tocá la pantalla para elegir qué queda nítido."
        case .ambilight: return "Larga exposición de Xiaomi: elegí la escena arriba (gente en movimiento, tráfico, agua sedosa, estelas de luz, cielo mágico o rastro de estrellas). Tocá para empezar y otra vez para terminar; se ve cómo se va formando. Mejor con trípode."
        case .slowShutter: return "Obturador lento: lo que se mueve deja estela en el video. Filmá algo que cruce toda la pantalla."
        case .exposureDelay: return "Exposición retardada: timelapse de exposición larga (un cuadro cada 10 s, ×300). Las luces de los autos quedan como estelas. Usá trípode."
        case .parallelWorld: return "Mundo paralelo: la escena se refleja como en un espejo. Arriba elegís si el reflejo es vertical u horizontal."
        case .timeFreeze: return "Congelar tiempo: tocá «Congelar» para dejar quieta a la persona en ese momento (hasta 4) mientras el video sigue, o congelá el fondo y que solo se mueva la persona."
        case .clone: return "Clon: en foto, cada toque del obturador agrega a la persona donde esté (hasta 4) y «Guardar» une todo. En video, la persona aparece repetida con retraso."
        case .superMoon: return "Superluna: zoom al máximo y exposición para la luna (como la escena Luna de Xiaomi), con ráfaga HDR+. Apoyá el teléfono."
        case .dualVideo: return "Video doble: graba con la cámara de atrás y la frontal a la vez (la frontal en un recuadro)."
        case .vlog: return "Vlog: cada toque graba un clip corto; con «Unir» se juntan con fundidos en un solo video."
        default: return ""
        }
    }
}

/// Escenas de Exposición prolongada de Xiaomi (AmbilightEngine.SCENE_MODE_*), en el orden
/// de la lista (ComponentConfigAmbilight.getSceneModeByIndex) y con la exposición de
/// AmbilightModule.updateExposureParameters (tiempo fijo, compensación y fps máximos).
enum AmbilightScene: Int, CaseIterable, Identifiable, Codable {
    case crowdMoving = 4, trafficLight = 0, silkyWater = 1, lightTrack = 2, magicStar = 5, starTrack = 3
    var id: Int { rawValue }
    var label: String {
        switch self {
        case .crowdMoving: return "Gente en movimiento"
        case .trafficLight: return "Tráfico"
        case .silkyWater: return "Agua sedosa"
        case .lightTrack: return "Estelas de luz"
        case .magicStar: return "Cielo mágico"
        case .starTrack: return "Rastro de estrellas"
        }
    }
    var icon: String {
        switch self {
        case .crowdMoving: return "person.3"
        case .trafficLight: return "car"
        case .silkyWater: return "water.waves"
        case .lightTrack: return "scribble"
        case .magicStar: return "sparkles"
        case .starTrack: return "moon.stars"
        }
    }
    /// Tiempo de exposición fijo (s) o nil = automático.
    var exposure: Double? {
        switch self {
        case .trafficLight: return 0.05
        case .lightTrack: return 1.0 / 3.0
        default: return nil
        }
    }
    /// ISO fijo de Xiaomi (0 = automático).
    var iso: Float { self == .lightTrack ? 50 : 0 }
    /// Compensación de exposición (EV).
    var ev: Float { self == .trafficLight ? -1.5 : 0 }
    /// fps máximo del rango que pide Xiaomi (lo bajo deja exponer más con poca luz).
    var fps: Int {
        switch self {
        case .trafficLight: return 2
        case .silkyWater: return 3
        case .lightTrack: return 4
        case .starTrack: return 6
        case .crowdMoving: return 1
        case .magicStar: return 5
        }
    }
}

/// Velocidad del timelapse (GCam: auto, 5×, 10×, 30×, 120×).
/// Con las de Cámara rápida de Xiaomi (FastMotionConstant: intervalo en ms = velocidad × 33,3).
enum TimelapseSpeed: Int, CaseIterable, Identifiable, Codable {
    case x4 = 4, x5 = 5, x10 = 10, x15 = 15, x30 = 30, x60 = 60, x90 = 90, x120 = 120, x150 = 150,
         x300 = 300, x450 = 450, x600 = 600, x900 = 900, x1800 = 1800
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

    /// Nombre para quien no sabe de video (lo de GCam entre paréntesis).
    var label: String {
        switch self {
        case .off: return "Apagada"
        case .standard: return "Normal"
        case .cinematic: return "Suave, para paneos (Cinemática)"
        case .active: return "Fuerte, para caminar (Activa)"
        case .locked: return "Fija, como trípode (Bloqueada)"
        }
    }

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
    /// Cámara rápida: tope de duración en minutos (0 = sin tope; FAST_MOTION_DURATION_*).
    var timelapseMinutes = 0
    /// Escena de Exposición prolongada.
    var ambilightScene: AmbilightScene = .crowdMoving
    /// Congelar tiempo: congela el fondo (true) o a la persona (false).
    var freezeBackground = false
    /// Clon: video (true) o foto (false).
    var cloneVideo = false
    /// Mundo paralelo: espejo horizontal (izquierda/derecha) en vez de vertical.
    var mirrorHorizontal = false

    static let timelapseMinuteSteps = [0, 10, 20, 30, 40, 50, 60, 80, 100, 120, 160, 200, 240]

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
        timelapseMinutes = (try? c.decodeIfPresent(Int.self, forKey: .timelapseMinutes)) ?? timelapseMinutes
        ambilightScene = (try? c.decodeIfPresent(AmbilightScene.self, forKey: .ambilightScene)) ?? ambilightScene
        freezeBackground = (try? c.decodeIfPresent(Bool.self, forKey: .freezeBackground)) ?? freezeBackground
        cloneVideo = (try? c.decodeIfPresent(Bool.self, forKey: .cloneVideo)) ?? cloneVideo
        mirrorHorizontal = (try? c.decodeIfPresent(Bool.self, forKey: .mirrorHorizontal)) ?? mirrorHorizontal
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
