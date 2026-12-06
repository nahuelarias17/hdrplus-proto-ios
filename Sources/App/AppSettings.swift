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
    /// Obturador silencioso (opcional para no perder lo guardado antes).
    var muteShutter: Bool?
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

