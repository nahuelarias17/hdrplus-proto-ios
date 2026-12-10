import Foundation

/// Opciones de la app (las de la pantalla de configuración de GCam). Se guardan
/// entre sesiones.
struct AppSettings: Codable, Equatable {
    enum Grid: String, Codable, CaseIterable, Identifiable {
        case none = "Ninguna", thirds = "3 × 3", fourths = "4 × 4", golden = "Proporción áurea"
        var id: String { rawValue }
    }

    enum Aspect: String, Codable, CaseIterable, Identifiable {
        case full = "3:4", wide = "9:16", square = "1:1"
        var id: String { rawValue }
        /// Ancho/alto de la foto vertical (0 = la del sensor).
        var value: Float {
            switch self {
            case .full: return 0
            case .wide: return 9.0 / 16.0
            case .square: return 1
            }
        }
    }

    var grid: Grid = .none
    var showLevel = true
    var timer = 0                    // segundos: 0, 3, 10
    var aspect: Aspect = .full
    var saveRAW = false
    var saveLocation = false
    var volumeShutter = true
    var mirrorFront = true
    var manualFocusControl = false
    var useFront = false
    var video = VideoSettings()
    /// Config XML de GCam activa (nombre del archivo en Documents/xml_configs).
    var xmlConfig: String?
    /// Perfil elegido dentro de la config (AGC p0/p1…, LMC normal/HSL/LDR).
    var xmlProfile: Int?
    /// Ajustes de imagen elegidos por el usuario (se guardan entre sesiones).
    var look: LookPrefs?
    /// Botones rápidos estilo LMC (opcional para no perder lo guardado antes).
    var lmc: LMCButtons?
    /// Prefijos, vibración y marca de agua.
    var outputPrefs: OutputPrefs?
    var output: OutputPrefs {
        get { outputPrefs ?? OutputPrefs() }
        set { outputPrefs = newValue }
    }
    /// Cuadros, exposición, calidad, antibanding y ruido por modo.
    var processing: ProcessingPrefs?
    /// Obturador silencioso (opcional para no perder lo guardado antes).
    var muteShutter: Bool?
    /// Noche automática en Foto y Retrato (opcional para no perder lo guardado).
    var autoNight: Bool?
    /// Retrato llevado al look medido en las fotos del Redmi Note 8 Pro con MGC.
    /// Tono local con las curvas de libgcam MGC 6.1 (necesita mgc_tone_base.bin del pack).
    var mgcToneReal: Bool?
    var mgcTone: Bool {
        get { mgcToneReal ?? true }
        set { mgcToneReal = newValue }
    }
    var matchRN8P: Bool?
    var rn8pLook: Bool {
        get { matchRN8P ?? true }
        set { matchRN8P = newValue }
    }
    /// Macro: teleobjetivo (fondo desenfocado de verdad) y desenfoque del fondo por software.
    var macroTeleLens: Bool?
    var macroBlur: Bool?
    var macroTele: Bool {
        get { macroTeleLens ?? true }
        set { macroTeleLens = newValue }
    }
    var macroBokeh: Bool {
        get { macroBlur ?? true }
        set { macroBlur = newValue }
    }
    /// AI de sujetos en el visor (caras, personas y mascotas para foco y exposición).
    var aiSubjects: Bool?
    var subjectAI: Bool {
        get { aiSubjects ?? true }
        set { aiSubjects = newValue }
    }
    /// Cámara AI de MIUI: escena en el botón AI y su filtro en Foto.
    var aiSceneMIUI: Bool?
    var sceneAI: Bool {
        get { aiSceneMIUI ?? true }
        set { aiSceneMIUI = newValue }
    }
    /// Verde de la escena Plantas/Bichos: natural (MIUI), vivo (Universal Click) o profundo.
    var plantGreenStyle: String?
    var plantGreen: PlantGreen {
        get { PlantGreen(rawValue: plantGreenStyle ?? "") ?? .vivid }
        set { plantGreenStyle = newValue.rawValue }
    }
    var nightAuto: Bool {
        get { autoNight ?? true }
        set { autoNight = newValue }
    }
    var shutterMuted: Bool {
        get { muteShutter ?? false }
        set { muteShutter = newValue }
    }
    var buttons: LMCButtons {
        get { lmc ?? LMCButtons() }
        set { lmc = newValue }
    }

    struct LookPrefs: Codable, Equatable {
        var portraitBlur: Float
        var portraitMinBlur: Float
        var saturation: Float
        var clarity: Float
        var sharpen: Float
        var portraitAuto: Bool?
    }

    private static let key = "app.settings.v1"

    static func load() -> AppSettings {
        guard let d = UserDefaults.standard.data(forKey: key),
              let s = try? JSONDecoder().decode(AppSettings.self, from: d) else { return AppSettings() }
        return s
    }

    func save() {
        if let d = try? JSONEncoder().encode(self) { UserDefaults.standard.set(d, forKey: Self.key) }
    }
}


/// Opciones de procesado que se guardan entre sesiones (cuadros, exposición,
/// calidad, antibanding y modelo de ruido por modo).
struct ProcessingPrefs: Codable, Equatable {
    var framesPhoto = 8
    var framesNight = 15
    var framesPortrait = 8
    var astroMaxFrames = 300
    var maxPhotoMs = 33.3
    var maxNightMs = 250.0
    var evPhoto: Float = 0
    var evNight: Float = 0
    var evPortrait: Float = 0
    var evAstro: Float = 0
    var qualityPhoto = 0
    var qualityNight = 0
    var qualityPortrait = 0
    var antibanding: Antibanding = .auto
    var noiseScale: Float = 1
    var manualNoise: ManualNoise?
    var shadowBoost3: Float = 3

    init() {}

    init(_ t: Tuning) {
        framesPhoto = t.burstCount
        framesNight = t.nightFrameCount
        framesPortrait = t.portraitFrameCount
        astroMaxFrames = t.astroMaxFrames
        maxPhotoMs = t.maxHandheldExposureMs
        maxNightMs = t.nightHandheldMaxMs
        evPhoto = t.evPhoto
        evNight = t.evNight
        evPortrait = t.evPortrait
        evAstro = t.evAstro
        qualityPhoto = t.qualityPhoto
        qualityNight = t.qualityNight
        qualityPortrait = t.qualityPortrait
        antibanding = t.antibanding
        noiseScale = t.noiseScale
        manualNoise = t.manualNoise
        shadowBoost3 = t.maxShadowBoostEV
    }

    func apply(to t: inout Tuning) {
        t.burstCount = framesPhoto
        t.nightFrameCount = framesNight
        t.portraitFrameCount = framesPortrait
        t.astroMaxFrames = astroMaxFrames
        t.maxHandheldExposureMs = maxPhotoMs
        t.maxExposureMs = max(t.maxExposureMs, maxPhotoMs)
        t.nightHandheldMaxMs = maxNightMs
        t.evPhoto = evPhoto
        t.evNight = evNight
        t.evPortrait = evPortrait
        t.evAstro = evAstro
        t.qualityPhoto = qualityPhoto
        t.qualityNight = qualityNight
        t.qualityPortrait = qualityPortrait
        t.antibanding = antibanding
        t.noiseScale = noiseScale
        t.manualNoise = manualNoise
        t.maxShadowBoostEV = shadowBoost3
    }
}

extension ProcessingPrefs {
    /// Tolerante: lo que falte queda con el valor por defecto.
    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func get<T: Decodable>(_ k: CodingKeys, _ d: T) -> T { (try? c.decodeIfPresent(T.self, forKey: k)) ?? d }
        framesPhoto = get(.framesPhoto, framesPhoto)
        aiSubjects = get(.aiSubjects, aiSubjects)
        aiSceneMIUI = get(.aiSceneMIUI, aiSceneMIUI)
        plantGreenStyle = get(.plantGreenStyle, plantGreenStyle)
        framesNight = get(.framesNight, framesNight)
        framesPortrait = get(.framesPortrait, framesPortrait)
        astroMaxFrames = get(.astroMaxFrames, astroMaxFrames)
        maxPhotoMs = get(.maxPhotoMs, maxPhotoMs)
        maxNightMs = get(.maxNightMs, maxNightMs)
        evPhoto = get(.evPhoto, evPhoto)
        evNight = get(.evNight, evNight)
        evPortrait = get(.evPortrait, evPortrait)
        evAstro = get(.evAstro, evAstro)
        qualityPhoto = get(.qualityPhoto, qualityPhoto)
        qualityNight = get(.qualityNight, qualityNight)
        qualityPortrait = get(.qualityPortrait, qualityPortrait)
        antibanding = get(.antibanding, antibanding)
        noiseScale = get(.noiseScale, noiseScale)
        manualNoise = (try? c.decodeIfPresent(ManualNoise.self, forKey: .manualNoise)) ?? nil
        // Clave nueva: el tope pasó de 2 a 3 EV; el valor viejo guardado no se arrastra.
        shadowBoost3 = get(.shadowBoost3, shadowBoost3)
    }
}

/// Estilos de verde para la escena Plantas (un solo desplegable en Config).
enum PlantGreen: String, CaseIterable, Identifiable {
    case natural, vivid, deep
    var id: String { rawValue }
    var label: String {
        switch self {
        case .natural: return "Natural (MIUI)"
        case .vivid: return "Vivo (Universal Click)"
        case .deep: return "Profundo (oscuro, verde azulado)"
        }
    }
    var lut: String {
        switch self {
        case .natural: return "A-GREEN_PLANTS.png"
        case .vivid: return "A-GREEN_PLANTS_ICAM.png"
        case .deep: return "A-GREEN_DEEP_ICAM.png"
        }
    }
}
