import Foundation

/// Cámara AI de MIUI (AiSceneManager / AiSceneModeConstant de MiuiCamera): la
/// cámara reconoce la escena cada ~300 ms (setASDPeriod 300), el botón AI de la
/// barra de arriba cambia a su ícono (FragmentTopConfig.setAiSceneImageLevel) y, en
/// el modo Foto, se aplica el filtro de la escena (LUT `A-<ESCENA>.png` de
/// assets/filter/basic/aiscene, 16³ en PNG de 64×64).
///
/// Lo que hace MIUI por escena (realConsumeAiSceneResult), copiado tal cual:
/// - Documento, auto y edificio: nitidez +1 nivel (setSharpness, tope 6).
/// - Persona (AI 3.0): solo el ícono, sin filtro.
/// - Contraluz (HDR): solo el ícono.
/// - Torre, escultura, luna y DNI: ícono sin filtro.
/// - El resto: ícono + filtro. Sin filtro en Retrato ni con la frontal, y un filtro
///   elegido por el usuario (acá: la LUT de la config) gana sobre el de la AI.
///
/// El reconocedor de MIUI es nativo (libmialgo ASD, no viene en el APK): acá lo
/// hace Vision (`VNClassifyImageRequest` + los sujetos de SubjectDetector) y se
/// traducen sus etiquetas a las escenas de MIUI.
enum AIScene: Int, CaseIterable {
    case doc = 1, flower = 2, food = 3, ppt = 4, sky = 5, sunriseSunset = 6, cat = 7, dog = 8
    case greenPlants = 9, night = 10, snow = 11, sea = 12, autumn = 13, candlelight = 14, car = 15
    case grass = 16, mapleLeaves = 17, succulent = 18, building = 19, city = 20, cloud = 21
    case overcast = 22, backlight = 23, human = 25, jewelry = 26, buddha = 27, cow = 28, curry = 29
    case motorbike = 30, temple = 31, beach = 32, tower = 34, moon = 35, sculpture = 37
    /// Bichos (insectos, arañas, mariposas): no está en MIUI, pedido del usuario.
    case insect = 38

    var name: String {
        switch self {
        case .doc: return "Documento"
        case .flower: return "Flores"
        case .food: return "Comida"
        case .ppt: return "Pantalla"
        case .sky: return "Cielo"
        case .sunriseSunset: return "Atardecer"
        case .cat: return "Gato"
        case .dog: return "Perro"
        case .greenPlants: return "Plantas"
        case .night: return "Noche"
        case .snow: return "Nieve"
        case .sea: return "Agua"
        case .autumn: return "Otoño"
        case .candlelight: return "Velas"
        case .car: return "Auto"
        case .grass: return "Pasto"
        case .mapleLeaves: return "Hojas"
        case .succulent: return "Suculenta"
        case .building: return "Edificio"
        case .city: return "Ciudad"
        case .cloud: return "Nubes"
        case .overcast: return "Nublado"
        case .backlight: return "Contraluz"
        case .human: return "Persona"
        case .jewelry: return "Joyas"
        case .buddha: return "Buda"
        case .cow: return "Vaca"
        case .curry: return "Curry"
        case .motorbike: return "Moto"
        case .temple: return "Templo"
        case .beach: return "Playa"
        case .tower: return "Torre"
        case .moon: return "Luna"
        case .sculpture: return "Escultura"
        case .insect: return "Bichos"
        }
    }

    /// Ícono del botón AI (SF Symbols, en lugar de los ic_ai_scene_* de MIUI).
    var symbol: String {
        switch self {
        case .doc: return "doc.text"
        case .flower, .succulent: return "camera.macro"
        case .food, .curry: return "fork.knife"
        case .ppt: return "display"
        case .sky: return "sun.max"
        case .sunriseSunset: return "sunset"
        case .cat: return "cat"
        case .dog: return "dog"
        case .greenPlants, .grass: return "leaf"
        case .night: return "moon.stars"
        case .snow: return "snowflake"
        case .sea: return "water.waves"
        case .autumn, .mapleLeaves: return "leaf.fill"
        case .candlelight: return "flame"
        case .car: return "car"
        case .building: return "building"
        case .city: return "building.2"
        case .cloud: return "cloud"
        case .overcast: return "cloud.fill"
        case .backlight: return "sun.haze"
        case .human: return "person"
        case .jewelry: return "sparkles"
        case .buddha, .temple: return "building.columns"
        case .cow: return "pawprint"
        case .motorbike: return "bicycle"
        case .beach: return "beach.umbrella"
        case .tower: return "antenna.radiowaves.left.and.right"
        case .moon: return "moon"
        case .sculpture: return "figure.stand"
        case .insect: return "ladybug.fill"
        }
    }

    /// Filtro de MIUI (nombre del PNG). nil = esa escena no lleva filtro.
    var lut: String? {
        switch self {
        case .human, .backlight, .tower, .moon, .sculpture: return nil
        case .doc: return "A-DOC.png"
        case .flower: return "A-FLOWER_ICAM.png"   // filtros iCam (receta Lightroom, en la app)
        case .food: return "A-FOOD_ICAM.png"
        case .ppt: return "A-PPT.png"
        case .sky: return "A-SKY_ICAM.png"
        case .sunriseSunset: return "A-SUNSET_ICAM.png"
        case .cat: return "A-CAT.png"
        case .dog: return "A-DOG.png"
        // Verde de la config "Universal Click" (LMC R17): verdes ×1,35 sin ir a amarillo y
        // curva −7/+21, sobre el filtro de MIUI. Si no está, se usa el de MIUI.
        case .greenPlants: return "A-GREEN_PLANTS_ICAM.png"
        case .night: return "A-NIGHT.png"
        case .snow: return "A-SNOW_ICAM.png"
        case .sea: return "A-BEACH_ICAM.png"
        case .autumn: return "A-AUTUMN.png"
        case .candlelight: return "A-CANDLELIGHT.png"
        case .car: return "A-CAR.png"
        case .grass: return "A-GRASS.png"
        case .mapleLeaves: return "A-MAPLE_LEAVES.png"
        case .succulent: return "A-SUCCULENT.png"
        case .building: return "A-BUILDING.png"
        case .city: return "A-CITY_ICAM.png"
        case .cloud: return "A-SKY_ICAM.png"
        case .overcast: return "A-OVERCAST.png"
        case .jewelry: return "A-JEWELRY.png"
        case .buddha: return "A-BUDDHA.png"
        case .cow: return "A-COW.png"
        case .curry: return "A-FOOD_ICAM.png"
        case .motorbike: return "A-MOTORBIKE.png"
        case .temple: return "A-TEMPLE.png"
        case .beach: return "A-BEACH_ICAM.png"
        // Bichos: el verde de plantas (suelen estar sobre hojas o flores).
        case .insect: return "A-GREEN_PLANTS_ICAM.png"
        }
    }

    /// MIUI sube un nivel la nitidez (de 0…6) en documento, auto y edificio.
    var sharpenBoost: Bool { self == .doc || self == .car || self == .building }

    /// Palabras de las etiquetas de Vision (partes separadas por "_") para cada
    /// escena. Orden = prioridad (lo más específico primero).
    private static let words: [(AIScene, Set<String>)] = [
        (.sunriseSunset, ["sunset", "sunrise", "dusk", "dawn"]),
        (.moon, ["moon"]),
        (.snow, ["snow", "snowman", "ski", "skiing"]),
        (.doc, ["document", "text", "receipt", "paper", "handwriting", "book", "menu", "letter", "newspaper"]),
        (.ppt, ["screen", "monitor", "presentation", "projector", "whiteboard", "television", "computer"]),
        (.curry, ["curry"]),
        (.food, ["food", "dish", "meal", "dessert", "fruit", "vegetable", "pizza", "cake", "bread", "salad",
                 "burger", "hamburger", "pasta", "sushi", "soup", "sandwich", "steak", "noodles", "breakfast"]),
        (.insect, ["insect", "bug", "butterfly", "bee", "ant", "beetle", "ladybug", "dragonfly", "spider",
                   "moth", "caterpillar", "grasshopper", "cricket", "fly", "mosquito", "wasp", "cockroach",
                   "arachnid", "invertebrate", "snail", "worm", "cicada", "mantis"]),
        (.succulent, ["succulent", "cactus"]),
        (.flower, ["flower", "blossom", "rose", "tulip", "sunflower", "daisy", "orchid", "bouquet", "lily"]),
        (.mapleLeaves, ["maple"]),
        (.autumn, ["autumn"]),
        (.grass, ["grass", "lawn", "meadow"]),
        (.greenPlants, ["plant", "plants", "foliage", "leaf", "leaves", "tree", "forest", "bush", "shrub", "houseplant",
                        "jungle", "garden", "fern", "vine", "ivy", "moss", "herb", "potted", "bonsai", "greenery"]),
        (.jewelry, ["jewelry", "necklace", "bracelet", "earring", "earrings", "gemstone", "diamond"]),
        (.candlelight, ["candle", "candles", "candlelight"]),
        (.buddha, ["buddha"]),
        (.temple, ["temple", "church", "shrine", "pagoda", "mosque", "cathedral", "chapel"]),
        (.tower, ["tower", "lighthouse"]),
        (.sculpture, ["sculpture", "statue", "monument"]),
        (.cow, ["cow", "cattle", "bull", "calf"]),
        (.motorbike, ["motorcycle", "motorbike", "scooter", "moped"]),
        (.car, ["car", "automobile", "vehicle", "truck", "bus", "van", "suv"]),
        (.beach, ["beach", "sand", "shore", "coast"]),
        (.sea, ["ocean", "sea", "lake", "water", "waterfall", "river", "underwater", "pool"]),
        (.city, ["cityscape", "city", "street", "downtown", "skyline", "urban"]),
        (.building, ["building", "house", "skyscraper", "architecture", "bridge", "structure"]),
        (.overcast, ["overcast", "fog", "foggy", "haze", "mist"]),
        (.cloud, ["cloud", "clouds", "cloudy"]),
        (.sky, ["sky", "blue_sky"]),
    ]

    /// Escena según las etiquetas de Vision (identificador, confianza), la mejor
    /// que pasa el umbral; nil = ninguna (el botón AI queda sin escena).
    static func classify(_ labels: [(String, Float)], threshold: Float = 0.35) -> AIScene? {
        var best: (AIScene, Float)?
        // Cielo, nubes y nublado son fondo: solo mandan si no hay otra escena (ej. una
        // planta delante del cielo usa el filtro de plantas aunque el cielo tenga más confianza).
        let background: Set<AIScene> = [.sky, .cloud, .overcast]
        var bestBackground: (AIScene, Float)?
        for (id, conf) in labels {
            let parts = Set(id.lowercased().split(separator: "_").map(String.init))
            guard let scene = words.first(where: { !$0.1.isDisjoint(with: parts) })?.0 else { continue }
            // Plantas, flores y bichos: Vision les da poca confianza (reparte entre muchas
            // etiquetas de vegetación) y antes no pasaban el umbral; ahora alcanza con 0,2.
            let lowBar: Set<AIScene> = [.greenPlants, .flower, .succulent, .grass, .insect]
            guard conf >= (lowBar.contains(scene) ? min(threshold, 0.2) : threshold) else { continue }
            // Entre etiquetas de la misma confianza manda la más específica (orden de `words`).
            if background.contains(scene) {
                if bestBackground == nil || conf > bestBackground!.1 { bestBackground = (scene, conf) }
            } else if best == nil || conf > best!.1 { best = (scene, conf) }
        }
        return (best ?? bestBackground)?.0
    }
}
