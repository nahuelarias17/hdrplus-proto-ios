import Combine
import AVFoundation
import CoreLocation
import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Estado de una toma que se comparte con la cola de proceso.
final class ShotState: @unchecked Sendable {
    var error: Error?
    var firstDNG: Data?
    /// El usuario la descartó durante la captura.
    var discarded = false
    /// El obturador ya se liberó: la foto se procesa por detrás (como GCam).
    var released = false
    /// Tiempos para el registro: obturador, fin de la ráfaga.
    var started = Date()
    var captured: Date?

    /// DNG entregados por la cámara que esperan en la cola de proceso. Si el pipeline
    /// es más lento que la ráfaga se acumulan (cada uno ~24 MB a 12 MP): el máximo
    /// va al log para ver cuánto pesa la cola en el pico de memoria.
    private let lock = NSLock()
    private var queued = 0
    private var queuedBytes = 0
    private(set) var maxQueued = 0
    private(set) var maxQueuedBytes = 0

    func enqueue(_ bytes: Int) {
        lock.lock(); defer { lock.unlock() }
        queued += 1; queuedBytes += bytes
        maxQueued = max(maxQueued, queued); maxQueuedBytes = max(maxQueuedBytes, queuedBytes)
    }

    func dequeue(_ bytes: Int) {
        lock.lock(); defer { lock.unlock() }
        queued -= 1; queuedBytes -= bytes
    }

    /// Resumen para el log; deja el máximo de la cola como referencia para la toma siguiente.
    var queueSummary: String {
        lock.lock(); defer { lock.unlock() }
        Self.statsLock.lock(); Self.lastQueue = maxQueuedBytes; Self.statsLock.unlock()
        return "cola máx \(maxQueued) DNG (\(PipelineTelemetry.mb(UInt64(maxQueuedBytes))))"
    }

    private static let statsLock = NSLock()
    private static var lastQueue = 0
    /// Bytes máximos de DNG en espera en la última toma terminada.
    static var lastQueueBytes: Int {
        statsLock.lock(); defer { statsLock.unlock() }
        return lastQueue
    }
}

/// Miniatura para el botón de la galería: decodifica solo ~256 px con ImageIO en vez
/// de la foto entera (un UIImage de 48 MP quedaba residente: ~190 MB).
func galleryThumbnail(_ data: Data?, maxPixel: Int = 256) -> UIImage? {
    guard let data, let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    let opts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixel,
    ]
    guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
    return UIImage(cgImage: cg)
}

@MainActor
final class AppModel: ObservableObject {
    @Published var busy = false {
        didSet { livePortrait.freeze(busy && mode == .portrait); if !busy { capturePreview = nil; captureLeft = nil; canStopCapture = false; stoppingCapture = false; currentShot = nil } }
    }
    /// Astro/Noche: lo fusionado hasta ahora, que se va mostrando mientras captura (como GCam).
    @Published var capturePreview: UIImage?
    /// Duración estimada de la toma de Noche/Astro para el obturador (jbq.o → sjq.s(duration)).
    @Published var shotSeconds: Double?
    /// Durante la captura: segundos que faltan y avance 0…1 (jbq.p(duration, progreso)).
    @Published var captureLeft: (seconds: Double, progress: Double)?
    @Published var message = ""
    @Published var lastImage: UIImage?
    /// Fotos ya capturadas que se están procesando por detrás.
    @Published var processingShots = 0
    private var shutterAt = Date()
    /// Vigía de la toma: si la cámara no entrega nada en 20 s, se libera el obturador.
    private var shotProgressAt = Date()
    private var shotWatchSerial = 0

    /// La cámara a veces no responde (foto de profundidad o ráfaga que nunca vuelve, sesión
    /// cortada al salir de la app): sin esto el obturador y Config quedaban bloqueados para siempre.
    private func armShotWatchdog() {
        shotWatchSerial += 1
        let serial = shotWatchSerial
        shotProgressAt = Date()
        Task { @MainActor [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self, self.busy, self.shotWatchSerial == serial else { return }
                if Date().timeIntervalSince(self.shotProgressAt) > 20 {
                    ShotLog.write("TRABADO: la cámara no entregó la toma en 20 s; se libera el obturador y se reinicia la cámara")
                    self.currentShot?.discarded = true
                    self.endFlash()
                    self.busy = false
                    self.message = "La cámara no respondió: probá de nuevo"
                    self.camera.suspend()
                    self.camera.resume()
                    return
                }
            }
        }
    }
    @Published var report = ""
    @Published var tuning = Tuning() {
        didSet {
            motion.threshold = tuning.tripodSpeedRadPerSec
            let look = AppSettings.LookPrefs(portraitBlur: tuning.portraitBlur, portraitMinBlur: tuning.portraitMinBlur,
                                             saturation: tuning.lookSaturation, clarity: tuning.lookClarity,
                                             sharpen: tuning.sharpenGlobalScale,
                                             portraitAuto: tuning.portraitBlurAuto)
            if settings.look != look { settings.look = look }
            let proc = ProcessingPrefs(tuning)
            if settings.processing != proc { settings.processing = proc }
            livePortrait.update(tuning: tuning)
            nightPreview?.update(tuning: tuning)
        }
    }
    @Published var settings = AppSettings.load() {
        didSet { settingsChanged(from: oldValue) }
    }
    @Published var cameraStatus = ""
    @Published var cameraReady = false
    @Published var isRecording = false
    @Published var onTripod = false
    @Published var roll: Double = 0
    /// Configuración abierta: se pausan las actualizaciones continuas del visor.
    var settingsOpen = false
    @Published var recordSeconds = 0
    @Published var countdown: Int?
    @Published var stitchCount = 0
    @Published var focusPoint: CGPoint?
    /// AI de sujetos: recuadros del visor (en pantalla) y el sujeto seguido.
    @Published var subjectBoxes: [SubjectBox] = []
    private var lastSubjects: [SubjectDetector.Subject] = []
    private var trackedSubject: Int?
    /// Sujeto seguido perdido: tipo, último punto y hasta cuándo se lo busca
    /// (MIUI: "re-identificación", lo reconoce si sale del cuadro y vuelve).
    private var trackedKind: SubjectDetector.Kind?
    private var lastTrackPoint: CGPoint?
    private var lastResnap = Date.distantPast
    private var searchUntil: Date?
    /// Cámara AI de MIUI: escena actual (con histéresis) y últimas etiquetas de Vision.
    @Published var aiScene: AIScene?
    private var sceneCandidate: AIScene?
    private var sceneVotes = 0
    private var lastSceneLabels: [(String, Float)] = []
    /// Capa del visor (la da CameraPreview) para pasar coordenadas de dispositivo a pantalla.
    weak var previewLayer: AVCaptureVideoPreviewLayer?
    @Published var exposureBias: Float = 0 {
        didSet {
            camera.setExposureBias(exposureBias)
            if focusPoint != nil { scheduleFocusHide() }
        }
    }
    @Published var manualFocus: Float = 0.5
    @Published var manualFocusOn = false
    @Published var zoom: CGFloat = 1
    /// Zoom mágico grabando: se muestra el resultado real (no nil = activo; true = dado vuelta).
    @Published var dollyFlip: Bool?
    /// Zoom mágico grabando en vertical (cuadro ya derecho, sin franjas).
    @Published var dollyUpright = false
    private var dollyPortrait = false
    let dollySink = DollyPreviewSink()
    /// Retrato: el visor muestra el desenfoque en vivo.
    let livePortrait = LivePortrait()
    /// Retrato de video de Pixel: el visor muestra el desenfoque en vivo.
    private(set) var bokehLive: PixelBokehLive?
    @Published var bokehLiveOn = false
    @Published var bokehState: PixelVideoBokeh.State?
    @Published var bokehManualFocus = false
    @Published var livePortraitOn = false
    @Published var torch = false { didSet { camera.setTorch(torch) } }
    @Published var packSummary = GCamPack.summary
    @Published var xmlConfigs: [String] = GCamXMLStore.list()
    @Published private(set) var xmlConfig: GCamXMLConfig?
    @Published var mode: CaptureMode = .photo {
        didSet {
            if mode != oldValue { focusPoint = nil; modeChanged() }
            updateLivePortrait()
        }
    }

    let camera = CameraController()
    let motion = MotionMonitor()
    private let location = LocationProvider()
    private let processingQueue = DispatchQueue(label: "hdrplus.processing", qos: .userInitiated)
    private var pipeline: HDRPlusPipeline?
    private var subscriptions: Set<AnyCancellable> = []
    private var recordTimer: Timer?
    private var frameRecorder: FrameModeRecorder?
    private var stitch: StitchSession?
    private var pinchBase: CGFloat = 1
    private var recordingMode: CaptureMode = .video

    /// Modo Noche: Astro automático (en trípode o apoyado, como GCam), o forzado.
    enum AstroChoice: String { case auto = "Auto", on = "Astro", off = "Noche" }
    @Published var astroChoice = AstroChoice.auto

    /// Si el próximo disparo nocturno es Astro.
    var astroActive: Bool {
        switch astroChoice {
        case .auto: return onTripod
        case .on: return true
        case .off: return false
        }
    }

    func cycleAstro() {
        switch astroChoice {
        case .auto: astroChoice = .on
        case .on: astroChoice = .off
        case .off: astroChoice = .auto
        }
        switch astroChoice {
        case .auto: message = "Astro automático: se activa al apoyar el teléfono o ponerlo en trípode"
        case .on: message = "Astro activado: apoyá el teléfono, la toma dura \(tuning.astroDuration.label)"
        case .off: message = "Noche sin Astro"
        }
    }

    var shotKind: ShotKind {
        switch mode {
        case .night: return astroActive ? .astro : .night
        case .longExposure: return .longExposure
        case .highRes: return .highRes
        case .photo, .portrait, .macro: return autoNightNow ? .night : .normal
        default: return .normal
        }
    }

    /// Noche automática (como la sugerencia de Night Sight de GCam): con poca
    /// luz, Foto y Retrato usan la ráfaga de Noche. No con el flash prendido.
    /// El visor está oscuro (lo que dispara la noche automática).
    @Published var darkNow = false

    /// Para el chip: la próxima foto de Foto/Retrato va a salir con la ráfaga de Noche.
    var nightWillApply: Bool { settings.nightAuto && !useFlashNow && darkNow }

    private func updateShotSeconds() {
        guard !busy, mode == .night || nightWillApply,
              let plan = camera.estimatePlan(tuning: tuning, kind: shotKind) else {
            if shotSeconds != nil { shotSeconds = nil }
            return
        }
        let total = (Double(plan.frameCount) * plan.durationSeconds).rounded()
        if shotSeconds != total { shotSeconds = total }
    }

    var autoNightNow: Bool {
        settings.nightAuto && !useFlashNow && camera.isDark
    }

    /// Flash de Retrato: la linterna como luz continua durante la ráfaga
    /// (las ráfagas RAW de iOS no disparan el flash).
    enum FlashChoice: String { case off = "Sin flash", auto = "Flash auto", on = "Flash" }
    @Published var portraitFlash = FlashChoice.off

    var useFlashNow: Bool {
        guard mode == .portrait, camera.hasTorch else { return false }
        switch portraitFlash {
        case .off: return false
        case .on: return true
        case .auto: return camera.isDark
        }
    }

    /// Botón de flash de Foto y Retrato como en GCam (AutoNightSightToggleControllerImpl, jbq):
    /// la preferencia de flash guarda "off", "on" o "ns" (Visión Nocturna automática, ícono
    /// gs_night_sight_auto), y "ns" es lo que habilita la noche automática.
    /// Orden: ns → off → auto → on (el flash solo si hay linterna y en Retrato).
    func cycleFlashNight() {
        let hasFlash = mode == .portrait && camera.hasTorch
        if settings.nightAuto {
            settings.nightAuto = false; portraitFlash = .off
            message = "Flash y Visión Nocturna desactivados"
        } else if hasFlash && portraitFlash == .off {
            portraitFlash = .auto; message = portraitFlash.rawValue
        } else if hasFlash && portraitFlash == .auto {
            portraitFlash = .on; message = portraitFlash.rawValue
        } else {
            portraitFlash = .off; settings.nightAuto = true
            message = "Visión Nocturna automática: con poca luz el obturador pasa a Noche"
        }
    }

    var flashNightIcon: String {
        if settings.nightAuto && portraitFlash == .off { return "moon.circle" }
        switch portraitFlash {
        case .off: return "bolt.slash.fill"
        case .auto: return "bolt.badge.a.fill"
        case .on: return "bolt.fill"
        }
    }

    private var flashing = false
    private func endFlash() {
        guard flashing else { return }
        flashing = false
        camera.setTorch(false)
    }

    // MARK: - Arranque y cambios

    func start() {
        guard pipeline == nil else { return }
        camera.$status.receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.cameraStatus = $0 }.store(in: &subscriptions)
        camera.$isReady.receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.cameraReady = $0 }.store(in: &subscriptions)
        camera.$isRecording.receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.recordingChanged($0) }.store(in: &subscriptions)
        // Poca luz en el visor (noche automática de Foto y Retrato): se mira dos veces por
        // segundo y solo se publica cuando cambia, para mostrarlo en el chip de Noche.
        Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()
            .compactMap { [weak self] _ in self.map { $0.camera.isDark } }
            .removeDuplicates()
            .sink { [weak self] in self?.darkNow = $0 }.store(in: &subscriptions)
        // Duración de la toma nocturna para el obturador, una vez por segundo.
        Timer.publish(every: 1, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in self?.updateShotSeconds(); self?.autoVideoNightTick() }.store(in: &subscriptions)
        camera.$resuming.receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.resuming = $0 }.store(in: &subscriptions)
        motion.$onTripod.receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.onTripod = $0 }.store(in: &subscriptions)
        // El nivel se publica solo si cambia ≥ 0,5° y no con la configuración abierta:
        // cada publicación redibuja todas las vistas del modelo (tirones al deslizar).
        motion.$roll.map { ($0 / 0.00873).rounded() * 0.00873 }.removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] v in
                guard let self, !self.settingsOpen else { return }
                self.roll = v
            }.store(in: &subscriptions)
        motion.threshold = tuning.tripodSpeedRadPerSec
        do {
            var t = tuning
            if let l = settings.look {
                t.portraitBlur = l.portraitBlur
                t.portraitMinBlur = l.portraitMinBlur
                t.portraitBlurAuto = l.portraitAuto ?? true
                t.lookSaturation = l.saturation
                t.lookClarity = l.clarity
                t.sharpenGlobalScale = l.sharpen
            }
            settings.processing?.apply(to: &t)
            tuning = t
        }
        motion.start()
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        reloadXML()
        camera.tracker.onMove = { [weak self] p in
            Task { @MainActor in self?.tracked(p) }
        }
        camera.subjects.onUpdate = { [weak self] s in
            Task { @MainActor in self?.subjectsUpdated(s) }
        }
        camera.subjects.onRefined = { [weak self] r in
            Task { @MainActor in self?.refinedTap(r) }
        }
        camera.subjects.onScene = { [weak self] l in
            Task { @MainActor in self?.sceneLabels(l) }
        }
        camera.setSubjectAI(settings.subjectAI || settings.sceneAI)
        camera.setSceneAI(settings.sceneAI)
        if settings.saveLocation { location.start() }
        camera.macroTele = settings.macroTele
        camera.setFront(settings.useFront, mode: mode, video: settings.video)
        camera.muteShutter = settings.shutterMuted
        PhotoSaver.photoPrefix = settings.output.photoPrefix
        PhotoSaver.videoPrefix = settings.output.videoPrefix
        camera.start(mode: mode, video: settings.video)
        applyButtonEffects()
        updateLivePortrait()
        do {
            pipeline = try HDRPlusPipeline(tuning: tuning)
            updateLivePortrait()
        } catch {
            message = error.localizedDescription
        }
    }

    private func settingsChanged(from old: AppSettings) {
        settings.save()
        bokehLive?.bokeh.strength = Float(settings.video.bokehStrength)
        camera.muteShutter = settings.shutterMuted
        PhotoSaver.photoPrefix = settings.output.photoPrefix
        PhotoSaver.videoPrefix = settings.output.videoPrefix
        if settings.saveLocation != old.saveLocation {
            if settings.saveLocation { location.start() } else { location.stop() }
        }
        camera.macroTele = settings.macroTele
        if settings.macroTele != old.macroTele, mode == .macro {
            camera.setMode(mode, video: settings.video)
        }
        if settings.subjectAI != old.subjectAI || settings.sceneAI != old.sceneAI {
            camera.setSubjectAI(settings.subjectAI || settings.sceneAI)
            camera.setSceneAI(settings.sceneAI)
            if !settings.subjectAI { clearSubjects() }
            if !settings.sceneAI { setScene(nil) }
        }
        if settings.useFront != old.useFront {
            clearSubjects()
            camera.setFront(settings.useFront, mode: mode, video: settings.video)
            zoom = 1; livePortrait.update(zoom: 1)
        } else if settings.video != old.video, mode.pipeline != .raw {
            camera.setMode(mode, video: settings.video)
        }
        if settings.video.stabilization != old.video.stabilization { message = settings.video.stabilization.detail }
        if settings.video.audioMode != old.video.audioMode { message = settings.video.audioMode.detail }
        if mode.isXiaomiEffect && settings.video != old.video { updateLivePortrait() }
    }

    private func modeChanged() {
        message = ""
        clearSubjects()
        setScene(nil)
        zoom = 1; livePortrait.update(zoom: 1)
        torch = false
        manualFocusOn = false
        if mode.pipeline == .movie || mode == .nightVideo || mode == .magicZoom || mode == .pixelHDR
            || mode == .pixelStable || mode == .pixelBokeh
            || (mode.isXiaomiEffect && mode != .ambilight && mode != .exposureDelay) {
            let v = settings.video, m = mode
            CameraController.requestMicrophone { [weak self] in
                Task { @MainActor in self?.camera.setMode(m, video: v) }
            }
        } else {
            camera.setMode(mode, video: settings.video)
        }
        if !mode.detail.isEmpty { message = mode.detail }
        trackBase = nil
        if isOn(.exp) { exposureBias = autoEV }
        // Video doble: su propia sesión de dos cámaras.
        if mode == .dualVideo { startDual() } else { stopDual() }
        // Superluna (SuperMoonModule): zoom al máximo y la exposición para la luna, que es
        // mucho más brillante que el cielo (Xiaomi lo hace con la escena AI MOON del ISP).
        if mode == .superMoon {
            setZoom(camera.maxZoomFactor)
            exposureBias = Self.moonBias
        } else if exposureBias == Self.moonBias {
            exposureBias = 0
        }
    }

    static let moonBias: Float = -2

    // MARK: - Modos dentro de otros modos (como MIUI)

    /// Volviendo de segundo plano: "Reanudando cámara…" hasta el primer cuadro.
    @Published var resuming = false

    func appBecameActive() {
        guard !dualOn else { return }   // Video doble usa su propia sesión
        livePortrait.sink.clear()
        camera.resume()
    }

    func appWentBackground() {
        guard !dualOn else { return }
        camera.suspend()
    }

    /// Botón luna de Video, como el de Foto: automático (con poca luz pasa solo a Video
    /// nocturno), siempre o nunca.
    enum VideoNight: String { case auto = "Auto", on = "Noche", off = "Sin noche" }
    @Published var videoNight = VideoNight.auto
    private var nightVotes = 0

    /// Carrusel y "Más": entra al modo. Video vuelve con la noche si estaba fija.
    func selectFamily(_ m: CaptureMode) {
        guard mode.family != m else { return }
        mode = m == .video && videoNight == .on ? .nightVideo : m
    }

    func cycleVideoNight() {
        switch videoNight {
        case .auto: videoNight = .on
        case .on: videoNight = .off
        case .off: videoNight = .auto
        }
        nightVotes = 0
        switch videoNight {
        case .on:
            if mode == .video { mode = .nightVideo }
            message = "Video nocturno siempre: junta la luz de varios cuadros y saca el ruido"
        case .off:
            if mode == .nightVideo { mode = .video }
            message = "Video nocturno apagado"
        case .auto:
            message = "Video nocturno automático: se prende solo cuando hay poca luz"
        }
    }

    /// Estilo de Video (Normal, Súper estable, Fondo desenfocado, Paneo suave).
    func setVideoStyle(_ m: CaptureMode) {
        if m == .video {
            mode = videoNight == .on || (videoNight == .auto && camera.isDark) ? .nightVideo : .video
        } else {
            mode = m
        }
    }

    /// Video nocturno automático: 3 s seguidos con poca luz lo prende, 3 s con luz lo apaga.
    private func autoVideoNightTick() {
        guard videoNight == .auto, !isRecording, !busy, mode == .video || mode == .nightVideo, cameraReady else {
            nightVotes = 0
            return
        }
        let want: CaptureMode = camera.isDark ? .nightVideo : .video
        guard want != mode else { nightVotes = 0; return }
        nightVotes += 1
        guard nightVotes >= 3 else { return }
        nightVotes = 0
        mode = want
        message = want == .nightVideo ? "Poca luz: Video nocturno activado (automático)" : "Hay luz: Video normal"
    }

    /// 48 MP dentro de Foto (antes era el modo "Alta resolución").
    func toggle48MP() {
        mode = mode == .highRes ? .photo : .highRes
        message = mode == .highRes
            ? "48 MP: foto con toda la resolución del sensor (ProRAW de Apple, una sola toma; pesa más)"
            : "12 MP con la ráfaga HDR+"
    }

    /// Superluna dentro de Noche.
    func toggleMoon() {
        mode = mode == .superMoon ? .night : .superMoon
    }

    // MARK: - Video nocturno: el visor muestra el resultado

    let nightSink = DollyPreviewSink()
    @Published var nightPreviewOn = false
    private var nightPreview: FrameModeRecorder?

    private func updateNightPreview() {
        if mode == .nightVideo, frameRecorder == nil, let metal = pipeline?.metal {
            let rec = nightPreview ?? FrameModeRecorder(kind: .night, metal: metal, tuning: tuning, hevc: false)
            if nightPreview == nil {
                rec.previewOnly = true
                let cam = camera
                rec.isoValue = { cam.currentISO }
                let sink = nightSink
                rec.onOutput = { pb, t in sink.show(pb, at: t) }
                nightPreview = rec
            }
            camera.frameHandler = { rec.handle($0) }
            nightPreviewOn = true
        } else if mode != .nightVideo, nightPreview != nil {
            if frameRecorder == nil { camera.frameHandler = nil }
            nightPreview = nil
            nightSink.clear()
            nightPreviewOn = false
        }
    }

    // MARK: - Vlog: música

    /// Canción elegida para el Vlog (copiada a Documents/vlog_music).
    @Published var vlogMusic: URL? = {
        let dir = GCamPack.documents.appendingPathComponent("vlog_music")
        guard let name = UserDefaults.standard.string(forKey: "vlog.music") else { return nil }
        let u = dir.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }()

    func setVlogMusic(_ picked: URL?) {
        guard let picked else {
            vlogMusic = nil
            UserDefaults.standard.removeObject(forKey: "vlog.music")
            message = "Vlog sin música: los clips se unen con fundidos"
            return
        }
        let dir = GCamPack.documents.appendingPathComponent("vlog_music")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dst = dir.appendingPathComponent(picked.lastPathComponent)
        let scoped = picked.startAccessingSecurityScopedResource()
        defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
        try? FileManager.default.removeItem(at: dst)
        do {
            try FileManager.default.copyItem(at: picked, to: dst)
            vlogMusic = dst
            UserDefaults.standard.set(dst.lastPathComponent, forKey: "vlog.music")
            message = "Música del Vlog: \(dst.deletingPathExtension().lastPathComponent). Los cortes van a caer en el ritmo."
        } catch {
            message = "No se pudo usar ese archivo de audio"
        }
    }

    // MARK: - Modos de Xiaomi

    @Published var xiaomiOn = false
    /// Sujetos congelados, clones de la foto o clips del Vlog.
    @Published var xiaomiCount = 0
    private(set) var xiaomi: XiaomiEngine?
    @Published var dualOn = false
    private var dualVideo: DualVideoController?
    var dualSink: DollyPreviewSink? { dualVideo?.sink }

    private var xiaomiEffect: XiaomiEngine.Effect {
        let v = settings.video
        switch mode {
        case .ambilight: return .ambilight(v.ambilightScene)
        case .slowShutter: return .slowShutter
        case .exposureDelay: return .exposureDelay
        case .parallelWorld: return .parallelWorld(horizontal: v.mirrorHorizontal)
        case .timeFreeze: return .timeFreeze(background: v.freezeBackground)
        case .clone: return v.cloneVideo ? .cloneVideo : .clonePhoto
        default: return .vlog
        }
    }

    private func startXiaomi(_ metal: MetalContext) {
        let effect = xiaomiEffect
        if case .ambilight(let s) = effect { camera.applyAmbilight(s) } else { camera.applyAmbilight(nil) }
        if let x = xiaomi {
            if x.effect == effect || x.isRecording || x.isCapturing { return }
            x.clear()
        }
        let v = settings.video
        let x = XiaomiEngine(effect: effect, metal: metal, hevc: v.hevc, bitrate: v.bitrate, stereo: v.audioMode == .stereo)
        x.onStatus = { [weak self] t in DispatchQueue.main.async { self?.message = t } }
        x.onCount = { [weak self, weak x] c in
            DispatchQueue.main.async {
                self?.xiaomiCount = c
                // Como MIUI: con el máximo de clones la foto se arma y se guarda sola.
                if c >= XiaomiEngine.maxSubjects, x?.effect == .clonePhoto { self?.cloneSave() }
            }
        }
        x.onAutoStop = { [weak self, weak x] in
            guard let self, let x, self.xiaomi === x, x.isRecording else { return }
            self.toggleFrames()
        }
        x.onPhoto = { [weak self] data, img in DispatchQueue.main.async { self?.saveXiaomiPhoto(data, image: img) } }
        xiaomi = x
        xiaomiCount = 0
        xiaomiOn = true
        camera.portraitPreviewHandler = { x.handle($0) }
        camera.audioHandler = { x.handleAudio($0) }
    }

    private func stopXiaomi() {
        guard let x = xiaomi else { return }
        if x.isRecording { x.stopRecording { _ in }; camera.setRecordingFlag(false) }
        camera.audioHandler = nil
        x.clear()
        if case .ambilight = x.effect { camera.applyAmbilight(nil) }
        xiaomi = nil
        xiaomiOn = false
        xiaomiCount = 0
    }

    private func toggleXiaomi(_ x: XiaomiEngine) {
        let loc = settings.saveLocation ? location.last : nil
        switch x.effect {
        case .ambilight:
            if x.isCapturing {
                camera.setRecordingFlag(false)
                message = "Guardando…"
                x.stopCapture()
            } else {
                x.startCapture()
                camera.setRecordingFlag(true)
                message = "Capturando: tocá otra vez para terminar"
            }
        case .clonePhoto:
            x.addClone()
        default:
            if x.isRecording {
                camera.setRecordingFlag(false)
                let isVlog = x.effect == .vlog
                message = isVlog ? "Clip agregado" : "Guardando…"
                x.stopRecording { [weak self] url in
                    guard let url else { return }
                    Self.saveVideo(url, location: loc, model: self)
                }
            } else {
                x.startRecording()
                camera.setRecordingFlag(true)
            }
        }
    }

    private func saveXiaomiPhoto(_ data: Data, image: UIImage?) {
        let loc = settings.saveLocation ? location.last : nil
        PhotoSaver.saveImage(data, location: loc) { [weak self] r in
            Task { @MainActor in
                switch r {
                case .success:
                    self?.lastImage = image
                    self?.message = "Foto guardada en Fotos"
                case .failure(let e):
                    self?.message = e.localizedDescription
                }
            }
        }
    }

    func xiaomiFreeze() { xiaomi?.freeze() }
    func xiaomiReset() { xiaomi?.resetLayers() }
    func cloneSave() { xiaomi?.saveClone(); xiaomi?.resetLayers() }
    func cloneUndo() { xiaomi?.undoClone() }

    /// Vlog: une los clips con fundidos y guarda el video.
    func joinVlog() {
        guard let clips = xiaomi?.takeClips(), !clips.isEmpty else { message = "Grabá al menos un clip"; return }
        xiaomiCount = 0
        message = "Uniendo \(clips.count) clip\(clips.count == 1 ? "" : "s")…"
        let loc = settings.saveLocation ? location.last : nil
        VlogJoiner.join(clips, music: vlogMusic) { [weak self] url in
            guard let url else {
                Task { @MainActor in self?.message = "No se pudieron unir los clips" }
                return
            }
            Self.saveVideo(url, location: loc, model: self)
        }
    }

    private func startDual() {
        guard dualVideo == nil else { return }
        guard DualVideoController.isSupported else {
            message = "Este iPhone no graba con dos cámaras a la vez"
            return
        }
        let d = DualVideoController(hevc: settings.video.hevc)
        dualVideo = d
        dualOn = true
        let cam = camera
        CameraController.requestMicrophone { [weak self] in
            cam.pauseSession(true) {
                d.start { err in
                    if let err { Task { @MainActor in self?.message = err } }
                }
            }
        }
    }

    private func stopDual() {
        guard let d = dualVideo else { return }
        dualVideo = nil
        dualOn = false
        if d.isRecording { d.stopRecording { _ in } }
        let cam = camera
        d.stop { cam.pauseSession(false) }
    }

    private func toggleDual() {
        guard let d = dualVideo else { return }
        if d.isRecording {
            camera.setRecordingFlag(false)
            message = "Guardando…"
            let loc = settings.saveLocation ? location.last : nil
            d.stopRecording { [weak self] url in
                guard let url else { return }
                Self.saveVideo(url, location: loc, model: self)
            }
        } else {
            d.startRecording()
            camera.setRecordingFlag(true)
        }
    }

    func refreshPack() {
        packSummary = GCamPack.summary
        xmlConfigs = GCamXMLStore.list()
    }

    // MARK: - Config XML de GCam

    /// Elige un XML (o ninguno). Las opciones de la app (pref_*) se aplican ya;
    /// las del procesado (lib_*) en cada disparo, según la lente.
    func selectXML(_ name: String?) {
        let isNew = name != settings.xmlConfig
        if isNew { settings.xmlProfile = nil }
        settings.xmlConfig = name
        ShotLog.write("CONFIG " + (name ?? "ninguna"))
        reloadXML()
        if let cfg = xmlConfig {
            var s = settings, t = tuning, ev = exposureBias
            cfg.applyPrefs(to: &s, tuning: &t, exposure: &ev)
            // Botones rápidos: los que la config de LMC muestra y cómo los deja.
            if isNew { adoptButtons(from: cfg, settings: &s) }
            settings = s
            tuning = t
            exposureBias = ev
            if isNew {
                reloadXML()
                applyButtonEffects()
            }
        }
    }

    /// Elige un perfil de estilo dentro de la config activa.
    func selectXMLProfile(_ id: Int) {
        settings.xmlProfile = id
        reloadXML()
    }

    private func reloadXML() {
        xmlConfig = settings.xmlConfig.flatMap {
            GCamXMLStore.load($0, profile: settings.xmlProfile, colorMod: settings.buttons.on.contains(.jawb))
        }
    }

    // MARK: - Botones rápidos de LMC

    private func adoptButtons(from cfg: GCamXMLConfig, settings s: inout AppSettings) {
        var b = s.buttons
        for (btn, on) in cfg.lmcButtonState {
            switch btn {
            case .af: s.manualFocusControl = on
            case .ldr: if on { s.xmlProfile = 2 }
            case .pro: if on { s.xmlProfile = 3 }
            default: if on { b.on.insert(btn) } else { b.on.remove(btn) }
            }
        }
        s.buttons = b
    }

    func isOn(_ b: LMCButton) -> Bool {
        switch b {
        case .af: return settings.manualFocusControl
        default: return settings.buttons.on.contains(b)
        }
    }

    /// Interruptor de Configuración: prende o apaga sin pasar por un botón del visor.
    func setButton(_ b: LMCButton, on: Bool) {
        guard isOn(b) != on else { return }
        var bs = settings.buttons
        if on { bs.on.insert(b) } else { bs.on.remove(b) }
        settings.buttons = bs
        applyButtonEffect(b)
    }

    func toggle(_ b: LMCButton) {
        if settings.output.hapticButtons { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
        var bs = settings.buttons
        switch b {
        case .af:
            settings.manualFocusControl.toggle()
            if !settings.manualFocusControl { setManualFocus(nil) }
        default:
            if bs.on.contains(b) { bs.on.remove(b) } else { bs.on.insert(b) }
            settings.buttons = bs
            applyButtonEffect(b)
        }
        var text = "\(b.title): \(isOn(b) ? "activado" : "desactivado")"
        if b == .hdrnet && isOn(b) && !camera.previewHDRSupported { text += " (se usa en video; este formato de foto no tiene HDR en vivo)" }
        if b == .tf && isOn(b) { text += " · tocá el sujeto" }
        message = text
    }

    private func applyButtonEffect(_ b: LMCButton) {
        switch b {
        case .jawb: reloadXML()
        case .hdrnet: camera.setPreviewHDR(isOn(.hdrnet))
        case .tf:
            camera.setTrackFocus(isOn(.tf))
            if !isOn(.tf) { trackBase = nil }
        case .exp: exposureBias = autoEV
        default: break
        }
    }

    private func applyButtonEffects() {
        camera.setPreviewHDR(isOn(.hdrnet))
        camera.setTrackFocus(isOn(.tf))
        if isOn(.exp) { exposureBias = autoEV }
    }

    /// Exposición del botón EXP para el modo y la lente actuales (0 si está apagado).
    var autoEV: Float {
        guard settings.buttons.on.contains(.exp) else { return 0 }
        return xmlConfig?.autoExposure(lens: xmlLens, mode: mode) ?? 0
    }

    /// Botón TF: punto de partida (dispositivo y pantalla) para mover el aro.
    private var trackBase: (dev: CGPoint, screen: CGPoint)?

    private func tracked(_ p: CGPoint?) {
        guard let p, let base = trackBase else {
            if trackBase != nil, settings.subjectAI {
                if trackedKind != nil {
                    // Como MIUI: se lo sigue buscando 5 s; si vuelve a aparecer, se lo retoma.
                    searchUntil = Date().addingTimeInterval(5)
                    ShotLog.write("AI: sujeto perdido, buscando")
                } else {
                    camera.releaseTap()
                }
            }
            trackBase = nil
            trackedSubject = nil
            return
        }
        lastTrackPoint = p
        camera.follow(p)
        if focusPoint != nil {
            if let s = screenRect(CGRect(origin: p, size: .zero)) {
                let f = Self.viewfinderFrame.insetBy(dx: 32, dy: 32)
                focusPoint = CGPoint(x: min(max(s.midX, f.minX), f.maxX), y: min(max(s.midY, f.minY), f.maxY))
            } else {
                // Trasera en vertical: x del sensor = hacia abajo, y del sensor = hacia la izquierda.
                let w = UIScreen.main.bounds.width, h = w * 4 / 3
                focusPoint = CGPoint(x: base.screen.x - (p.y - base.dev.y) * w, y: base.screen.y + (p.x - base.dev.x) * h)
            }
        }
    }

    /// Parte de la pantalla que ocupa el visor de foto (3:4, centrado).
    static var viewfinderFrame: CGRect {
        let b = UIScreen.main.bounds
        let h = b.width * 4 / 3
        return CGRect(x: 0, y: b.midY - h / 2, width: b.width, height: h)
    }

    /// Recuadro de dispositivo → pantalla (con la escala del zoom digital del visor).
    private func screenRect(_ r: CGRect) -> CGRect? {
        guard let layer = previewLayer else { return nil }
        let l = layer.layerRectConverted(fromMetadataOutputRect: r)
        let b = UIScreen.main.bounds
        let s = previewScale
        return CGRect(x: b.midX + (l.minX - b.midX) * s, y: b.midY + (l.minY - b.midY) * s,
                      width: l.width * s, height: l.height * s)
    }

    private func clearSubjects() {
        lastSubjects = []
        subjectBoxes = []
        trackedKind = nil
        searchUntil = nil
    }

    private func subjectsUpdated(_ s: [SubjectDetector.Subject]) {
        guard mode.pipeline == .raw, !settings.useFront else { clearSubjects(); return }
        lastSubjects = s
        guard settings.subjectAI else { if !subjectBoxes.isEmpty { subjectBoxes = [] }; return }
        reidentify(s)
        // Con zoom (2×, 5×…) la AI ve el cuadro entero: lo que queda fuera del recorte no se
        // mide ni se dibuja (antes el recuadro aparecía arriba, sobre la barra de estado).
        let frame = Self.viewfinderFrame
        let visible = s.filter { sub in
            screenRect(sub.rect).map { frame.contains(CGPoint(x: $0.midX, y: $0.midY)) } ?? true
        }
        camera.autoMeter(SubjectDetector.meteringPoint(visible))
        guard !settingsOpen else { return }
        if trackedSubject != nil, !s.contains(where: { $0.id == trackedSubject }) { trackedSubject = nil }
        let boxes = visible.compactMap { sub in
            screenRect(sub.rect).flatMap { r -> SubjectBox? in
                let clipped = r.intersection(frame)
                guard !clipped.isNull, clipped.width > 6, clipped.height > 6 else { return nil }
                return SubjectBox(id: sub.id, label: sub.kind.rawValue, rect: clipped, tracked: sub.id == trackedSubject)
            }
        }
        if boxes != subjectBoxes { subjectBoxes = boxes }
    }

    /// Seguimiento de sujeto al estilo MIUI (TrackFocus): el recuadro del tracker se
    /// vuelve a ajustar a la detección del mismo tipo cada ~1 s (no se corre del
    /// sujeto) y, si se perdió, se retoma cuando aparece otra vez en los 5 s siguientes.
    private func reidentify(_ s: [SubjectDetector.Subject]) {
        guard let kind = trackedKind else { return }
        let same = s.filter { $0.kind == kind }
        func nearest(to p: CGPoint) -> SubjectDetector.Subject? {
            same.min { hypot($0.rect.midX - p.x, $0.rect.midY - p.y) < hypot($1.rect.midX - p.x, $1.rect.midY - p.y) }
        }
        if let until = searchUntil {
            if Date() > until {
                searchUntil = nil
                trackedKind = nil
                camera.releaseTap()
                ShotLog.write("AI: sujeto no volvió, foco automático")
                return
            }
            guard let hit = nearest(to: lastTrackPoint ?? CGPoint(x: 0.5, y: 0.5)) else { return }
            searchUntil = nil
            trackedSubject = hit.id
            trackBase = (CGPoint(x: hit.rect.midX, y: hit.rect.midY), focusPoint ?? .zero)
            camera.tracker.start(deviceRect: hit.rect)
            ShotLog.write("AI: \(kind.rawValue) re-identificado")
            return
        }
        guard trackBase != nil, let p = lastTrackPoint, Date().timeIntervalSince(lastResnap) > 1,
              let hit = nearest(to: p), hypot(hit.rect.midX - p.x, hit.rect.midY - p.y) < 0.12 else { return }
        lastResnap = Date()
        trackedSubject = hit.id
        camera.tracker.start(deviceRect: hit.rect)
    }

    /// Escena de la Cámara AI: prioridad como el ASD de MIUI (mascota, persona,
    /// noche, contraluz y después lo que diga el clasificador). Cambia recién
    /// cuando la misma escena sale 2 veces seguidas (sin parpadeo del ícono).
    private func sceneLabels(_ labels: [(String, Float)]) {
        guard settings.sceneAI, mode == .photo || mode == .portrait || mode == .macro, !settings.useFront else { setScene(nil); return }
        lastSceneLabels = labels
        func area(_ k: [SubjectDetector.Kind]) -> CGFloat {
            lastSubjects.filter { k.contains($0.kind) }.map { $0.rect.width * $0.rect.height }.max() ?? 0
        }
        var c: AIScene?
        if area([.dog]) > 0.04 { c = .dog }
        else if area([.cat]) > 0.04 { c = .cat }
        else if area([.face]) > 0.01 { c = .human }
        // Con gente en cuadro manda la persona (como el ASD de MIUI, que pone las caras
        // primero): en Retrato alcanza con cualquier cara o cuerpo; en Foto, con un cuerpo
        // grande o con que el clasificador vea gente (antes ganaba "Edificio").
        else if mode == .portrait && (area([.face]) > 0 || area([.person]) > 0) { c = .human }
        else if area([.person]) > 0.05 { c = .human }
        else if labels.contains(where: { ["people", "person", "adult", "child", "baby", "portrait", "selfie"].contains($0.0) && $0.1 >= 0.5 }) { c = .human }
        else if camera.isDark { c = .night }
        else if camera.highlights.clippedFraction > 0.03 { c = .backlight }
        else { c = AIScene.classify(labels) }
        if c == sceneCandidate { sceneVotes += 1 } else { sceneCandidate = c; sceneVotes = 1 }
        if sceneVotes >= 2, c != aiScene { setScene(c) }
    }

    private func setScene(_ s: AIScene?) {
        if s == nil { sceneCandidate = nil; sceneVotes = 0 }
        if aiScene != s { aiScene = s }
    }

    /// Objeto tocado recortado por saliencia: el seguimiento pasa a su recuadro.
    private func refinedTap(_ r: CGRect) {
        guard trackBase != nil, trackedSubject == nil else { return }
        camera.tracker.start(deviceRect: r)
        ShotLog.write(String(format: "AI: objeto tocado (%.2f×%.2f del cuadro)", r.width, r.height))
    }

    /// Resumen para el log de la toma.
    private var subjectSummary: String {
        guard settings.subjectAI else { return "" }
        let kinds = lastSubjects.map(\.kind.rawValue)
        let followed = trackBase != nil ? (trackedSubject != nil ? ", siguiendo sujeto" : ", siguiendo toque") : ""
        return " · AI " + (kinds.isEmpty ? "sin sujetos" : kinds.joined(separator: "+")) + followed
    }

    /// Cámara AI en la toma: filtro y nitidez de la escena (Foto y Retrato: MIUI la
    /// ofrece en Retrato en los equipos que la soportan, ComponentConfigAi.reInit 0xab).
    /// Devuelve el texto para el log.
    private func applyScene(to t: inout Tuning) -> String {
        guard settings.sceneAI else { return "" }
        let top = lastSceneLabels.prefix(3).map { String(format: "%@ %.2f", $0.0, $0.1) }.joined(separator: ", ")
        guard let s = aiScene else { return " · escena — [\(top)]" }
        var note = " · escena \(s.name)"
        // Escena Noche + toma de Noche/Astro: el procesado nocturno ya hace ese trabajo;
        // el filtro A-NIGHT encima era un segundo procesado. Queda solo el ícono.
        if s == .night, shotKind == .night || shotKind == .astro {
            return note + " (sin filtro: ya es toma de Noche) [\(top)]"
        }
        if mode == .photo || mode == .portrait || mode == .macro {
            if var lut = s.lut {
                if s == .greenPlants || s == .insect { lut = settings.plantGreen.lut }
                if LUTCache.shared.filter(named: lut) == nil, lut.hasSuffix("_ICAM.png") {
                    lut = "A-GREEN_PLANTS.png"
                }
                if t.lutName != nil {
                    note += " (sin filtro: la config tiene LUT)"
                } else if LUTCache.shared.filter(named: lut) != nil {
                    t.lutName = lut
                    t.lutIntensity = 1
                    note += " (filtro \(lut))"
                } else {
                    note += " (falta \(lut) en Documents/luts)"
                }
            }
            if s.sharpenBoost {
                t.sharpenGlobalScale *= 1.25
                note += " (nitidez +1)"
            }
        }
        return note + " [\(top)]"
    }

    /// Guarda la config propia como XML (queda en la lista) y la devuelve para compartir.
    /// Vuelve el procesado a los valores de fábrica y, si hay una config
    /// elegida, la vuelve a aplicar limpia (sin lo que quedó de antes).
    func resetProcessing() {
        tuning = Tuning()
        exposureBias = 0
        var s = settings
        var b = s.buttons
        b.on = LMCButtons().on
        s.buttons = b
        settings = s
        if let name = settings.xmlConfig {
            settings.xmlConfig = nil
            selectXML(name)
        }
        message = "Procesado restablecido"
    }

    /// Todo de fábrica: opciones de la app, procesado, botones, video, audio,
    /// marca de agua y sin config elegida. Los archivos importados (configs,
    /// LUTs, logo) quedan en la lista para volver a elegirlos.
    func resetAll() {
        settings = AppSettings()
        tuning = Tuning()
        exposureBias = 0
        manualFocusOn = false
        reloadXML()
        applyButtonEffects()
        message = "Todo restablecido de fábrica"
    }

    func exportConfig(name: String) -> URL? {
        let url = ConfigExporter.save(name: name, settings: settings, tuning: tuning)
        refreshPack()
        return url
    }

    func importXML(_ urls: [URL]) -> String {
        let configs = GCamXMLStore.importFiles(urls)
        refreshPack()
        guard let last = configs.last else {
            return urls.contains { $0.pathExtension.lowercased() == "png" } ? "LUT importada" : "No se pudo leer ningún XML"
        }
        selectXML(last.name)
        let head = configs.count == 1 ? "Importado y activo: \(last.name)"
            : "\(configs.count) configs importadas; activa: \(last.name)"
        return head + "\n" + last.report.summary
    }

    /// Lente del disparo, para elegir las claves lib_* del XML.
    var xmlLens: GCamXMLConfig.Lens {
        if settings.useFront { return .front }
        if mode == .highRes { return .mp48 }
        if mode == .macro && camera.macroUsesTele { return .tele }
        if mode == .macro && camera.macroCrop > 1 { return .wide }
        switch camera.lens(for: zoom, mode: mode) {
        case .ultraWide: return .wide
        case .tele: return .tele
        case .wide: return .main
        }
    }

    // MARK: - Gestos y controles

    var bokehAperture: String {
        switch settings.video.bokehStrength {
        case 1.7...: return "f/1.4"
        case 1.2...: return "f/2"
        case 0.85...: return "f/2.8"
        case 0.5...: return "f/4"
        default: return "f/8"
        }
    }

    var bokehStateText: String {
        let manual = bokehManualFocus ? " · foco tocado" : ""
        switch bokehState {
        case .depth: return "Profundidad" + manual
        case .person: return "Persona detectada" + manual
        case .noPerson: return "Sin persona"
        case .searching, nil: return "Buscando…"
        }
    }

    var bokehStateIcon: String {
        switch bokehState {
        case .depth: return "cube.transparent"
        case .person: return "person.fill.checkmark"
        case .noPerson: return "person.slash"
        case .searching, nil: return "person.crop.rectangle"
        }
    }

    /// Volver al foco automático (centro) del desenfoque.
    func resetBokehFocus() {
        guard bokehManualFocus else {
            message = bokehState == .depth
                ? "Desenfoque por profundidad de las dos cámaras. Tocá la pantalla para elegir qué queda nítido."
                : "Desenfoque por la silueta de la persona. Tocá el fondo para enfocarlo a él, o a la persona para volver."
            return
        }
        bokehLive?.bokeh.focusPoint = nil
        bokehManualFocus = false
        message = "Foco del desenfoque automático (centro)"
    }

    private func updateLivePortrait() {
        if !mode.isXiaomiEffect { stopXiaomi() }
        updateNightPreview()
        if mode == .pixelBokeh, let metal = pipeline?.metal {
            livePortrait.clear(); livePortraitOn = false
            let live = bokehLive ?? PixelBokehLive(metal: metal)
            bokehLive = live
            live.bokeh.strength = Float(settings.video.bokehStrength)
            live.onState = { [weak self] s in DispatchQueue.main.async { self?.bokehState = s } }
            camera.depthHandler = { live.bokeh.update(depth: $0) }
            camera.portraitPreviewHandler = { live.preview($0) }
            bokehLiveOn = true
            return
        }
        if bokehLiveOn {
            camera.depthHandler = nil
            bokehLive?.clear()
            bokehLiveOn = false; bokehState = nil; bokehManualFocus = false
        }
        if mode.isXiaomiEffect, let metal = pipeline?.metal {
            livePortrait.clear(); livePortraitOn = false
            startXiaomi(metal)
            return
        }
        if mode == .portrait {
            let lp = livePortrait
            lp.update(tuning: tuning)
            camera.portraitPreviewHandler = { lp.handle($0) }
            livePortraitOn = true
        } else {
            camera.portraitPreviewHandler = nil
            livePortrait.clear()
            livePortraitOn = false
        }
    }

    private var focusHide: DispatchWorkItem?

    /// El aro de enfoque y el control de exposición se ocultan solos (como en GCam).
    func scheduleFocusHide() {
        focusHide?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.focusPoint = nil }
        focusHide = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: w)
    }

    func hideFocus() {
        focusHide?.cancel()
        focusPoint = nil
    }

    func tapped(devicePoint: CGPoint, viewPoint: CGPoint, lock: Bool = false) {
        // Solo dentro del visor: la barra de arriba (configuración, chips) y los
        // controles de abajo (zoom, modos, disparador) no enfocan.
        // El visor está agrandado desde el centro por el zoom digital: el toque
        // llega en coordenadas de la vista sin escalar; el aro va donde está el dedo.
        let b = UIScreen.main.bounds
        let s = previewScale
        let screen = CGPoint(x: b.midX + (viewPoint.x - b.midX) * s, y: b.midY + (viewPoint.y - b.midY) * s)
        guard screen.y > 110, screen.y < b.height - 280 else { return }
        focusPoint = screen
        scheduleFocusHide()
        exposureBias = autoEV
        manualFocusOn = false
        camera.focus(at: devicePoint, lock: lock)
        if mode == .pixelBokeh, let live = bokehLive {
            // Punto del cuadro vertical: (1 − y, x) del sensor (cámara trasera).
            live.bokeh.focusPoint = CGPoint(x: 1 - devicePoint.y, y: devicePoint.x)
            bokehManualFocus = true
            message = "Foco del desenfoque donde tocaste (tocá el aviso de arriba para volver a automático)"
        }
        ShotLog.write(String(format: "TOQUE%@ en (%.2f, %.2f) del sensor", lock ? " largo (fijo)" : "", devicePoint.x, devicePoint.y))
        if lock { message = "Foco y exposición fijos (tocá de nuevo para soltar)" }
        // Un toque nuevo reemplaza al seguimiento anterior.
        camera.tracker.stop()
        trackBase = nil
        trackedSubject = nil
        // AI: tocar una cara, persona o mascota la sigue con su recuadro real.
        let hit = settings.subjectAI && !lock && mode.pipeline == .raw
            ? lastSubjects.filter { $0.rect.insetBy(dx: -0.02, dy: -0.02).contains(devicePoint) }
                .min { $0.rect.width * $0.rect.height < $1.rect.width * $1.rect.height }
            : nil
        trackedKind = nil
        searchUntil = nil
        if mode == .portrait && livePortraitOn {
            // Desenfoque en vivo: tocar un objeto o mascota lo elige como sujeto; tocar
            // una persona (o algo que no es un objeto, como el piso) vuelve a automático.
            let person = hit.map { $0.kind == .face || $0.kind == .person } ?? false
            livePortrait.setTap(person || lock ? nil : CGPoint(x: 1 - devicePoint.y, y: devicePoint.x))
        }
        if let hit {
            trackBase = (devicePoint, screen)
            trackedSubject = hit.id
            trackedKind = hit.kind
            lastTrackPoint = devicePoint
            camera.tracker.start(deviceRect: hit.rect)
            message = "Siguiendo: \(hit.kind.rawValue.lowercased())"
            ShotLog.write("AI: siguiendo \(hit.kind.rawValue)")
        } else if settings.buttons.on.contains(.tf) && mode.isPhoto {
            trackBase = (devicePoint, screen)
            camera.tracker.start(devicePoint: devicePoint)
            // Con la AI, el recuadro fijo se cambia por el del objeto tocado (saliencia).
            if settings.subjectAI { camera.subjects.refine(at: devicePoint) }
        }
    }

    /// Zoom suave de video (One-Euro + resorte de Pixel Camera 11.3).
    private let videoZoom = VideoZoomSmoother()

    func pinched(_ scale: CGFloat, ended: Bool) {
        let z = min(max(pinchBase * scale, camera.minZoom(for: mode)), 10)
        zoom = z
        if camera.smoothVideoZoom {
            // Como Pixel: el gesto pasa por el filtro y el resorte; la cámara sigue al resorte.
            if videoZoom.apply == nil {
                videoZoom.apply = { [weak self] v in
                    guard let self else { return }
                    self.camera.setZoomFactor(v)
                    self.camera.setAudioZoom(v)
                }
            }
            videoZoom.input(z, ended: ended, from: pinchBase)
            if ended { pinchBase = z }
            return
        }
        livePortrait.update(zoom: camera.residualZoom(z, mode: mode))
        camera.setZoomFactor(z)
        camera.setAudioZoom(z)
        if ended { pinchBase = z }
    }

    /// Escala del visor cuando el zoom es digital (RAW).
    var previewScale: CGFloat {
        dollyFlip == nil && camera.digitalZoom ? camera.residualZoom(zoom, mode: mode) : 1
    }

    func setZoom(_ z: CGFloat) {
        let lensBefore = xmlLens
        livePortrait.update(zoom: camera.residualZoom(z, mode: mode))
        zoom = z
        pinchBase = z
        if camera.smoothVideoZoom {
            // Botones de zoom en video: animación corta (Pixel usa 700 ms; se pidió más rápida).
            // Sin salto de EV por lente: la cámara virtual de Apple ya empareja la exposición
            // y aplicarlo antes del cambio físico de lente se veía como un parpadeo.
            videoZoom.reset(to: z)
            camera.rampZoomFactor(z, duration: 0.4)
            camera.setAudioZoom(z)
            return
        }
        camera.setZoomFactor(z)
        camera.setAudioZoom(z)
        if isOn(.exp) && xmlLens != lensBefore { exposureBias = autoEV }
    }

    func setManualFocus(_ v: Float?) {
        if let v {
            manualFocus = v
            manualFocusOn = true
        } else {
            manualFocusOn = false
        }
        camera.setManualFocus(v)
    }

    func flipCamera() {
        settings.useFront.toggle()
    }

    // MARK: - Disparador

    /// Toma larga (Noche/Astro) en curso: se puede terminar antes o descartar, como en Pixel.
    @Published var canStopCapture = false
    @Published var stoppingCapture = false
    private var currentShot: ShotState?

    /// Obturador durante la captura = terminar con lo capturado (Night Sight); descartar = tirarla.
    func stopCapture(discard: Bool) {
        guard busy, canStopCapture, !stoppingCapture else { return }
        stoppingCapture = true
        captureLeft = nil
        currentShot?.discarded = discard
        message = discard ? "Descartando la toma…" : "Terminando con los cuadros capturados…"
        ShotLog.write(discard ? "TOMA descartada por el usuario" : "TOMA terminada antes por el usuario")
        camera.stopBurst()
    }

    func shutter() {
        if settings.output.hapticShutter { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
        if busy && canStopCapture { stopCapture(discard: false); return }
        if isRecording || busy && mode.pipeline == .stitch { trigger(); return }
        guard !busy else { return }
        let delay = mode.pipeline == .raw ? settings.timer : 0
        if delay > 0 {
            countdown = delay
            tick()
        } else {
            trigger()
        }
    }

    private func tick() {
        guard let c = countdown else { return }
        if c <= 0 {
            countdown = nil
            trigger()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, let c = self.countdown else { return }
            self.countdown = c - 1
            self.tick()
        }
    }

    private func trigger() {
        switch mode.pipeline {
        case .raw: shoot()
        case .movie: toggleMovie()
        case .frames: toggleFrames()
        case .stitch: toggleStitch()
        }
    }

    // MARK: - Fotos (HDR+, Noche/Astro, Retrato, Larga exposición, Alta resolución, Macro)

    private func shoot() {
        // Como máximo una foto esperando detrás de la que se procesa (memoria).
        guard !busy, pipeline != nil, processingShots < 2 else { return }
        if processingShots > 0 && mode.pipeline == .raw && !memoryAllowsAnotherShot() {
            message = "Procesando la foto anterior…"
            return
        }
        shutterAt = Date()
        if mode == .highRes && !camera.hasRaw && !camera.processedBurst {
            busy = true
            message = "Alta resolución…"
            camera.captureProcessedMax { [weak self] data in
                Task { @MainActor in self?.saveFinished(data, image: galleryThumbnail(data), summary: "Alta resolución (HEIF del sensor)") }
            }
            return
        }
        busy = true
        armShotWatchdog()
        if useFlashNow {
            // La linterna se prende y se espera a que el AE se acomode a esa luz.
            flashing = true
            camera.setTorch(true)
            message = "Flash…"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.shootNow() }
            return
        }
        shootNow()
    }

    private func shootNow() {
        // La exposición es la del visor al tocar el obturador: en Retrato la
        // foto de profundidad de iOS puede mover el AE justo antes de la ráfaga.
        camera.freezeExposure()
        if mode == .portrait {
            message = "Retrato: midiendo profundidad…"
            camera.captureDepth { [weak self] depth, matte, disparity in
                Task { @MainActor in self?.startBurst(depth: depth, matte: matte, disparity: disparity) }
            }
        } else {
            startBurst(depth: nil, matte: nil)
        }
    }

    /// Nombre comercial del iPhone para el EXIF (Fotos lo muestra en la información).
    private static let deviceModel: String = {
        var u = utsname()
        uname(&u)
        let id = withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let names = ["iPhone15,2": "iPhone 14 Pro", "iPhone15,3": "iPhone 14 Pro Max",
                     "iPhone16,1": "iPhone 15 Pro", "iPhone16,2": "iPhone 15 Pro Max",
                     "iPhone17,1": "iPhone 16 Pro", "iPhone17,2": "iPhone 16 Pro Max",
                     "iPhone17,3": "iPhone 16", "iPhone17,4": "iPhone 16 Plus",
                     "iPhone15,4": "iPhone 15", "iPhone15,5": "iPhone 15 Plus"]
        return names[id] ?? id
    }()

    /// EXIF/TIFF de la toma: exposición, ISO, apertura y focal reales, fecha y equipo.
    /// En Retrato, la apertura elegida (simulada) va en el comentario y en la descripción.
    private func shotMetadata(_ plan: ExposurePlan, cropZoom: Float) -> [String: Any] {
        let lens = camera.lensInfo
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        let now = f.string(from: Date())
        f.dateFormat = "xxx"
        let offset = f.string(from: Date())
        let lensName = camera.useFront ? "cámara frontal" : "cámara trasera"
        var exif: [String: Any] = [
            kCGImagePropertyExifExposureTime as String: plan.durationSeconds,
            kCGImagePropertyExifISOSpeedRatings as String: [Int(Double(plan.iso).rounded())],
            kCGImagePropertyExifFNumber as String: Double(lens.fNumber),
            kCGImagePropertyExifApertureValue as String: 2 * log2(Double(max(lens.fNumber, 0.5))),
            kCGImagePropertyExifFocalLenIn35mmFilm as String: Int((lens.focal35 * max(cropZoom, 1)).rounded()),
            kCGImagePropertyExifDateTimeOriginal as String: now,
            kCGImagePropertyExifDateTimeDigitized as String: now,
            kCGImagePropertyExifOffsetTimeOriginal as String: offset,
            kCGImagePropertyExifLensMake as String: "Apple",
            kCGImagePropertyExifLensModel as String: "\(Self.deviceModel) \(lensName) f/\(String(format: "%.2f", lens.fNumber))",
        ]
        var tiff: [String: Any] = [
            kCGImagePropertyTIFFMake as String: "Apple",
            kCGImagePropertyTIFFModel as String: Self.deviceModel,
            kCGImagePropertyTIFFSoftware as String: "iCam",
            kCGImagePropertyTIFFDateTime as String: now,
        ]
        if mode == .portrait {
            let text = "Retrato iCam · desenfoque \(portraitApertureText)"
            exif[kCGImagePropertyExifUserComment as String] = text
            tiff[kCGImagePropertyTIFFImageDescription as String] = text
        }
        return [kCGImagePropertyExifDictionary as String: exif, kCGImagePropertyTIFFDictionary as String: tiff]
    }

    /// Apertura simulada del Retrato, como la muestra el chip.
    var portraitApertureText: String {
        tuning.portraitBlurAuto ? "f/ Auto"
            : String(format: "f/%.1f", 0.0168 / max(tuning.portraitBlur, 0.001))
    }

    private func startBurst(depth: CIImage?, matte: CIImage?, disparity: CIImage? = nil) {
        guard let pipeline else { endFlash(); busy = false; return }
        shotProgressAt = Date()
        var t = tuning
        t.mgcTone = settings.mgcTone
        if mode == .portrait {
            t.burstCount = t.portraitFrameCount
            t.matchRN8P = settings.rn8pLook
        }
        // Interruptores de procesado de LMC.
        let bs = settings.buttons
        if bs.on.contains(.pat) { xmlConfig?.apply(to: &t, lens: xmlLens) }
        if bs.on.contains(.awb) { t.recomputeWB = true }
        if bs.on.contains(.leica) { t.vignette = max(t.vignette, 0.4) }
        if bs.on.contains(.upscale) { t.upscale = bs.upscale }
        t.heif10 = settings.output.heif10
        t.portraitAIDepth = settings.output.portraitAIDepth
        // Macro con el gran angular: su RAW viene más oscuro con poca luz (BaselineExposure alto).
        t.compensateBaseline = mode == .macro && !camera.macroUsesTele
        let kind = shotKind
        // Retrato de noche: sin persona ni mascota se desenfoca como antes (el usuario lo aprobó así).
        t.portraitNoSubjectNoBlur = kind != .night
        // Exposición y calidad del modo.
        // Noche (también la automática de Foto y Retrato) usa la exposición de Noche.
        switch true {
        case kind == .astro: t.shotEV = t.evAstro; t.heicQuality = t.qualityNight
        case kind == .night: t.shotEV = t.evNight; t.heicQuality = t.qualityNight
        case mode == .portrait:
            t.shotEV = t.evPortrait; t.heicQuality = t.qualityPortrait
            // Retrato: el contraluz extendido (hasta ×16) solo hasta ×12,5. Las tomas que no
            // pasan de ×9,8 (la gran mayoría) no cambian; solo se suaviza el extremo.
            // Con una cara a la vista el contraluz vuelve a ×16 y la cara manda sobre la ventana.
            t.faceBacklitPriority = lastSubjects.contains { $0.kind == .face }
            if !t.faceBacklitPriority { t.backlitMaxHdrRatio = min(t.backlitMaxHdrRatio, 12.5) }
        default:
            t.shotEV = t.evPhoto; t.heicQuality = t.qualityPhoto
            // Foto también: con cara a contraluz manda la cara (captura más expuesta).
            if mode == .photo { t.faceBacklitPriority = lastSubjects.contains { $0.kind == .face } }
        }
        let sceneNote = applyScene(to: &t)
        guard let plan = camera.plan(tuning: t, kind: kind) else {
            message = CameraError.notReady.localizedDescription
            ShotLog.write("TOMA sin plan: cámara no lista")
            endFlash()
            busy = false
            return
        }
        let vf = camera.lastViewfinder
        ShotLog.write(String(format: "TOMA %@ · tipo %@%@%@ · config %@ · visor 1/%.0f s ISO %.0f (TET %.1f, AE %@%@, sesgo %+.2f EV) · captura 1/%.0f s ISO %.0f · %ld cuadros · EV modo %+.2f · ganancia ×%.2f · base %@ · zoom %.2f · luces quemadas %.2f%% (+%.1f EV) · sombras %.3f → larga +%.2f EV · hdr ×%.2f · visor mediana %ld",
                             mode.rawValue, kind.rawValue, autoNightNow ? " (noche auto)" : "", flashing ? " · flash" : "",
                             settings.xmlConfig ?? "—", 1 / max(vf.duration, 1e-6), vf.iso, vf.duration * Double(vf.iso),
                             vf.mode, vf.frozen ? ", al tocar el obturador" : "", exposureBias,
                             1 / max(plan.durationSeconds, 1e-6), plan.iso, plan.frameCount, t.shotEV, plan.restoreGain,
                             t.neutralBase ? "HDR+ (curva de la config)" : "iCam", Double(zoom),
                             camera.lastClipped * 100, HighlightMeter.extraEV(camera.lastClipped),
                             camera.lastShadow, plan.shadowBoostEV, plan.restoreGain, camera.lastPreviewMedian) + subjectSummary + sceneNote)
        // Modelo de ruido: el manual de LMC (en ISO de Android) y la escala.
        if let m = t.manualNoise { t.noise = m.model(baseISO: plan.iso / max(plan.analogGain, 1e-3)) }
        if abs(t.noiseScale - 1) > 0.01 { t.noise = t.noise.scaled(t.noiseScale) }
        // Marca de agua (AGC): título, logo y datos de la toma.
        let o = settings.output
        if o.watermark != .none {
            let d = plan.durationSeconds
            let shutterText = d >= 1 ? String(format: "%.1f s", d) : "1/\(Int((1 / max(d, 1e-4)).rounded())) s"
            let info = o.watermarkInfo ? "ISO \(Int(plan.iso.rounded())) · \(shutterText) · \(plan.frameCount) cuadros" : ""
            t.watermark = WatermarkSpec(style: o.watermark, title: o.watermarkTitle.isEmpty ? "iCam" : o.watermarkTitle,
                                        info: info, logo: o.watermarkLogo ? Watermark.loadLogo() : nil)
        }
        pipeline.tuning = t
        let queue = processingQueue
        let state = ShotState()
        state.started = shutterAt
        // El RAW llega siempre con el campo completo: el zoom del visor se aplica
        // en el pipeline. Los frames procesados (frontal) ya vienen con zoom.
        let rawZoom: Float = camera.hasRaw ? Float(camera.residualZoom(zoom, mode: mode)) : 1
        var output = OutputOptions(cropZoom: rawZoom * (mode == .macro ? max(camera.macroCrop, 1) : 1),
                                   aspect: settings.aspect.value,
                                   mirror: settings.useFront && settings.mirrorFront)
        // Recorte al final (después del retrato): profundidad y matte salen de una
        // toma a 1×, con el mismo campo que el RAW.
        output.cropDoneInPipeline = false
        output.metadata = shotMetadata(plan, cropZoom: rawZoom)
        if mode == .portrait {
            output.editableOriginal = true
            output.disparity = disparity
        }
        let apertureText = portraitApertureText
        let session = pipeline.makeSession(plan: plan, portraitMode: mode == .portrait || (mode == .macro && settings.macroBokeh), depth: depth, matte: matte,
                                           output: output) { text in
            Task { @MainActor [weak self] in self?.message = text }
        }
        if kind == .astro || kind == .night {
            session.onPreview = { cg in
                let img = UIImage(cgImage: cg)
                Task { @MainActor [weak self] in if self?.busy == true { self?.capturePreview = img } }
            }
        }
        let total = plan.frameCount
        let perFrame = plan.durationSeconds
        currentShot = state
        canStopCapture = Double(total) * perFrame >= 3
        let keepRAW = settings.saveRAW && camera.hasRaw
        message = kind == .normal ? "Capturando…"
            : String(format: "%@: %d frames de %.2f s · no muevas el teléfono", kind.rawValue, total, perFrame)

        // Zoom por superresolución: se guarda el Bayer crudo de cada cuadro (ver SuperRes).
        let srZoom = output.cropZoom >= SuperRes.minZoom && plan.frameCount >= 2
            && kind != .astro && kind != .longExposure
        camera.captureBurst(plan: plan, keepBayer: srZoom, onFrame: { [weak self] frame, n in
            let bytes = frame.dng.count
            state.enqueue(bytes)
            queue.async {
                defer { state.dequeue(bytes) }
                if n == 1 && keepRAW { state.firstDNG = frame.dng }
                guard state.error == nil, !state.discarded else { return }
                do { try session.add(frame) } catch { state.error = error }
            }
            let left = Double(total - n) * perFrame
            Task { @MainActor in
                self?.shotProgressAt = Date()
                self?.captureLeft = (left, Double(n) / Double(max(total, 1)))
                self?.message = left >= 1
                    ? String(format: "Capturando %d/%d · quedan %.0f s", n, total, left)
                    : "Capturando \(n)/\(total)…"
            }
        }, completion: { [weak self] result in
            Task { @MainActor in
                self?.endFlash()
                // Ráfaga completa: el obturador queda libre y el procesado sigue por
                // detrás (GCam muestra la miniatura girando mientras tanto).
                guard let self, case .success = result, !state.discarded else { return }
                state.captured = Date()
                state.released = true
                self.processingShots += 1
                self.busy = false
                self.message = "Procesando…"
            }
            queue.async {
                if state.discarded {
                    Task { @MainActor in
                        self?.message = "Toma descartada"
                        self?.endShot(state)
                    }
                    return
                }
                if case .failure(let e) = result { state.error = e }
                if let e = state.error {
                    ShotLog.write("ERROR en la captura: \(e.localizedDescription)")
                    Task { @MainActor in
                        self?.message = e.localizedDescription
                        self?.endShot(state)
                    }
                    return
                }
                ShotLog.write("[mem] " + state.queueSummary)
                do {
                    let out = try session.finish()
                    let image = galleryThumbnail(out.heic)
                    Task { @MainActor in
                        self?.saveFinished(out.heic, image: image, summary: out.report.summary, raw: state.firstDNG,
                                           original: out.report.original, aperture: apertureText, state: state)
                    }
                } catch {
                    Task { @MainActor in
                        self?.message = error.localizedDescription
                        self?.endShot(state)
                    }
                }
            }
        })
    }

    /// Brillo de la foto final para medir la exposición: mediana y percentil 25 de la luma (0…255).
    static func lumaStats(_ image: UIImage?) -> String {
        guard let cg = image?.cgImage else { return "" }
        let w = 64, h = 48
        var px = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return "" }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let s = px.sorted()
        return " · luma mediana \(s[s.count / 2]) p25 \(s[s.count / 4])"
    }

    /// Con una toma procesándose, la siguiente se acumula en la cola en serie: sus DNG
    /// esperan en RAM mientras la anterior pasa por su pico (el terminado). Solo se
    /// dispara si la memoria libre cubre lo que midió la telemetría en la toma anterior
    /// (crecimiento de la huella + cola de DNG) con 150 MB de margen. Sin medición
    /// previa (primera toma de la sesión) no se bloquea.
    private func memoryAllowsAnotherShot() -> Bool {
        let grown = PipelineTelemetry.lastShotGrowth
        let free = PipelineTelemetry.available()
        guard grown > 0, free > 0 else { return true }
        let need = grown + UInt64(ShotState.lastQueueBytes) + 150 * 1_048_576
        if free >= need { return true }
        ShotLog.write("[mem] obturador en espera: libre \(PipelineTelemetry.mb(free)) < necesario \(PipelineTelemetry.mb(need))"
                      + " (toma anterior +\(PipelineTelemetry.mb(grown)), cola \(PipelineTelemetry.mb(UInt64(ShotState.lastQueueBytes))))")
        return false
    }

    /// Fin de una toma. Si el obturador ya se había liberado no se toca `busy`,
    /// que puede ser de la foto siguiente.
    private func endShot(_ state: ShotState?) {
        guard let state, state.released else { busy = false; return }
        processingShots = max(processingShots - 1, 0)
    }

    private func saveFinished(_ data: Data?, image: UIImage?, summary: String, raw: Data? = nil,
                              original: Data? = nil, aperture: String = "", state: ShotState? = nil) {
        guard let data else {
            message = "No se pudo capturar"
            endShot(state)
            return
        }
        let loc = settings.saveLocation ? location.last : nil
        let onSaved: (Result<Void, Error>) -> Void = { saved in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.lastImage = image
                self.report = summary
                switch saved {
                case .success:
                    self.message = "Guardada en Fotos"
                    ShotLog.write("LISTA \(summary) · \(data.count / 1024) KB" + Self.lumaStats(image))
                    if let state {
                        let now = Date()
                        let cap = (state.captured ?? now).timeIntervalSince(state.started)
                        ShotLog.write(String(format: "TIEMPOS obturador→ráfaga lista %.2f s · procesado y guardado %.2f s · total %.2f s",
                                             cap, now.timeIntervalSince(state.captured ?? now), now.timeIntervalSince(state.started)))
                    }
                    self.endShot(state)
                case .failure(let e):
                    let ne = e as NSError
                    ShotLog.write("ERROR al guardar: \(ne.domain) \(ne.code) \(ne.localizedDescription) · \(data.count / 1024) KB · \(summary)")
                    self.retrySave(data, image: image, error: e, location: loc, state: state)
                }
            }
        }
        if let original {
            PhotoSaver.savePortrait(original: original, rendered: data, aperture: aperture, rawDNG: raw,
                                    location: loc, completion: onSaved)
        } else {
            PhotoSaver.saveImage(data, rawDNG: raw, location: loc, completion: onSaved)
        }
    }

    /// Si Fotos rechaza el HEIC (PHPhotosErrorDomain 3300 = recurso inválido),
    /// la foto no se pierde: se guarda como JPEG sin el RAW, y el HEIC
    /// rechazado queda en Archivos → iCam → rechazadas para revisarlo.
    private func retrySave(_ data: Data, image: UIImage?, error: Error, location loc: CLLocation?,
                           state: ShotState? = nil) {
        let e = error as NSError
        let dir = GCamPack.documents.appendingPathComponent("rechazadas")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd_HHmmss"
        try? data.write(to: dir.appendingPathComponent("rechazada_\(f.string(from: Date())).heic"))
        // `image` es solo la miniatura: el JPEG de respaldo sale del HEIC a resolución completa.
        guard let jpeg = autoreleasepool(invoking: { UIImage(data: data)?.jpegData(compressionQuality: 0.95) }) else {
            message = "\(e.localizedDescription) (\(e.domain) \(e.code), \(data.count / 1024) KB)"
            endShot(state)
            return
        }
        PhotoSaver.saveImage(jpeg, location: loc, ext: "JPG") { saved in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch saved {
                case .success:
                    self.message = "Guardada como JPEG (Fotos rechazó el HEIC: error \(e.code), \(data.count / 1024) KB)"
                    ShotLog.write("Guardada como JPEG (\(jpeg.count / 1024) KB)")
                case .failure(let e2):
                    ShotLog.write("ERROR también con JPEG: \((e2 as NSError).domain) \((e2 as NSError).code)")
                    self.message = "No se pudo guardar: \(e2.localizedDescription) · HEIC en Archivos → iCam → rechazadas"
                }
                self.endShot(state)
            }
        }
    }

    // MARK: - Video, cámara lenta, paneo cinemático

    private func toggleMovie() {
        if !isRecording { recordingMode = mode }
        let m = recordingMode
        let fps = settings.video.slowMotionFps
        let loc = settings.saveLocation ? location.last : nil
        let aspect = settings.video.aspect, hevc = settings.video.hevc
        camera.toggleRecording { [weak self] result in
            switch result {
            case .failure(let e):
                Task { @MainActor in self?.message = e.localizedDescription }
            case .success(let url):
                let factor: Double? = m == .slowMotion ? Double(fps) / 30 : (m == .cinematicPan ? 2 : nil)
                guard let factor else {
                    Self.finishVideo(url, aspect: aspect, hevc: hevc, location: loc, model: self)
                    return
                }
                Task { @MainActor in self?.message = "Procesando a \(m == .slowMotion ? "\(fps / 30)×" : "½") velocidad…" }
                VideoRetimer.slowDown(url, factor: factor) { r in
                    switch r {
                    case .success(let out): Self.finishVideo(out, aspect: aspect, hevc: hevc, location: loc, model: self)
                    case .failure(let e): Task { @MainActor in self?.message = e.localizedDescription }
                    }
                }
            }
        }
    }

    /// Recorta al formato elegido (si no es 16:9) y guarda. Si el recorte falla
    /// se guarda el original, para no perder la toma.
    nonisolated private static func finishVideo(_ url: URL, aspect: VideoAspect, hevc: Bool,
                                                location: CLLocation?, model: AppModel?) {
        guard let ratio = aspect.ratio else { saveVideo(url, location: location, model: model); return }
        Task { @MainActor in model?.message = "Pasando a \(aspect.rawValue)…" }
        VideoCropper.crop(url, ratio: ratio, hevc: hevc) { r in
            switch r {
            case .success(let out): saveVideo(out, location: location, model: model)
            case .failure:
                saveVideo(url, location: location, model: model)
            }
        }
    }

    nonisolated private static func saveVideo(_ url: URL, location: CLLocation?, model: AppModel?) {
        PhotoSaver.saveVideo(url, location: location) { [weak model] saved in
            Task { @MainActor in
                switch saved {
                case .success: model?.message = "Video guardado en Fotos"
                case .failure(let e): model?.message = e.localizedDescription
                }
            }
        }
    }

    // MARK: - Timelapse y video nocturno

    private func toggleFrames() {
        if mode == .dualVideo { toggleDual(); return }
        if mode.isXiaomiEffect {
            if let x = xiaomi { toggleXiaomi(x) } else { message = "El efecto todavía no está listo" }
            return
        }
        if let rec = frameRecorder {
            camera.frameHandler = nil
            camera.audioHandler = nil
            if mode != .pixelBokeh { camera.depthHandler = nil }
            frameRecorder = nil
            camera.setRecordingFlag(false)
            updateNightPreview()
            if mode == .magicZoom {
                camera.setDollyLock(false)
                if dollyPortrait { camera.setDollyPortrait(false) }
                dollyFlip = nil
                dollyUpright = false
                dollySink.clear()
            }
            message = "Guardando…"
            let loc = settings.saveLocation ? location.last : nil
            let aspect = settings.video.aspect, hevc = settings.video.hevc
            // El HDR se guarda tal cual: recortar re-codifica y perdería el HLG.
            let keepHDR = mode == .pixelHDR
            rec.stop { [weak self] url in
                guard let url else {
                    Task { @MainActor in self?.message = "No se grabó ningún cuadro" }
                    return
                }
                if keepHDR { Self.saveVideo(url, location: loc, model: self); return }
                Self.finishVideo(url, aspect: aspect, hevc: hevc, location: loc, model: self)
            }
            return
        }
        guard let pipeline else { return }
        let kind: FrameModeRecorder.Kind
        switch mode {
        case .timelapse:
            kind = .timelapse(settings.video.timelapseSpeed.rawValue)
        case .magicZoom:
            // Como Xiaomi (SetRotation con la orientación del teléfono): horizontal con franjas
            // de cine 2.39:1, o vertical sin franjas.
            let o = UIDevice.current.orientation
            let landscape = o == .landscapeLeft || o == .landscapeRight
            dollyPortrait = !landscape
            camera.setDollyPortrait(!landscape)
            var shown: CGFloat = zoom
            let tracker = MagicZoomTracker(startZoom: zoom, maxZoom: 4, upsideDown: o == .landscapeRight,
                                           portrait: !landscape,
                                           onZoom: { z in
                if abs(z - shown) >= 0.02 {
                    shown = z
                    Task { @MainActor [weak self] in self?.zoom = z }
                }
            }, onStatus: { text in
                Task { @MainActor [weak self] in self?.message = text }
            }, onState: { state in
                // NORMAL_END de Xiaomi: al llegar al zoom máximo (ZOOM_SCALE_STOP_RECORD = 4) la
                // grabación se corta sola. Si se pierde a la persona con el zoom ya en 2×
                // (ZOOM_SCALE_FORCE_SAVE) se corta y se guarda lo bueno; antes, sigue buscándola.
                let lost = state == .badAlgo || state == .moveOutFrame
                guard state == .normalEnd || lost else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.frameRecorder != nil, self.mode == .magicZoom else { return }
                    if lost && self.zoom < 2 { return }
                    self.toggleFrames()
                }
            })
            camera.setDollyLock(true)
            message = "Zoom mágico: buscando a la persona…"
            kind = .magicZoom(tracker, flip: o == .landscapeRight)
        case .pixelHDR:
            guard camera.pixelHDRReady else {
                message = "Video HDR Pixel necesita Apple Log (iPhone 15 Pro o posterior)"
                return
            }
            kind = .pixelHDR
        case .pixelStable:
            let eis = PixelEIS()
            let cam = camera
            eis.fieldOfView = cam.videoFieldOfView
            eis.zoomFactor = { cam.deviceZoomFactor }
            eis.start()
            kind = .pixelStable(eis)
        case .pixelBokeh:
            guard let live = bokehLive else { message = "El desenfoque todavía no está listo"; return }
            kind = .pixelBokeh(live)
        default:
            kind = .night
        }
        let rec = FrameModeRecorder(kind: kind, metal: pipeline.metal, tuning: tuning, hevc: settings.video.hevc,
                                    bitrate: settings.video.bitrate, stereo: settings.video.audioMode == .stereo)
        if case .pixelHDR = kind {
            let cam = camera
            rec.brightnessValue = { cam.sceneBrightnessValue }
        }
        if case .night = kind {
            let cam = camera
            rec.isoValue = { cam.currentISO }
            let sink = nightSink
            rec.onOutput = { pb, t in sink.show(pb, at: t) }
        }
        if case .magicZoom(_, let flip) = kind {
            let sink = dollySink
            rec.onOutput = { pb, t in sink.show(pb, at: t) }
            rec.expectPortrait = dollyPortrait
            if dollyPortrait || !settings.video.cinemaBars { rec.cinemaBand = 1 }
            dollyUpright = dollyPortrait
            dollyFlip = dollyPortrait ? false : flip
        }
        if case .pixelBokeh(let live) = kind {
            let sink = live.sink
            rec.onOutput = { pb, t in sink.show(pb, at: t) }
        }
        frameRecorder = rec
        // Cámara rápida de Xiaomi: tope de duración (FAST_MOTION_DURATION, en minutos).
        if mode == .timelapse, settings.video.timelapseMinutes > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(settings.video.timelapseMinutes) * 60) { [weak self] in
                guard let self, self.frameRecorder === rec else { return }
                self.toggleFrames()
            }
        }
        camera.frameHandler = { rec.handle($0) }
        camera.audioHandler = { rec.handleAudio($0) }
        camera.setRecordingFlag(true)
    }

    // MARK: - Panorama y Photo Sphere

    private func toggleStitch() {
        if let s = stitch {
            camera.frameHandler = nil
            camera.lockExposure(false)
            stitch = nil
            camera.setRecordingFlag(false)
            guard let pipeline else { return }
            busy = true
            message = "Uniendo \(s.count) fotos…"
            let ctx = pipeline.decoder.ciContext
            processingQueue.async { [weak self] in
                do {
                    let out = try s.render(ciContext: ctx)
                    let img = galleryThumbnail(out.data)
                    Task { @MainActor in
                        self?.saveFinished(out.data, image: img,
                                           summary: "\(s.kind == .panorama ? "Panorama" : "Photo Sphere") · \(s.count) fotos")
                    }
                } catch {
                    Task { @MainActor in
                        self?.message = "Hacen falta al menos 2 fotos: girá más despacio"
                        self?.busy = false
                    }
                }
            }
            return
        }
        guard let pipeline else { return }
        do {
            let s = try StitchSession(kind: mode == .panorama ? .panorama : .sphere, metal: pipeline.metal,
                                      fieldOfViewLong: camera.fieldOfViewLong)
            stitch = s
            stitchCount = 0
            camera.lockExposure(true)
            let haptic = UIImpactFeedbackGenerator(style: .light)
            camera.frameHandler = { [weak self] sample in
                if s.offer(sample) {
                    let n = s.count
                    Task { @MainActor in
                        haptic.impactOccurred()
                        self?.stitchCount = n
                        self?.message = "\(n) fotos · seguí girando"
                        if n >= s.capacity { self?.toggleStitch() }
                    }
                }
            }
            camera.setRecordingFlag(true)
            message = mode == .panorama ? "Girá despacio hacia un lado" : "Apuntá en todas direcciones"
        } catch {
            message = error.localizedDescription
        }
    }

    private func recordingChanged(_ rec: Bool) {
        isRecording = rec
        recordTimer?.invalidate()
        recordSeconds = 0
        if rec {
            recordTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.recordSeconds += 1 }
            }
        }
    }
}


// MARK: - Vista principal

struct ContentView: View {
    @StateObject private var model = AppModel()
    @State private var showSettings = false
    @State private var showMore = false
    @State private var showLook = false
    /// Panel "•••" con las opciones secundarias del modo.
    @State private var showTray = false
    @Environment(\.scenePhase) private var scenePhase
    /// Cómo se usa el modo (Clon, Congelar tiempo, Vlog…): se muestra la primera vez.
    @State private var tutorial: ModeTutorial?
    @State private var pickMusic = false

    private var previewAspect: CGFloat { model.mode.pipeline == .raw ? 3.0 / 4.0 : 9.0 / 16.0 }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraPreview(session: model.camera.session,
                          onTap: { d, v in model.tapped(devicePoint: d, viewPoint: v) },
                          onLongPress: { d, v in model.tapped(devicePoint: d, viewPoint: v, lock: true) },
                          onPinch: { s, e in model.pinched(s, ended: e) },
                          onHardwareShutter: { model.shutter() },
                          volumeShutter: model.settings.volumeShutter,
                          onLayer: { model.previewLayer = $0 })
                .scaleEffect(model.previewScale)
                .ignoresSafeArea()
                .clipped()
            if model.livePortraitOn && model.mode == .portrait {
                DollyPreviewView(sink: model.livePortrait.sink, flip: false, upright: true)
                    .ignoresSafeArea()
                    .clipped()
                    .allowsHitTesting(false)
            }
            if model.bokehLiveOn && model.mode == .pixelBokeh, let live = model.bokehLive {
                DollyPreviewView(sink: live.sink, flip: false, upright: true)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
            if model.xiaomiOn && model.mode.isXiaomiEffect, let x = model.xiaomi {
                // Modos de Xiaomi: el visor muestra el efecto en vivo (como updatePreview de MIUI).
                DollyPreviewView(sink: x.sink, flip: false, upright: true)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
            if model.nightPreviewOn && model.mode == .nightVideo {
                // Video nocturno: el visor muestra los cuadros ya procesados (lo que se graba).
                DollyPreviewView(sink: model.nightSink, flip: false, upright: true)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
            if model.dualOn && model.mode == .dualVideo, let sink = model.dualSink {
                DollyPreviewView(sink: sink, flip: false, upright: true)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
            if let flip = model.dollyFlip {
                DollyPreviewView(sink: model.dollySink, flip: flip, upright: model.dollyUpright)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
            if let img = model.capturePreview {
                // Astro/Noche: lo fusionado hasta ahora va reemplazando al visor.
                Image(uiImage: img).resizable().scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }

            GeometryReader { geo in
                let w = geo.size.width
                let h = w / previewAspect
                let frame = CGRect(x: 0, y: (geo.size.height - h) / 2, width: w, height: h)
                ZStack {
                    // Todo lo que no sale en la foto/video va en negro (con zoom digital el visor
                    // escalado se veía detrás de los botones y parecía parte de la toma).
                    if model.dollyFlip == nil { aspectMask(in: frame, full: geo.size) }
                    GridOverlay(kind: model.settings.grid)
                        .frame(width: frame.width, height: frame.height)
                        .position(x: frame.midX, y: frame.midY)
                    if model.settings.showLevel {
                        LevelOverlay(roll: model.roll)
                            .position(x: frame.midX, y: frame.midY)
                    }
                    if let p = model.focusPoint {
                        Circle().stroke(Color.white, lineWidth: 1.5).frame(width: 64, height: 64)
                            .position(p)
                    }
                    if model.settings.subjectAI {
                        ForEach(model.subjectBoxes) { b in
                            SubjectBoxView(box: b).position(x: b.rect.midX, y: b.rect.midY)
                        }
                    }
                    if let c = model.countdown {
                        Text("\(c)").font(.system(size: 96, weight: .thin)).foregroundColor(.white)
                            .position(x: frame.midX, y: frame.midY)
                    }
                }
            }
            .allowsHitTesting(false)
            .ignoresSafeArea()

            if model.resuming {
                // Volviendo de segundo plano: el último cuadro congelado se oscurece un
                // momento hasta el primer cuadro nuevo (sin cartel: el usuario lo prefirió así).
                Color.black.opacity(0.55)
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            VStack(spacing: 8) {
                topBar
                // Lo del medio (deslizadores y panel de ajustes) va superpuesto: si no entra,
                // tapa el visor en vez de empujar la barra de arriba debajo del reloj.
                Color.clear
                    .frame(maxHeight: .infinity)
                    .overlay(alignment: .bottom) {
                        VStack(spacing: 8) {
                            if showTray && !model.isRecording {
                                trayPanel
                            } else if showLook && model.mode.isPhoto && !model.isRecording {
                                lookPanel
                            } else {
                                sideControls
                            }
                        }
                    }
                messages
                zoomBar
                modePicker
                bottomBar
            }
        }
        .onAppear { model.start() }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .active: model.appBecameActive()
            case .background: model.appWentBackground()
            default: break
            }
        }
        .onChange(of: showSettings) { model.settingsOpen = $0 }
        .onChange(of: model.mode) { m in
            showTray = false
            if let t = ModeTutorial.forMode(m), !ModeTutorial.seen(t) { tutorial = t }
        }
        .sheet(item: $tutorial) { t in
            ModeTutorialView(tutorial: t) { ModeTutorial.markSeen(t); tutorial = nil }
        }
        .fileImporter(isPresented: $pickMusic, allowedContentTypes: [.audio]) { result in
            if case .success(let url) = result { model.setVlogMusic(url) }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(model: model)
        }
        .sheet(isPresented: $showMore) {
            MoreModesView(current: model.mode.family) { m in
                model.selectFamily(m)
                showMore = false
            }
        }
    }

    private func aspectMask(in frame: CGRect, full: CGSize) -> some View {
        let a = model.mode.pipeline == .raw ? CGFloat(model.settings.aspect.value) : 0
        var inner = frame
        if a > 0 {
            if frame.width / frame.height > a {
                inner.size.width = frame.height * a
                inner.origin.x = frame.midX - inner.width / 2
            } else {
                inner.size.height = frame.width / a
                inner.origin.y = frame.midY - inner.height / 2
            }
        }
        return Path { p in
            p.addRect(CGRect(origin: .zero, size: full))
            p.addRect(inner)
        }
        .fill(Color.black, style: FillStyle(eoFill: true))
    }

    // Barra superior: como la cámara de iOS, solo lo principal de cada modo (2 o 3
    // controles); el resto va en el panel de "•••" (trayPanel).
    private var topBar: some View {
        HStack(spacing: 10) {
            if model.isRecording {
                Label(String(format: "%02d:%02d", model.recordSeconds / 60, model.recordSeconds % 60),
                      systemImage: model.mode.pipeline == .stitch ? "photo.stack" : "record.circle")
                    .foregroundColor(.red).chip()
            } else {
                // Si los botones del modo no entran, se deslizan (antes se encimaban).
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) { topChips }
                }
            }
            Spacer(minLength: 4)
            if !model.isRecording && model.mode.pipeline != .stitch {
                Button { withAnimation(.easeOut(duration: 0.2)) { showTray.toggle(); if showTray { showLook = false } } } label: {
                    Image(systemName: "ellipsis").font(.body.bold()).chip(highlight: showTray)
                }
            }
            Button { model.hideFocus(); showSettings = true } label: {
                Image(systemName: "gearshape").foregroundColor(.white).font(.title3)
            }
            .disabled(model.busy || model.isRecording)
        }
        .padding(.horizontal)
        .padding(.top, 8)
    }

    // MARK: - Controles principales de cada modo (arriba)

    @ViewBuilder private var topChips: some View {
        let m = model.mode
        switch m {
        case .photo:
            aiChip
            flashNightChip
            mp48Chip
            lookChip
            rawChip
        case .highRes:
            aiChipOff
            mp48Chip
            lookChip
            rawChip
        case .portrait:
            aiChip
            flashNightChip
            lookChip
        case .night:
            Button { model.cycleAstro() } label: {
                Label(model.astroChoice == .auto ? "Auto" : model.astroChoice.rawValue,
                      systemImage: model.astroActive ? "sparkles" : "moon.fill")
                    .chip(highlight: model.astroActive)
            }
            nightLengthChip
            moonChip
        case .macro:
            aiChip
            lookChip
            if model.camera.hasTelephoto {
                Button { model.settings.macroTele.toggle() } label: {
                    Label(model.settings.macroTele ? "Tele" : "Ultra", systemImage: "camera.macro").chip()
                }
            }
        case .longExposure:
            longExposureMenu
            Menu {
                Picker("Duración", selection: $model.tuning.longExposureSeconds) {
                    ForEach([1.0, 1.5, 2.0, 2.5, 3.0, 4.0, 5.0], id: \.self) { Text(String(format: "%.1f s", $0)).tag($0) }
                }
            } label: { Label(String(format: "%.1f s", model.tuning.longExposureSeconds), systemImage: "timer").chip() }
        case .video:
            videoNightChip
            videoStyleMenu
            videoFormatChip(fps: [24, 30, 60])
            torchChip
        case .slowMotion:
            Menu {
                Picker("Cámara lenta", selection: $model.settings.video.slowMotionFps) {
                    Text("120 fps (¼)").tag(120); Text("240 fps (⅛)").tag(240)
                }
            } label: {
                Label("\(model.settings.video.slowMotionFps) fps", systemImage: "slowmo").chip()
            }
            torchChip
        case .timelapse:
            Menu {
                Picker("Velocidad", selection: $model.settings.video.timelapseSpeed) {
                    ForEach(TimelapseSpeed.allCases) { Text($0.label).tag($0) }
                }
            } label: {
                Label(model.settings.video.timelapseSpeed.label, systemImage: "timelapse").chip()
            }
        case .cinematicPan, .pixelStable:
            videoStyleMenu
            torchChip
        case .nightVideo:
            videoNightChip
            videoStyleMenu
            Menu {
                Picker("Brillo", selection: $model.tuning.nightVideoGain) {
                    ForEach([Float(1), 1.5, 2, 3, 4], id: \.self) { Text(String(format: "×%.1f", $0)).tag($0) }
                }
            } label: { Label(String(format: "×%.1f", model.tuning.nightVideoGain), systemImage: "sun.max").chip() }
            torchChip
        case .magicZoom:
            Button { model.settings.video.cinemaBars.toggle() } label: {
                Label(model.settings.video.cinemaBars ? "Cine 2.39" : "Sin franjas", systemImage: "film")
                    .chip(highlight: model.settings.video.cinemaBars)
            }
        case .pixelHDR:
            videoFormatChip(fps: [24, 30])
        case .pixelBokeh:
            videoStyleMenu
            Menu {
                Picker("Desenfoque", selection: $model.settings.video.bokehStrength) {
                    Text("f/1.4 · máximo").tag(2.0)
                    Text("f/2").tag(1.4)
                    Text("f/2.8 · como Pixel").tag(1.0)
                    Text("f/4").tag(0.7)
                    Text("f/8 · suave").tag(0.35)
                }
            } label: {
                Label(model.bokehAperture, systemImage: "camera.aperture").chip()
            }
            Button { model.resetBokehFocus() } label: {
                Label(model.bokehStateText, systemImage: model.bokehStateIcon)
                    .chip(highlight: model.bokehState == .person || model.bokehState == .depth)
            }
        case .ambilight:
            longExposureMenu
        case .parallelWorld:
            Button { model.settings.video.mirrorHorizontal.toggle() } label: {
                Label(model.settings.video.mirrorHorizontal ? "Horizontal" : "Vertical",
                      systemImage: model.settings.video.mirrorHorizontal ? "rectangle.split.2x1" : "rectangle.split.1x2").chip()
            }
            .disabled(model.isRecording)
        case .timeFreeze:
            Button { model.xiaomiFreeze() } label: {
                Label("Congelar", systemImage: "snowflake").chip(highlight: model.xiaomiCount > 0)
            }
            Button { model.settings.video.freezeBackground.toggle() } label: {
                Text(model.settings.video.freezeBackground ? "Fondo" : "Persona").chip()
            }
            .disabled(model.isRecording)
            if model.xiaomiCount > 0 {
                Button { model.xiaomiReset() } label: { Image(systemName: "arrow.counterclockwise").chip() }
            }
        case .clone:
            Button { model.settings.video.cloneVideo.toggle() } label: {
                Label(model.settings.video.cloneVideo ? "Video" : "Foto",
                      systemImage: model.settings.video.cloneVideo ? "video" : "camera").chip()
            }
            .disabled(model.isRecording)
            if !model.settings.video.cloneVideo && model.xiaomiCount > 0 {
                Button { model.cloneSave() } label: {
                    Label("Guardar \(model.xiaomiCount)", systemImage: "square.and.arrow.down").chip(highlight: true)
                }
                Button { model.cloneUndo() } label: { Image(systemName: "arrow.uturn.backward").chip() }
            }
        case .superMoon:
            moonChip
            lookChip
            rawChip
        case .vlog:
            Button { model.joinVlog() } label: {
                Label("Unir \(model.xiaomiCount)", systemImage: "film.stack").chip(highlight: model.xiaomiCount > 1)
            }
            .disabled(model.isRecording || model.xiaomiCount == 0)
            Menu {
                Button { pickMusic = true } label: { Label("Elegir canción…", systemImage: "music.note") }
                if model.vlogMusic != nil {
                    Button(role: .destructive) { model.setVlogMusic(nil) } label: { Label("Sin música", systemImage: "speaker.slash") }
                }
            } label: {
                Label(model.vlogMusic.map { $0.deletingPathExtension().lastPathComponent } ?? "Música",
                      systemImage: "music.note").chip(highlight: model.vlogMusic != nil)
            }
            .disabled(model.isRecording)
        case .slowShutter, .exposureDelay:
            longExposureMenu
        case .dualVideo, .panorama, .photosphere:
            EmptyView()
        }
    }

    // MARK: - Opciones que antes eran modos sueltos

    /// 48 MP (antes "Alta resolución" en el carrusel).
    @ViewBuilder private var mp48Chip: some View {
        if model.camera.supports48MP {
            Button { model.toggle48MP() } label: {
                Text("48MP").chip(highlight: model.mode == .highRes)
            }
        }
    }

    /// Superluna dentro de Noche.
    private var moonChip: some View {
        Button { model.toggleMoon() } label: {
            Label("Luna", systemImage: "moon.circle").chip(highlight: model.mode == .superMoon)
        }
    }

    /// Luna de Video: Auto (A), siempre o apagada, como el botón de Foto.
    private var videoNightChip: some View {
        Button { model.cycleVideoNight() } label: {
            Group {
                switch model.videoNight {
                case .auto:
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "moon.fill")
                        Text("A").font(.system(size: 8, weight: .heavy)).offset(x: 5, y: -3)
                    }
                case .on: Image(systemName: "moon.fill")
                case .off: Image(systemName: "moon.zzz")
                }
            }
            .chip(highlight: model.mode == .nightVideo)
        }
    }

    /// Estilo de Video (MIUI: los botones de la barra de Video, no modos aparte).
    private var videoStyleMenu: some View {
        Menu {
            ForEach(CaptureMode.videoStyles) { m in
                Button { model.setVideoStyle(m) } label: {
                    Label(m.videoStyleName, systemImage: m.videoStyleIcon)
                }
            }
        } label: {
            let current = model.mode == .nightVideo ? CaptureMode.video : model.mode
            Label(current == .video ? "Estilo" : current.videoStyleName, systemImage: current.videoStyleIcon)
                .chip(highlight: current != .video)
        }
    }

    /// Larga exposición de MIUI: escenas y los submodos que antes eran modos sueltos.
    private var longExposureMenu: some View {
        Menu {
            Section("Foto de larga exposición (Xiaomi)") {
                ForEach(AmbilightScene.allCases) { sc in
                    Button {
                        model.settings.video.ambilightScene = sc
                        if model.mode != .ambilight { model.mode = .ambilight }
                    } label: { Label(sc.label, systemImage: sc.icon) }
                }
            }
            Section("Otros") {
                ForEach(CaptureMode.longExposureVariants) { m in
                    Button { model.mode = m } label: { Label(m.longExposureName, systemImage: m.icon) }
                }
            }
        } label: {
            if model.mode == .ambilight {
                Label(model.settings.video.ambilightScene.label, systemImage: model.settings.video.ambilightScene.icon).chip()
            } else {
                Label(model.mode.longExposureName, systemImage: model.mode.icon).chip()
            }
        }
        .disabled(model.isRecording)
    }

    // MARK: - Panel "•••": el resto de las opciones del modo

    private static let videoAudioModes: [CaptureMode] = [.video, .slowMotion, .cinematicPan, .nightVideo,
                                                         .magicZoom, .pixelHDR, .pixelStable, .pixelBokeh,
                                                         .slowShutter, .parallelWorld, .timeFreeze, .vlog]

    private var trayPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(model.mode.rawValue).font(.caption.bold()).foregroundColor(.white.opacity(0.6))
            // Cada botón ocupa lo que mide su texto y salta de renglón si no entra
            // (con la grilla de ancho fijo "Enfoque manual" quedaba tapado por "EXP±").
            FlowLayout(spacing: 10) {
                trayChips
            }
            if model.mode == .video {
                // Clip de referencia de la estabilización elegida (GCam lo muestra al elegirla).
                StabilizationPreview(mode: model.settings.video.stabilization)
                Text(model.settings.video.stabilization.detail).font(.caption2).foregroundColor(.white.opacity(0.7))
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 18).fill(Color.black.opacity(0.75)))
        .padding(.horizontal, 12)
    }

    @ViewBuilder private var trayChips: some View {
        let m = model.mode
        if m.pipeline == .raw {
            Button { cycleTimer() } label: {
                Label(model.settings.timer == 0 ? "Sin timer" : "\(model.settings.timer) s", systemImage: "timer").chip()
            }
            Button { cycleAspect() } label: { Label(model.settings.aspect.rawValue, systemImage: "aspectratio").chip() }
        }
        Button { cycleGrid() } label: {
            Label("Grilla", systemImage: "grid").chip(highlight: model.settings.grid != .none)
        }
        if m == .portrait || m == .night || m == .macro { rawChip }
        if m == .photo || m == .highRes || m == .portrait {
            Menu {
                Picker("Cuadros", selection: m == .portrait ? $model.tuning.portraitFrameCount : $model.tuning.burstCount) {
                    ForEach([4, 6, 8, 10, 12, 15, 20, 30], id: \.self) { Text("\($0) cuadros").tag($0) }
                }
            } label: {
                Label("\(m == .portrait ? model.tuning.portraitFrameCount : model.tuning.burstCount) cuadros",
                      systemImage: "square.stack.3d.up").chip()
            }
        }
        // "Look RN8P" no se muestra: con el tono MGC real (el normal) el ajuste no se aplica.
        if m == .macro {
            Button { model.settings.macroBokeh.toggle() } label: {
                Label("Fondo", systemImage: "camera.aperture").chip(highlight: model.settings.macroBokeh)
            }
        }
        if m == .timelapse {
            // Cámara rápida de Xiaomi: tope de duración (FAST_MOTION_DURATION_*, minutos).
            Menu {
                Picker("Duración", selection: $model.settings.video.timelapseMinutes) {
                    ForEach(VideoSettings.timelapseMinuteSteps, id: \.self) { Text($0 == 0 ? "Sin tope" : "\($0) min").tag($0) }
                }
            } label: {
                Label(model.settings.video.timelapseMinutes == 0 ? "Sin tope" : "\(model.settings.video.timelapseMinutes) min",
                      systemImage: "hourglass").chip(highlight: model.settings.video.timelapseMinutes > 0)
            }
        }
        if m == .video {
            Menu {
                Picker("Estabilización", selection: $model.settings.video.stabilization) {
                    ForEach(VideoStabilization.allCases) { Text($0.label).tag($0) }
                }
            } label: {
                Label("Estabilización: \(model.settings.video.stabilization.label)",
                      systemImage: model.settings.video.stabilization == .off ? "hand.raised.slash" : "hand.raised").chip()
            }
        }
        if m == .video || m == .cinematicPan {
            Menu {
                Picker("Formato", selection: $model.settings.video.aspect) {
                    ForEach(VideoAspect.allCases) { Text($0.rawValue).tag($0) }
                }
            } label: {
                Label(model.settings.video.aspect.rawValue, systemImage: "aspectratio")
                    .chip(highlight: model.settings.video.aspect != .native)
            }
        }
        if [CaptureMode.video, .slowMotion, .cinematicPan, .pixelHDR].contains(m) {
            Menu {
                Toggle("HEVC (H.265)", isOn: $model.settings.video.hevc)
                Picker("Bitrate", selection: $model.settings.video.bitrate) {
                    ForEach(VideoSettings.bitrateSteps, id: \.self) { Text($0 == 0 ? "Automático" : "\($0) Mbps").tag($0) }
                }
            } label: {
                Label((model.settings.video.hevc ? "HEVC" : "H.264")
                      + (model.settings.video.bitrate == 0 ? "" : " \(model.settings.video.bitrate)M"),
                      systemImage: "film.stack").chip()
            }
        }
        if Self.videoAudioModes.contains(m) {
            Menu {
                Picker("Micrófono", selection: $model.settings.video.mic) {
                    ForEach(MicInput.allCases) { Text($0.rawValue).tag($0) }
                }
                Picker("Sonido", selection: $model.settings.video.audioMode) {
                    ForEach(AudioMode.allCases) { Text($0.rawValue).tag($0) }
                }
                if #available(iOS 18.0, *) {
                    Toggle("Reducir ruido de viento", isOn: $model.settings.video.windReduction)
                }
            } label: {
                Label(model.settings.video.audioMode.rawValue,
                      systemImage: model.settings.video.mic == .external ? "mic.badge.plus" : "mic").chip()
            }
        }
        if (m == .magicZoom || m == .pixelHDR || m == .timelapse || m == .pixelBokeh), model.camera.hasTorch {
            torchChip
        }
        ForEach(LMCButton.trayButtons.filter { $0.applies(to: m) }) { lmcChip($0) }
        if let t = ModeTutorial.forMode(m) {
            Button { showTray = false; tutorial = t } label: {
                Label("Cómo se usa", systemImage: "questionmark.circle").chip()
            }
        }
    }

    // MARK: - Piezas compartidas

    private var lookChip: some View {
        Button { withAnimation(.easeOut(duration: 0.2)) { showLook.toggle(); if showLook { showTray = false } } } label: {
            Label(model.mode == .portrait ? apertureLabel : "Ajustes",
                  systemImage: model.mode == .portrait ? "camera.aperture" : "slider.horizontal.3")
                .chip(highlight: showLook)
        }
    }

    /// En 48MP la Cámara AI no actúa (toma ProRAW única): el botón queda gris, tachado
    /// y deshabilitado, como hace MIUI con los botones que no aplican al modo.
    private var aiChipOff: some View {
        Text("AI")
            .chip()
            .opacity(0.4)
            .overlay(
                GeometryReader { g in
                    Path { p in
                        p.move(to: CGPoint(x: 6, y: g.size.height - 4))
                        p.addLine(to: CGPoint(x: g.size.width - 6, y: 4))
                    }
                    .stroke(Color.white.opacity(0.8), lineWidth: 1.5)
                }
            )
            .allowsHitTesting(false)
            .accessibilityLabel("Cámara AI no disponible en 48MP")
    }

    /// Botón AI de MIUI: "AI" apagado; amarillo encendido; con escena, su ícono.
    private var aiChip: some View {
        Button { model.settings.sceneAI.toggle() } label: {
            if model.settings.sceneAI, let s = model.aiScene {
                Label(s.name, systemImage: s.symbol).chip(highlight: true)
            } else {
                Text("AI").chip(highlight: model.settings.sceneAI)
            }
        }
    }

    @ViewBuilder private var rawChip: some View {
        if model.camera.hasRaw {
            Button { model.settings.saveRAW.toggle() } label: {
                Text("RAW").chip(highlight: model.settings.saveRAW)
            }
        }
    }

    @ViewBuilder private var torchChip: some View {
        if model.camera.hasTorch {
            Button { model.torch.toggle() } label: {
                Image(systemName: model.torch ? "flashlight.on.fill" : "flashlight.off.fill").chip(highlight: model.torch)
            }
        }
    }

    /// Flash + Visión Nocturna automática en un solo botón, como GCam. Amarillo = la próxima
    /// foto sale con Noche (o con flash).
    private var flashNightChip: some View {
        Button { model.cycleFlashNight() } label: {
            Group {
                if model.flashNightIcon == "moon.circle" {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "moon.fill")
                        Text("A").font(.system(size: 8, weight: .heavy)).offset(x: 5, y: -3)
                    }
                } else {
                    Image(systemName: model.flashNightIcon)
                }
            }
            .chip(highlight: model.nightWillApply || model.useFlashNow)
        }
    }

    @ViewBuilder private var nightLengthChip: some View {
        if model.astroActive {
            Menu {
                Picker("Duración Astro", selection: $model.tuning.astroDuration) {
                    ForEach(AstroDuration.allCases) { Text($0.label).tag($0) }
                }
            } label: { Label(model.tuning.astroDuration.label, systemImage: "hourglass").chip() }
        } else {
            Menu {
                Picker("Cuadros a mano", selection: $model.tuning.nightFrameCount) {
                    ForEach([6, 9, 12, 15, 20, 30, 45, 60], id: \.self) { Text("\($0) cuadros").tag($0) }
                }
            } label: { Label("\(model.tuning.nightFrameCount)", systemImage: "square.stack.3d.up").chip() }
        }
    }

    private func videoFormatChip(fps: [Int]) -> some View {
        Menu {
            Picker("Resolución", selection: $model.settings.video.resolution) {
                ForEach(VideoResolution.allCases) { Text($0.rawValue).tag($0) }
            }
            Picker("FPS", selection: $model.settings.video.fps) {
                ForEach(fps, id: \.self) { Text("\($0) fps").tag($0) }
            }
        } label: {
            Text("\(model.settings.video.resolution.rawValue) · \(min(model.settings.video.fps, fps.max() ?? 60))").chip()
        }
    }


    /// AF, EXP± y seguir sujeto (botones de LMC de uso a mano), en el panel "•••".
    private func lmcChip(_ b: LMCButton) -> some View {
        Button { model.toggle(b) } label: {
            Label(b.title, systemImage: b.symbol).chip(highlight: model.isOn(b))
        }
        .disabled(model.busy)
    }

    // MARK: - Ajustes rápidos de imagen (como el panel de GCam)

    /// Desenfoque mostrado como apertura: más chico = más desenfoque (f/1.4 ≈ el de GCam).
    private var fNumber: Float { 0.0168 / max(model.tuning.portraitBlur, 0.001) }
    private var apertureLabel: String {
        model.tuning.portraitBlurAuto ? "f/ Auto" : String(format: "f/%.1f", fNumber)
    }
    /// Aperturas fijas, como en las apps de cámara (nil = automático).
    private static let apertures: [Float?] = [nil, 1.4, 2, 2.8, 4, 8]

    private var aperturePresets: some View {
        HStack(spacing: 6) {
            ForEach(Self.apertures.indices, id: \.self) { i in
                let f = Self.apertures[i]
                let selected = f == nil ? model.tuning.portraitBlurAuto
                    : (!model.tuning.portraitBlurAuto && abs(fNumber - f!) < 0.05)
                Button {
                    if let f {
                        model.tuning.portraitBlurAuto = false
                        model.tuning.portraitBlur = Tuning.blur(forAperture: f)
                    } else {
                        model.tuning.portraitBlurAuto = true
                    }
                } label: {
                    Text(f.map { String(format: $0 < 2 || $0 == 2.8 ? "%.1f" : "%.0f", $0) } ?? "Auto")
                        .font(.caption.bold())
                        .foregroundColor(selected ? .black : .white)
                        .padding(.horizontal, 9).padding(.vertical, 6)
                        .background(Capsule().fill(selected ? Color.yellow : Color.white.opacity(0.15)))
                }
            }
        }
    }

    private var lookPanel: some View {
        VStack(spacing: 6) {
            if model.mode == .portrait {
                aperturePresets
                if !model.tuning.portraitBlurAuto {
                    quickSlider("Ajuste fino", Binding(get: { fNumber },
                                                       set: { model.tuning.portraitBlur = Tuning.blur(forAperture: $0) }),
                                0.6...8, "f/%.1f", reversed: true)
                }
                quickSlider("Fondo mínimo", $model.tuning.portraitMinBlur, 0...1, "%.0f%%", scale: 100)
            }
            quickSlider("Saturación", $model.tuning.lookSaturation, 0...2, "×%.2f")
            quickSlider("Contraste local", $model.tuning.lookClarity, 0...2.5, "×%.2f")
            quickSlider("Nitidez", $model.tuning.sharpenGlobalScale, 0...1.5, "×%.2f")
            Button("Restablecer") {
                let d = Tuning()
                model.tuning.portraitBlur = d.portraitBlur
                model.tuning.portraitBlurAuto = d.portraitBlurAuto
                model.tuning.portraitMinBlur = d.portraitMinBlur
                model.tuning.lookSaturation = d.lookSaturation
                model.tuning.lookClarity = d.lookClarity
                model.tuning.sharpenGlobalScale = d.sharpenGlobalScale
            }
            .font(.caption).foregroundColor(.yellow)
        }
        .padding(10)
        .background(Color.black.opacity(0.6))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal)
        .transition(.opacity)
    }

    private func quickSlider(_ title: String, _ value: Binding<Float>, _ range: ClosedRange<Float>,
                             _ format: String, scale: Float = 1, reversed: Bool = false) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.caption).foregroundColor(.white).frame(width: 104, alignment: .leading)
            Slider(value: reversed ? Binding(get: { range.upperBound + range.lowerBound - value.wrappedValue },
                                             set: { value.wrappedValue = range.upperBound + range.lowerBound - $0 })
                                   : value, in: range)
                .tint(.yellow)
            Text(String(format: format, value.wrappedValue * scale))
                .font(.caption.monospacedDigit()).foregroundColor(.white).frame(width: 52, alignment: .trailing)
        }
    }

    private func cycleTimer() {
        let opts = [0, 3, 10]
        let i = opts.firstIndex(of: model.settings.timer) ?? 0
        model.settings.timer = opts[(i + 1) % opts.count]
    }

    private func cycleAspect() {
        let all = AppSettings.Aspect.allCases
        let i = all.firstIndex(of: model.settings.aspect) ?? 0
        model.settings.aspect = all[(i + 1) % all.count]
    }

    private func cycleGrid() {
        let all = AppSettings.Grid.allCases
        let i = all.firstIndex(of: model.settings.grid) ?? 0
        model.settings.grid = all[(i + 1) % all.count]
    }

    // Exposición (tras tocar) y enfoque manual, a la derecha como en GCam.
    @ViewBuilder private var sideControls: some View {
        HStack {
            Spacer()
            VStack(spacing: 14) {
                if model.focusPoint != nil || model.isOn(.expSlide) {
                    VStack(spacing: 2) {
                        Image(systemName: "sun.max").foregroundColor(.white)
                        Slider(value: $model.exposureBias, in: -2...2)
                            .frame(width: 150)
                            .rotationEffect(.degrees(-90))
                            .frame(width: 30, height: 150)
                        Text(String(format: "%+.1f", model.exposureBias)).font(.caption2).foregroundColor(.white)
                    }
                }
                if model.settings.manualFocusControl && model.mode.pipeline != .stitch {
                    VStack(spacing: 2) {
                        Image(systemName: "scope").foregroundColor(model.manualFocusOn ? .yellow : .white)
                        Slider(value: Binding(get: { model.manualFocus }, set: { model.setManualFocus($0) }), in: 0...1)
                            .frame(width: 150)
                            .rotationEffect(.degrees(-90))
                            .frame(width: 30, height: 150)
                        Button("AF") { model.setManualFocus(nil) }
                            .font(.caption2.bold())
                            .foregroundColor(model.manualFocusOn ? .white : .yellow)
                    }
                }
            }
            .padding(.trailing, 12)
        }
    }

    @ViewBuilder private var messages: some View {
        if !model.message.isEmpty {
            Text(model.message)
                .font(.footnote)
                .padding(8)
                .background(Color.black.opacity(0.6))
                .foregroundColor(.white)
                .cornerRadius(8)
        }
        if !model.report.isEmpty && model.mode.pipeline == .raw {
            Text(model.report)
                .font(.caption2.monospaced())
                .foregroundColor(.white.opacity(0.75))
                .padding(.horizontal)
        }
        Text(model.cameraStatus)
            .font(.caption2)
            .foregroundColor(.white.opacity(0.6))
    }

    private static func zoomLabel(_ z: CGFloat) -> String {
        z < 1 ? String(format: "%.1f", z) : String(format: "%.0f", z)
    }

    private var zoomBar: some View {
        HStack(spacing: 10) {
            ForEach(model.camera.zoomPresets(for: model.mode), id: \.self) { z in
                Button { model.setZoom(z) } label: {
                    Text(Self.zoomLabel(z) + (abs(model.zoom - z) < 0.05 ? "×" : ""))
                        .font(.caption.bold())
                        .foregroundColor(abs(model.zoom - z) < 0.05 ? .yellow : .white)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(Color.black.opacity(0.5)))
                }
            }
        }
        .opacity(model.mode.pipeline == .stitch ? 0 : 1)
    }

    private var modePicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 18) {
                ForEach(CaptureMode.carousel) { m in
                    modeButton(m.rawValue, selected: model.mode.family == m) { model.selectFamily(m) }
                }
                modeButton(CaptureMode.more.contains(model.mode.family) ? model.mode.family.rawValue : "Más",
                           selected: CaptureMode.more.contains(model.mode.family)) { showMore = true }
            }
            .padding(.horizontal, 20)
        }
        .disabled(model.busy || model.isRecording)
    }

    private func modeButton(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .foregroundColor(selected ? .black : .white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(selected ? Color.white : Color.clear)
                .clipShape(Capsule())
        }
    }

    private var bottomBar: some View {
        HStack {
            if model.canStopCapture {
                // Descartar la toma larga (se queda en el lugar de la galería mientras captura).
                Button { model.stopCapture(discard: true) } label: {
                    Image(systemName: "trash")
                        .font(.title3)
                        .foregroundColor(.white)
                        .frame(width: 56, height: 56)
                        .background(Circle().fill(Color.white.opacity(0.15)))
                }
                .disabled(model.stoppingCapture)
            } else if model.mode == .timeFreeze && !model.settings.video.freezeBackground && model.isRecording {
                // Congelar tiempo grabando: el botón de congelar va al lado del obturador, como MIUI.
                Button { model.xiaomiFreeze() } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "snowflake").font(.title2)
                        Text("\(model.xiaomiCount)/\(XiaomiEngine.maxSubjects)").font(.caption2.bold())
                    }
                    .foregroundColor(.black)
                    .frame(width: 56, height: 56)
                    .background(Circle().fill(Color.yellow))
                }
            } else {
            Button { PhotoSaver.openGallery() } label: {
                Group {
                    if let img = model.lastImage {
                        Image(uiImage: img).resizable().scaledToFill()
                    } else {
                        Color.white.opacity(0.15).overlay(Image(systemName: "photo.on.rectangle").foregroundColor(.white))
                    }
                }
                .frame(width: 56, height: 56)
                .clipShape(Circle())
                .overlay {
                    // Fotos que se siguen procesando por detrás.
                    if model.processingShots > 0 { ProgressView().tint(.white) }
                }
            }
            }
            Spacer()
            Button(action: model.shutter) { shutterIcon }
                .disabled(!model.cameraReady || (model.busy && !model.isRecording && !model.canStopCapture)
                          || (!model.busy && model.mode.pipeline == .raw && model.processingShots >= 2))
            Spacer()
            Button { model.flipCamera() } label: {
                Image(systemName: "arrow.triangle.2.circlepath.camera")
                    .font(.title2)
                    .foregroundColor(.white)
                    .frame(width: 56, height: 56)
                    .background(Circle().fill(Color.white.opacity(0.15)))
            }
            .disabled(model.busy || model.isRecording || model.mode.pipeline == .stitch)
        }
        .padding(.horizontal, 30)
        .padding(.bottom, 24)
    }

    private var shutterIcon: some View {
        ZStack {
            Circle().stroke(Color.white, lineWidth: 4).frame(width: 78, height: 78)
            switch model.mode.pipeline {
            case .movie, .frames:
                // Exposición prolongada y Clon foto dan una foto: obturador blanco, como en MIUI.
                let photoLike = model.mode == .ambilight || (model.mode == .clone && !model.settings.video.cloneVideo)
                if model.isRecording {
                    RoundedRectangle(cornerRadius: 6).fill(Color.red).frame(width: 30, height: 30)
                } else {
                    Circle().fill(photoLike ? Color.white : Color.red).frame(width: 62, height: 62)
                }
            case .stitch:
                Circle().fill(model.isRecording ? Color.red : Color.white).frame(width: 62, height: 62)
                Image(systemName: model.isRecording ? "checkmark" : model.mode.icon)
                    .foregroundColor(model.isRecording ? .white : .black)
            case .raw:
                // Como GCam (jbq): en Noche, y en Foto/Retrato con poca luz, el obturador es el de
                // Noche con la duración de la toma; mientras captura, la cuenta regresiva y el avance.
                let night = model.mode == .night
                    || ((model.mode == .photo || model.mode == .portrait || model.mode == .macro) && model.nightWillApply)
                if let c = model.captureLeft, model.busy {
                    Circle().fill(Color(white: 0.15)).frame(width: 64, height: 64)
                    Circle().trim(from: 0, to: c.progress)
                        .stroke(Color.yellow, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .frame(width: 78, height: 78)
                    if model.canStopCapture && !model.stoppingCapture {
                        // Night Sight: X en el obturador para terminar antes (ic_cancel_night_24px).
                        VStack(spacing: 1) {
                            Image(systemName: "xmark").font(.body.bold()).foregroundColor(.white)
                            Text(Self.durationText(c.seconds)).font(.caption2.bold().monospacedDigit()).foregroundColor(.yellow)
                        }
                    } else {
                        Text(Self.durationText(c.seconds)).font(.caption.bold().monospacedDigit()).foregroundColor(.yellow)
                    }
                } else if night {
                    Circle().fill(model.busy ? Color.gray : Color(white: 0.15)).frame(width: 64, height: 64)
                    VStack(spacing: 1) {
                        Image(systemName: model.mode == .night && model.astroActive ? "sparkles" : "moon.fill")
                            .foregroundColor(.yellow).font(model.shotSeconds == nil ? .title2 : .body)
                        if let s = model.shotSeconds, !model.busy {
                            Text(Self.durationText(s)).font(.caption2.bold().monospacedDigit()).foregroundColor(.yellow)
                        }
                    }
                } else {
                    Circle().fill(model.busy ? Color.gray : Color.white).frame(width: 64, height: 64)
                    if model.mode != .photo {
                        Image(systemName: model.mode.icon).foregroundColor(.black.opacity(0.5))
                    }
                }
            }
            if model.busy && !model.isRecording && model.captureLeft == nil { ProgressView().tint(.white) }
        }
    }

    /// "3 s", "45 s", "2:00" (como el contador del obturador de GCam).
    static func durationText(_ s: Double) -> String {
        let t = max(Int(s.rounded()), 0)
        return t >= 60 ? String(format: "%d:%02d", t / 60, t % 60) : "\(t) s"
    }
}

// MARK: - Superposiciones

/// Recuadro de un sujeto detectado por la AI (en coordenadas de pantalla).
struct SubjectBox: Identifiable, Equatable {
    let id: Int
    let label: String
    let rect: CGRect
    let tracked: Bool
}

/// Recuadro de seguimiento como TrackFocusView de MIUI: cuatro esquinas
/// redondeadas (no un rectángulo entero), blanco en automático y amarillo #FFCE16
/// en el sujeto elegido, con una sombra negra al 15 % (#26000000) para que se vea
/// sobre fondos claros. Sin etiquetas, como MIUI.
struct SubjectBoxView: View {
    let box: SubjectBox

    var body: some View {
        let w = max(box.rect.width, 8), h = max(box.rect.height, 8)
        let color = box.tracked ? Color(red: 1, green: 0xCE / 255.0, blue: 0x16 / 255.0) : Color.white
        CornerBrackets(radius: box.tracked ? 6 : 4, length: min(max(min(w, h) * 0.22, 10), 28))
            .stroke(color, style: StrokeStyle(lineWidth: box.tracked ? 2 : 1.5, lineCap: .round))
            .shadow(color: Color.black.opacity(0.15), radius: 1.5)
            .frame(width: w, height: h)
    }
}

struct CornerBrackets: Shape {
    let radius: CGFloat
    let length: CGFloat

    func path(in r: CGRect) -> Path {
        var p = Path()
        let k = min(radius, length / 2)
        // Arriba a la izquierda.
        p.move(to: CGPoint(x: r.minX, y: r.minY + length))
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + k))
        p.addQuadCurve(to: CGPoint(x: r.minX + k, y: r.minY), control: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.minX + length, y: r.minY))
        // Arriba a la derecha.
        p.move(to: CGPoint(x: r.maxX - length, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - k, y: r.minY))
        p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY + k), control: CGPoint(x: r.maxX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY + length))
        // Abajo a la derecha.
        p.move(to: CGPoint(x: r.maxX, y: r.maxY - length))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - k))
        p.addQuadCurve(to: CGPoint(x: r.maxX - k, y: r.maxY), control: CGPoint(x: r.maxX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - length, y: r.maxY))
        // Abajo a la izquierda.
        p.move(to: CGPoint(x: r.minX + length, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX + k, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.minX, y: r.maxY - k), control: CGPoint(x: r.minX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX, y: r.maxY - length))
        return p
    }
}

struct GridOverlay: View {
    let kind: AppSettings.Grid

    var body: some View {
        GeometryReader { g in
            Path { p in
                let w = g.size.width, h = g.size.height
                let fractions: [CGFloat]
                switch kind {
                case .none: fractions = []
                case .thirds: fractions = [1 / 3, 2 / 3]
                case .fourths: fractions = [0.25, 0.5, 0.75]
                case .golden: fractions = [0.382, 0.618]
                }
                for f in fractions {
                    p.move(to: CGPoint(x: w * f, y: 0)); p.addLine(to: CGPoint(x: w * f, y: h))
                    p.move(to: CGPoint(x: 0, y: h * f)); p.addLine(to: CGPoint(x: w, y: h * f))
                }
            }
            .stroke(Color.white.opacity(0.45), lineWidth: 0.8)
        }
    }
}

/// Guía de horizonte: línea que gira con el teléfono y se pone amarilla al nivelar.
struct LevelOverlay: View {
    let roll: Double

    var body: some View {
        let level = abs(roll) < 0.02
        ZStack {
            Rectangle().fill(level ? Color.yellow : Color.white.opacity(0.8))
                .frame(width: 120, height: 1.5)
                .rotationEffect(.radians(-roll))
            Rectangle().fill(Color.white.opacity(0.5)).frame(width: 30, height: 1)
        }
        .opacity(abs(roll) < 0.35 ? 1 : 0)
    }
}

// MARK: - "Más" modos

struct MoreModesView: View {
    let current: CaptureMode
    let choose: (CaptureMode) -> Void

    var body: some View {
        NavigationView {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 16)], spacing: 20) {
                    ForEach(CaptureMode.more) { m in
                        Button { choose(m) } label: {
                            VStack(spacing: 8) {
                                Image(systemName: m.icon).font(.title)
                                    .frame(width: 60, height: 60)
                                    .background(Circle().fill(m == current ? Color.accentColor.opacity(0.3) : Color.gray.opacity(0.2)))
                                Text(m.rawValue).font(.caption).multilineTextAlignment(.center)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding()
            }
            .navigationTitle("Modos")
        }
    }
}

private extension View {
    func chip(highlight: Bool = false) -> some View {
        self.font(.caption.weight(.medium))
            .lineLimit(1)
            .fixedSize()
            .foregroundColor(highlight ? .black : .white)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(highlight ? Color.yellow : Color.black.opacity(0.55))
            .clipShape(Capsule())
    }
}

// MARK: - Configuración

struct SettingsView: View {
    @ObservedObject var model: AppModel
    private enum ImportTarget { case pack, xml, logo }
    @State private var logoResult = ""
    @State private var exportName = "Mi iCam"
    @State private var exportURL: URL?
    @State private var showImporter = false
    @State private var importTarget = ImportTarget.pack
    @State private var xmlResult = ""
    @State private var importResult = ""
    @State private var confirmReset = false
    @State private var depthStatus = ""
    @State private var logsURL: URL?

    var body: some View {
        NavigationView {
            Form {
                Section {
                    Toggle("Guía de nivel", isOn: $model.settings.showLevel)
                    Toggle("AI de sujetos (caras, personas y mascotas)", isOn: $model.settings.subjectAI)
                    Toggle("Cámara AI (escenas y filtros de MIUI)", isOn: $model.settings.sceneAI)
                    if model.settings.sceneAI {
                        Picker("Verde de Plantas", selection: $model.settings.plantGreen) {
                            ForEach(PlantGreen.allCases) { Text($0.label).tag($0) }
                        }
                    }
                    Toggle("Guardar ubicación", isOn: $model.settings.saveLocation)
                    Toggle("Botones de volumen disparan", isOn: $model.settings.volumeShutter)
                    Toggle("Espejar fotos de la frontal", isOn: $model.settings.mirrorFront)
                    Toggle("Obturador silencioso", isOn: $model.settings.shutterMuted)
                        .disabled(!model.camera.canMuteShutter)
                    if !model.camera.canMuteShutter {
                        Text("Este iPhone o su región no permiten silenciar el obturador (hace falta iOS 18; en Japón y Corea es obligatorio).")
                            .font(.caption).foregroundColor(.secondary)
                    }
                    Toggle("Vibrar al disparar", isOn: $model.settings.output.hapticShutter)
                    Toggle("Vibrar con los botones del visor", isOn: $model.settings.output.hapticButtons)
                } header: {
                    Text("General")
                } footer: {
                    Text("Lo de cada modo (flash y noche automática, RAW, cuadros, temporizador, formato, grilla, enfoque manual, video y audio) está en la barra de arriba y en •••.")
                }
                Section {
                    ForEach(LMCButton.settingsToggles) { b in
                        Toggle(isOn: Binding(get: { model.isOn(b) }, set: { model.setButton(b, on: $0) })) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(b.title)
                                Text(b.detail).font(.caption).foregroundColor(.secondary)
                            }
                        }
                    }
                    if model.isOn(.upscale) {
                        Picker("Factor de Upscale", selection: $model.settings.buttons.upscale) {
                            ForEach(LMCButtons.upscaleSteps, id: \.self) { Text(String(format: "×%.2g", $0)).tag($0) }
                        }
                    }
                } header: {
                    Text("Procesado (estilo LMC)")
                } footer: {
                    Text("Se prenden y apagan acá. Al elegir una config de LMC quedan como ella los deja. EXP, JAWB y PAT necesitan una config XML elegida; LDR y PRO están en «Perfil» de la config.")
                }
                Section("Foto (HDR+)") {
                    Toggle("Tono real de MGC (pack)", isOn: $model.settings.mgcTone)
                    slider("Exposición", $model.tuning.evPhoto, -2...2, "%+.1f EV")
                    qualityPicker("Calidad HEIC", $model.tuning.qualityPhoto)
                    Toggle("HEIF de 10 bits (degradés más suaves, más peso)", isOn: $model.settings.output.heif10)
                    slider("Subexposición", $model.tuning.underexposureEV, 0...3, "%.1f EV")
                    slider("Sombras (exposición larga)", $model.tuning.maxShadowBoostEV, 0...3, "hasta +%.1f EV")
                    slider("Intensidad HDR", $model.tuning.hdrStrength, 0...2, "×%.2f")
                    VStack(alignment: .leading) {
                        Text(String(format: "Exposición máx.: %.0f ms", model.tuning.maxHandheldExposureMs))
                        Slider(value: $model.tuning.maxHandheldExposureMs, in: 10...model.tuning.maxExposureMs)
                    }
                }
                Section("Noche y Astro") {
                    Stepper("Frames máx. Astro: \(model.tuning.astroMaxFrames)", value: $model.tuning.astroMaxFrames,
                            in: 30...600, step: 30)
                    slider("Exposición Noche", $model.tuning.evNight, -2...2, "%+.1f EV")
                    slider("Exposición Astro", $model.tuning.evAstro, -2...2, "%+.1f EV")
                    qualityPicker("Calidad HEIC", $model.tuning.qualityNight)
                    VStack(alignment: .leading) {
                        Text(String(format: "Exposición por frame: %.0f ms", model.tuning.nightHandheldMaxMs))
                        Slider(value: $model.tuning.nightHandheldMaxMs, in: 66...500)
                    }
                    VStack(alignment: .leading) {
                        Text(String(format: "Umbral de trípode: %.3f rad/s", model.tuning.tripodSpeedRadPerSec))
                        Slider(value: $model.tuning.tripodSpeedRadPerSec, in: 0.005...0.08)
                    }
                    slider("Píxeles calientes", $model.tuning.hotPixelScale, 1.1...4, "%.2f")
                    slider("Oscurecer cielo", $model.tuning.astroSkyDarken, 0...0.8, "%.2f")
                }
                Section("Retrato") {
                    slider("Exposición", $model.tuning.evPortrait, -2...2, "%+.1f EV")
                    qualityPicker("Calidad HEIC", $model.tuning.qualityPortrait)
                    slider("Realce de caras", $model.tuning.portraitBrighten, 0...0.6, "%.2f")
                    slider("Caída con la profundidad", $model.tuning.portraitDepthGain, 1...8, "%.1f")
                }
                Section {
                    TextField("Prefijo de fotos (vacío = el de iOS)", text: $model.settings.output.photoPrefix)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                    TextField("Prefijo de videos (vacío = el de iOS)", text: $model.settings.output.videoPrefix)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                    Picker("Marca de agua", selection: $model.settings.output.watermark) {
                        ForEach(WatermarkStyle.allCases) { Text($0.rawValue).tag($0) }
                    }
                    if model.settings.output.watermark != .none {
                        TextField("Título (vacío = iCam)", text: $model.settings.output.watermarkTitle)
                        Toggle("Datos de la toma (ISO, tiempo, cuadros)", isOn: $model.settings.output.watermarkInfo)
                        Toggle("Logo", isOn: $model.settings.output.watermarkLogo)
                        Button("Elegir logo (PNG)…") { importTarget = .logo; showImporter = true }
                        if !logoResult.isEmpty { Text(logoResult).font(.caption).foregroundColor(.secondary) }
                    }
                } header: {
                    Text("Archivos y marca de agua")
                } footer: {
                    Text("El nombre queda como prefijo + fecha y hora (por ejemplo AGC_20261206_193512.HEIC). La marca de agua va en las fotos procesadas por iCam.")
                }
                Section {
                    Picker("Antibanding", selection: $model.tuning.antibanding) {
                        ForEach(Antibanding.allCases) { a in
                            Text(a == .auto ? "Automático (\(Antibanding.regionUses60Hz ? "60" : "50") Hz)" : a.rawValue).tag(a)
                        }
                    }
                    slider("Modelo de ruido (escala)", $model.tuning.noiseScale, 0.25...4, "×%.2f")
                    Toggle("Modelo de ruido manual", isOn: Binding(
                        get: { model.tuning.manualNoise != nil },
                        set: { model.tuning.manualNoise = $0 ? (model.tuning.manualNoise ?? ManualNoise()) : nil }))
                    if model.tuning.manualNoise != nil {
                        noiseField("a (disparo · ISO)", \.a)
                        noiseField("b (disparo, fijo)", \.b)
                        noiseField("c (lectura · ISO²)", \.c)
                        noiseField("d (lectura, fijo)", \.d)
                    }
                    Button("Restablecer procesado", role: .destructive) { model.resetProcessing() }
                } header: {
                    Text("Procesado avanzado")
                } footer: {
                    Text("Antibanding: ajusta los tiempos de la ráfaga al parpadeo de las luces de la red (50 Hz en Argentina) para que no queden franjas. Modelo de ruido: más escala = más reducción de ruido. Restablecer procesado: vuelve cuadros, exposición, saturación, contraste, nitidez y botones a los de fábrica y vuelve a aplicar la config elegida limpia. El manual usa los mismos valores que LMC (opción 118, en unidades de Android): escribilos o cargá una config que los traiga.")
                }
                Section {
                    Toggle("Usar profundidad AI en Retrato", isOn: $model.settings.output.portraitAIDepth)
                    Text(MonoDepth.shared.isAvailable ? "Modelo de profundidad listo" : "Sin modelo de profundidad")
                        .foregroundColor(MonoDepth.shared.isAvailable ? .green : .secondary)
                    if !MonoDepth.shared.isAvailable {
                        Button(depthStatus.isEmpty ? "Bajar modelo (≈ 50 MB)" : depthStatus) {
                            depthStatus = "Bajando…"
                            MonoDepth.shared.download(progress: { t in DispatchQueue.main.async { depthStatus = t } }) { ok in
                                DispatchQueue.main.async { depthStatus = ok ? "Listo" : "No se pudo bajar: probá con wifi" }
                            }
                        }
                        .disabled(!depthStatus.isEmpty && depthStatus != "No se pudo bajar: probá con wifi")
                    }
                } header: {
                    Text("Retrato: profundidad AI")
                } footer: {
                    Text("Con la ultra gran angular, el tele o 2× no hay profundidad de dos cámaras. Apagado (por defecto): se desenfoca todo el fondo parejo, como antes. Prendido: el modelo Depth Anything de Apple estima la distancia y el fondo se desenfoca más cuanto más lejos está (en prueba).")
                }
                Section("Avanzado") {
                    slider("Robustez del merge", $model.tuning.mergeRobustness, 0.5...20, "%.1f")
                    slider("Denoise de croma", $model.tuning.chromaDenoiseMultiplier, 0.5...4, "×%.1f")
                }
                Section {
                    Text(model.packSummary).font(.caption)
                    Button("Importar archivos del pack…") { importTarget = .pack; showImporter = true }
                    if !importResult.isEmpty { Text(importResult).font(.caption).foregroundColor(.secondary) }
                    Text("También podés copiar la carpeta gcam_pack desde la PC con iTunes → Compartir archivos.")
                        .font(.caption2).foregroundColor(.secondary)
                } header: {
                    Text("Pack de GCam (local)")
                }
                Section {
                    Picker("Config activa", selection: Binding(
                        get: { model.settings.xmlConfig ?? "" },
                        set: { model.selectXML($0.isEmpty ? nil : $0) })) {
                        Text("Ninguna").tag("")
                        ForEach(model.xmlConfigs, id: \.self) { Text($0).tag($0) }
                    }
                    if let cfg = model.xmlConfig {
                        if let nick = cfg.nickname { Text("Config: \(nick)").font(.caption) }
                        if !cfg.styleProfiles.isEmpty {
                            Picker("Perfil", selection: Binding(
                                get: { cfg.selectedProfile },
                                set: { model.selectXMLProfile($0) })) {
                                ForEach(cfg.styleProfiles) { Text($0.title).tag($0.id) }
                            }
                        }
                        Text(cfg.report.summary).font(.caption)
                        DisclosureGroup("Qué se aplicó") {
                            ForEach(cfg.report.lines, id: \.self) { Text($0).font(.caption2) }
                        }
                        if let lut = cfg.profiles.values.compactMap(\.lut).first {
                            Text(GCamXMLStore.lutURL(lut) != nil ? "LUT: \(lut) ✓" : "LUT: \(lut) — importala junto con el XML")
                                .font(.caption2).foregroundColor(.secondary)
                        }
                        if let log = cfg.changelog {
                            Text(log).font(.caption2).foregroundColor(.secondary).lineLimit(8)
                        }
                    }
                    Button("Importar XML…") { importTarget = .xml; showImporter = true }
                    if !xmlResult.isEmpty { Text(xmlResult).font(.caption).foregroundColor(.secondary) }
                    Text("Configs de GCam .xml y .agc (BSG/MGC, LMC, AGC, trCam, LibPatcher). Se detecta el modder solo; las opciones de la app se aplican al elegirla y el procesado (color, curva, nitidez, denoise, tono, LUT) en cada foto según la lente.")
                        .font(.caption2).foregroundColor(.secondary)
                } header: {
                    Text("Config XML de GCam")
                }
                Section {
                    TextField("Nombre", text: $exportName)
                    Button("Guardar mi config como XML") {
                        exportURL = model.exportConfig(name: exportName)
                    }
                    if let url = exportURL {
                        ShareLink(item: url) { Label("Compartir \(url.lastPathComponent)", systemImage: "square.and.arrow.up") }
                    }
                } header: {
                    Text("Exportar config")
                } footer: {
                    Text("Guarda tus opciones con las claves de LMC y AGC (cuadros, exposición, calidad, antibanding, ruido, botones, archivos, marca de agua) y las propias de iCam. Queda en la lista de configs y la podés compartir o volver a importar.")
                }
                Section {
                    Button("Preparar logs para compartir") { logsURL = ShotLog.bundle() }
                    if let url = logsURL {
                        ShareLink(item: url) { Label("Compartir logs", systemImage: "square.and.arrow.up") }
                    }
                    Button("Borrar logs", role: .destructive) { ShotLog.clear(); logsURL = nil }
                } header: {
                    Text("Logs")
                } footer: {
                    Text("Cada toma queda anotada: exposición del visor y de la captura, cuadros, ganancia, modo, flash, noche automática y config, más los toques y los errores al guardar. También están en Archivos → iCam → logs.")
                }
                Section {
                    Button("Restaurar todo de fábrica", role: .destructive) { confirmReset = true }
                        .confirmationDialog("¿Restaurar todo de fábrica?", isPresented: $confirmReset, titleVisibility: .visible) {
                            Button("Restaurar todo", role: .destructive) { model.resetAll() }
                            Button("Cancelar", role: .cancel) {}
                        } message: {
                            Text("Vuelven a fábrica todas las opciones, el procesado, los botones, el video, el audio y la marca de agua, y se deja de usar la config elegida. Las configs, LUTs y el logo importados no se borran.")
                        }
                } header: {
                    Text("Fábrica")
                }
            }
            .navigationTitle("Configuración")
            .onAppear { model.refreshPack() }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: [.item], allowsMultipleSelection: true) { r in
                // El destino se fija al tocar el botón (antes, el cierre de la hoja lo
                // borraba primero y el XML terminaba en el pack). Los .xml van siempre a configs.
                if case .success(let urls) = r, importTarget == .logo, let u = urls.first {
                    let ok = Watermark.importLogo(u)
                    logoResult = ok ? "Logo cargado" : "No se pudo leer la imagen"
                    if ok { model.settings.output.watermarkLogo = true }
                    return
                }
                if case .success(let urls) = r {
                    let isConfig = { (u: URL) in ["xml", "agc"].contains(u.pathExtension.lowercased()) }
                    let xmls = urls.filter(isConfig)
                    let others = urls.filter { !isConfig($0) }
                    if importTarget == .xml || !xmls.isEmpty {
                        xmlResult = model.importXML(importTarget == .xml ? urls : xmls)
                    }
                    if importTarget == .pack, !others.isEmpty {
                        let n = GCamPack.importFiles(others)
                        importResult = "\(n) archivo(s) importado(s)"
                        model.refreshPack()
                    }
                }
            }
        }
    }

    private func qualityPicker(_ title: String, _ value: Binding<Int>) -> some View {
        Picker(title, selection: value) {
            Text("Alta (95, por defecto)").tag(0)
            ForEach([80, 85, 90, 95, 100], id: \.self) { Text("\($0)").tag($0) }
        }
    }

    private func noiseField(_ title: String, _ key: WritableKeyPath<ManualNoise, Double>) -> some View {
        HStack {
            Text(title).font(.caption)
            Spacer()
            TextField("0", text: Binding(
                get: { String(format: "%.4g", model.tuning.manualNoise?[keyPath: key] ?? 0) },
                set: { s in
                    guard let v = Double(s.replacingOccurrences(of: ",", with: ".")) else { return }
                    model.tuning.manualNoise?[keyPath: key] = v
                }))
                .keyboardType(.numbersAndPunctuation)
                .multilineTextAlignment(.trailing)
                .font(.caption.monospaced())
                .frame(width: 130)
        }
    }

    private func slider(_ title: String, _ value: Binding<Float>, _ range: ClosedRange<Float>,
                        _ format: String) -> some View {
        VStack(alignment: .leading) {
            Text("\(title): \(String(format: format, value.wrappedValue))")
            Slider(value: value, in: range)
        }
    }
}
