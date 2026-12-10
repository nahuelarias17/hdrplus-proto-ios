import AVFoundation
import CoreImage
import ImageIO

struct CapturedFrame {
    /// DNG tal como lo entrega AVFoundation (RAW Bayer o ProRAW, sin procesar).
    let dng: Data
    let iso: Float
    let exposureSeconds: Double
    /// ISO / ISO base del formato.
    let analogGain: Float
    /// Mosaico Bayer crudo (solo cuando se va a hacer zoom por superresolución).
    var bayer: BayerFrame? = nil
}

enum CameraError: LocalizedError {
    case notReady
    case noFrames
    case recording(String)

    var errorDescription: String? {
        switch self {
        case .notReady: return "La cámara no está lista para este modo."
        case .noFrames: return "La ráfaga no devolvió frames."
        case .recording(let s): return "Video: \(s)"
        }
    }
}

final class CameraController: NSObject, ObservableObject {
    let session = AVCaptureSession()

    @Published var status = "Iniciando cámara…"
    @Published var isReady = false
    @Published var isRecording = false

    /// Frames de video (modos timelapse, video nocturno, panorama, photo sphere).
    /// Se llama en `videoQueue`.
    var frameHandler: ((CMSampleBuffer) -> Void)?
    /// Cuadros del visor en Retrato (vista previa del desenfoque en vivo).
    var portraitPreviewHandler: ((CMSampleBuffer) -> Void)?
    var audioHandler: ((CMSampleBuffer) -> Void)?
    /// Botón TF de LMC: sigue al sujeto tocado (cuadros del visor + Vision).
    let tracker = FocusTracker()
    private(set) var trackFocus = false
    /// AI de sujetos: caras, personas y mascotas del visor (ver SubjectDetector).
    let subjects = SubjectDetector()
    private var subjectAI = false
    /// Hay un toque del usuario vigente: la AI no mueve el punto de medición.
    private var userTap = false
    /// Punto donde la AI dejó foco y exposición (nil = centro, como la cámara de iOS).
    private var autoPoint: CGPoint?
    /// Botón HDRnet de LMC: HDR en vivo del visor.
    private var previewHDR = false
    private var lastFollow = CGPoint(x: -1, y: -1)
    /// Silenciar el obturador (iOS 18, donde la ley lo permite).
    var muteShutter = false
    /// Zoom de audio activo en el video actual.
    private var audioZoomOn = false

    private let photoOutput = AVCapturePhotoOutput()
    private let movieOutput = AVCaptureMovieFileOutput()
    private let videoDataOutput = AVCaptureVideoDataOutput()
    private let audioDataOutput = AVCaptureAudioDataOutput()
    let videoQueue = DispatchQueue(label: "hdrplus.camera.frames", qos: .userInitiated)
    private let sessionQueue = DispatchQueue(label: "hdrplus.camera.session")

    private var wide: AVCaptureDevice?
    private var dual: AVCaptureDevice?
    private var ultraWide: AVCaptureDevice?
    private var telephoto: AVCaptureDevice?
    var hasTelephoto: Bool { telephoto != nil }
    private var front: AVCaptureDevice?
    /// Cámara virtual de Apple (triple / doble): en video cambia de lente sin cortar la imagen.
    private var virtualBack: AVCaptureDevice?
    /// Zoom de la cámara virtual que equivale a 1× de la principal (1 si su lente base es la principal).
    private var virtualBase: CGFloat = 1

    /// Lente física activa, como en GCam: 0.5 = ultra gran angular, 1–2 =
    /// principal (2 es recorte del sensor), tele con su aumento real (2, 3 o 5).
    enum Lens { case ultraWide, wide, tele }
    private(set) var lens: Lens = .wide
    /// Aumento del tele respecto de la principal (0 = no hay tele).
    private(set) var teleFactor: CGFloat = 0
    private var lastVideo = VideoSettings()

    /// Modos que cambian de lente con el zoom (el resto usa una lente fija).
    /// Como GCam: las tres cámaras (0,5 / 1 / 2 / tele) en todos los modos donde se puede.
    /// Retrato con la ultra gran angular o el tele usa la segmentación AI (+ profundidad
    /// estimada) porque esas lentes solas no dan disparidad.
    func switchesLens(_ m: CaptureMode) -> Bool {
        !useFront && [.photo, .night, .portrait, .longExposure, .video, .superMoon, .timelapse, .slowMotion,
                      .nightVideo, .cinematicPan, .ambilight, .slowShutter, .exposureDelay, .parallelWorld,
                      .timeFreeze, .clone, .vlog].contains(m)
    }

    /// Lente para un zoom (en aumentos de la principal).
    func lens(for z: CGFloat, mode m: CaptureMode) -> Lens {
        guard switchesLens(m) else { return .wide }
        if z < 0.95, ultraWide != nil { return .ultraWide }
        if teleFactor > 0, z >= teleFactor - 0.01 { return .tele }
        return .wide
    }

    /// Zoom que queda por hacer sobre la lente elegida (recorte del sensor o digital).
    func residualZoom(_ z: CGFloat, mode m: CaptureMode) -> CGFloat {
        switch lens(for: z, mode: m) {
        case .ultraWide: return max(z / 0.5, 1)
        case .tele: return max(z / teleFactor, 1)
        case .wide: return max(z, 1)
        }
    }

    /// Botones de zoom, como los de GCam.
    func zoomPresets(for m: CaptureMode) -> [CGFloat] {
        guard switchesLens(m) else { return [1, 2, 5] }
        var p: [CGFloat] = []
        if ultraWide != nil { p.append(0.5) }
        p += [1, 2]
        if teleFactor > 2.01 { p.append(teleFactor) }
        if teleFactor > 0, teleFactor <= 2.01 { p.append(5) }
        if teleFactor == 0 { p.append(5) }
        return p
    }

    /// La principal saca 48 MP (iPhone 14 Pro o posterior).
    lazy var supports48MP: Bool = {
        guard #available(iOS 16.0, *) else { return false }
        let w = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        return w?.formats.contains { $0.supportedMaxPhotoDimensions.contains { $0.width >= 8000 } } ?? false
    }()

    func minZoom(for m: CaptureMode) -> CGFloat { switchesLens(m) && ultraWide != nil ? 0.5 : 1 }
    /// Cámara frontal elegida por el usuario.
    private(set) var useFront = false
    /// Ráfaga con frames procesados (cámara sin RAW, p. ej. la frontal).
    private(set) var processedBurst = false
    private(set) var device: AVCaptureDevice?
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private var rawFormat: OSType = 0
    private(set) var proRAW = false
    private(set) var macroCrop: Float = 1
    /// Macro con teleobjetivo: menos aumento pero fondo mucho más desenfocado.
    var macroTele = false
    private(set) var macroUsesTele = false
    private var activeBurst: BurstCaptureDelegate?
    private var recordingDelegate: RecordingDelegate?
    private var singleDelegate: SinglePhotoDelegate?
    private(set) var mode: CaptureMode = .photo

    func start(mode: CaptureMode, video: VideoSettings) {
        AVCaptureDevice.requestAccess(for: .video) { granted in
            guard granted else {
                self.publish("Sin permiso de cámara")
                return
            }
            self.sessionQueue.async {
                self.discoverDevices()
                self.applyMode(mode, video: video)
                if !self.session.isRunning { self.session.startRunning() }
            }
        }
    }

    private func discoverDevices() {
        guard wide == nil else { return }
        wide = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        dual = AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: .back)
            ?? AVCaptureDevice.default(.builtInDualCamera, for: .video, position: .back)
        ultraWide = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back)
        telephoto = AVCaptureDevice.default(.builtInTelephotoCamera, for: .video, position: .back)
        if telephoto != nil {
            // Aumento real del tele, de los puntos de cambio de la cámara virtual.
            if let tri = AVCaptureDevice.default(.builtInTripleCamera, for: .video, position: .back) {
                let f = tri.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat($0.doubleValue) }
                if f.count >= 2, f[0] > 0 { teleFactor = (f[1] / f[0]).rounded() }
            } else if let d = AVCaptureDevice.default(.builtInDualCamera, for: .video, position: .back),
                      let f = d.virtualDeviceSwitchOverVideoZoomFactors.first {
                teleFactor = CGFloat(f.doubleValue).rounded()
            }
            if teleFactor < 1.5 { teleFactor = 2 }
        }
        front = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        // Cámara virtual para video: con ultra gran angular su zoom 1 es 0.5×, y la principal
        // entra en el primer punto de cambio.
        if let v = AVCaptureDevice.default(.builtInTripleCamera, for: .video, position: .back)
            ?? AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: .back) {
            virtualBack = v
            virtualBase = v.virtualDeviceSwitchOverVideoZoomFactors.first.map { CGFloat($0.doubleValue) } ?? 2
        } else if let v = AVCaptureDevice.default(.builtInDualCamera, for: .video, position: .back) {
            virtualBack = v
            virtualBase = 1
        }
    }

    /// Video con la cámara virtual: el zoom recorre las lentes de forma continua.
    var usingVirtual: Bool { virtualBack != nil && device === virtualBack }

    /// Zoom suave de Pixel (One-Euro + resorte): en video, con la cámara virtual.
    var smoothVideoZoom: Bool { mode == .video && !useFront && virtualBack != nil }

    /// Zoom del usuario (aumentos de la principal) → zoom de la cámara virtual.
    private func virtualZoom(_ dev: AVCaptureDevice, _ z: CGFloat) -> CGFloat {
        min(max(z * virtualBase, dev.minAvailableVideoZoomFactor), dev.maxAvailableVideoZoomFactor)
    }

    /// Botones de zoom en video: rampa de Apple que llega al destino en `duration` segundos.
    func rampZoomFactor(_ z: CGFloat, duration: Double) {
        sessionQueue.async {
            guard self.usingVirtual, let dev = self.device else { self.setZoomFactor(z); return }
            let target = self.virtualZoom(dev, z)
            let cur = max(dev.videoZoomFactor, 0.01)
            // La velocidad de la rampa va en potencias de 2 por segundo.
            let rate = Float(max(abs(log2(Double(target / cur))) / duration, 0.1))
            guard (try? dev.lockForConfiguration()) != nil else { return }
            dev.ramp(toVideoZoomFactor: target, withRate: rate)
            dev.unlockForConfiguration()
        }
    }

    private func use(_ dev: AVCaptureDevice?) {
        guard let dev, dev !== device, let input = try? AVCaptureDeviceInput(device: dev) else { return }
        if let old = videoInput { session.removeInput(old) }
        if session.canAddInput(input) {
            session.addInput(input)
            videoInput = input
            device = dev
        } else if let old = videoInput, session.canAddInput(old) {
            session.addInput(old)
        }
    }

    func setMode(_ mode: CaptureMode, video: VideoSettings) {
        sessionQueue.async { self.applyMode(mode, video: video) }
    }

    func setFront(_ on: Bool, mode: CaptureMode, video: VideoSettings) {
        sessionQueue.async {
            self.useFront = on && self.front != nil
            self.applyMode(mode, video: video)
        }
    }

    /// Cámara trasera principal o la frontal, según la elección.
    /// Cámara trasera que da profundidad en video (dos lentes o LiDAR), para el retrato de video.
    private lazy var depthCamera: AVCaptureDevice? = AVCaptureDevice.DiscoverySession(
        deviceTypes: [.builtInDualWideCamera, .builtInDualCamera, .builtInLiDARDepthCamera],
        mediaType: .video, position: .back).devices.first

    private let depthDataOutput = AVCaptureDepthDataOutput()
    /// Profundidad de cada cuadro (cola de video), para el retrato de video de Pixel.
    var depthHandler: ((AVDepthData) -> Void)?

    /// Campo visual horizontal del formato activo y zoom del dispositivo (estabilización de Pixel).
    var videoFieldOfView: Double { Double(device?.activeFormat.videoFieldOfView ?? 70) }
    /// La salida entrega x420 (10 bits) para el Video HDR Pixel.
    private(set) var pixelHDRReady = false
    var currentISO: Float { device?.iso ?? 100 }
    var deviceZoomFactor: Double { Double(device?.videoZoomFactor ?? 1) }

    /// Formato 1080p/30 con profundidad y salida de disparidad filtrada (sin huecos).
    private func attachDepth(_ vs: VideoSettings) {
        guard !useFront, let dev = device else { return }
        let formats = dev.formats.filter { f in
            !f.supportedDepthDataFormats.isEmpty
                && CMVideoFormatDescriptionGetDimensions(f.formatDescription).width == vs.resolution.width
                && f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= Double(vs.fps) }
        }
        guard let format = formats.first, (try? dev.lockForConfiguration()) != nil else {
            publishAudio("Sin profundidad en esta cámara: el fondo se separa por la silueta de la persona")
            return
        }
        dev.activeFormat = format
        let depthFormat = format.supportedDepthDataFormats
            .filter { CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_DisparityFloat16
                || CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_DisparityFloat32 }
            .max { CMVideoFormatDescriptionGetDimensions($0.formatDescription).width
                < CMVideoFormatDescriptionGetDimensions($1.formatDescription).width }
        if let depthFormat { dev.activeDepthDataFormat = depthFormat }
        let fps = Int32(vs.fps)
        dev.activeVideoMinFrameDuration = CMTime(value: 1, timescale: fps)
        dev.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: fps)
        dev.unlockForConfiguration()
        guard session.canAddOutput(depthDataOutput) else { return }
        session.addOutput(depthDataOutput)
        depthDataOutput.isFilteringEnabled = true
        depthDataOutput.alwaysDiscardsLateDepthData = true
        depthDataOutput.setDelegate(self, callbackQueue: videoQueue)
    }

    /// Cámara con formatos Apple Log: la elegida si los tiene, si no la principal física.
    private var logCamera: AVCaptureDevice? {
        guard #available(iOS 17.0, *) else { return mainCamera }
        let hasLog = { (d: AVCaptureDevice?) in d?.formats.contains { $0.supportedColorSpaces.contains(.appleLog) } ?? false }
        if hasLog(mainCamera) { return mainCamera }
        return [wide, AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)]
            .first { hasLog($0) } ?? mainCamera
    }

    private var mainCamera: AVCaptureDevice? {
        if useFront { return front ?? wide }
        switch lens {
        case .ultraWide: return ultraWide ?? wide
        case .tele: return telephoto ?? wide
        case .wide: return wide
        }
    }

    private func applyMode(_ newMode: CaptureMode, video: VideoSettings) {
        // Al cambiar de modo se vuelve a la principal (el zoom vuelve a 1×).
        if newMode != mode || !switchesLens(newMode) || (newMode == .video && virtualBack != nil) { lens = .wide }
        lastVideo = video
        mode = newMode
        DispatchQueue.main.async { self.isReady = false }
        switch newMode.pipeline {
        case .raw: configurePhoto(newMode)
        case .movie: configureMovie(newMode, video)
        case .frames, .stitch: configureFrames(newMode, video)
        }
        applyPreviewHDR()
    }

    // MARK: - Obturador silencioso

    private func applyShutterSound(_ s: AVCapturePhotoSettings) {
        if #available(iOS 18.0, *), photoOutput.isShutterSoundSuppressionSupported {
            s.isShutterSoundSuppressionEnabled = muteShutter
        }
    }

    /// Si este iPhone (y su región) deja silenciar el obturador.
    var canMuteShutter: Bool {
        if #available(iOS 18.0, *) { return photoOutput.isShutterSoundSuppressionSupported }
        return false
    }

    // MARK: - Audio del video (micrófono, estéreo, zoom de audio)

    private func configureAudio(_ vs: VideoSettings) {
        var manual = vs.mic != .auto || vs.audioMode == .directional
        var stereoDone = false
        if #available(iOS 18.0, *), let a = audioInput {
            let want: AVCaptureMultichannelAudioMode = vs.audioMode == .stereo ? .stereo : .none
            if a.isMultichannelAudioModeSupported(want) {
                a.multichannelAudioMode = want
                stereoDone = want == .stereo
            }
            if a.isWindNoiseRemovalSupported { a.isWindNoiseRemovalEnabled = vs.windReduction }
        }
        if vs.audioMode == .stereo && !stereoDone { manual = true }
        audioZoomOn = vs.audioMode == .directional
        session.automaticallyConfiguresApplicationAudioSession = !manual
        guard manual else { return }
        let s = AVAudioSession.sharedInstance()
        var options: AVAudioSession.CategoryOptions = [.defaultToSpeaker]
        if vs.mic == .external { options.insert(.allowBluetooth) }   // micrófonos Bluetooth (HFP)
        do {
            try s.setCategory(.playAndRecord, mode: .videoRecording, options: options)
            try s.setActive(true)
        } catch {
            session.automaticallyConfiguresApplicationAudioSession = true
            return
        }
        let inputs = s.availableInputs ?? []
        let builtIn = inputs.first { $0.portType == .builtInMic }
        let externalTypes: [AVAudioSession.Port] = [.usbAudio, .headsetMic, .bluetoothHFP, .lineIn, .carAudio]
        let external = inputs.first { externalTypes.contains($0.portType) }
        switch vs.mic {
        case .builtIn:
            try? s.setPreferredInput(builtIn)
        case .external:
            if let external {
                try? s.setPreferredInput(external)
                publishAudio("Micrófono: \(external.portName)")
            } else {
                try? s.setPreferredInput(builtIn)
                publishAudio("No hay micrófono externo conectado: se usa el del iPhone")
            }
        case .auto:
            try? s.setPreferredInput(nil)
        }
        // Estéreo o direccional: fuente y patrón polar de los micrófonos del iPhone.
        guard vs.audioMode != .standard, !stereoDone, let mic = builtIn,
              s.currentRoute.inputs.contains(where: { $0.portType == .builtInMic }) else { return }
        let pattern: AVAudioSession.PolarPattern = vs.audioMode == .stereo ? .stereo : .cardioid
        let side: AVAudioSession.Orientation = useFront ? .front : .back
        let sources = mic.dataSources ?? []
        let source = sources.first { $0.orientation == side && ($0.supportedPolarPatterns ?? []).contains(pattern) }
            ?? sources.first { ($0.supportedPolarPatterns ?? []).contains(pattern) }
        if let source {
            try? source.setPreferredPolarPattern(pattern)
            try? mic.setPreferredDataSource(source)
        }
        if pattern == .stereo { try? s.setPreferredInputOrientation(.portrait) }
        if pattern == .cardioid { setAudioZoom(1) }
    }

    private func publishAudio(_ text: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.status = text }
    }

    /// Zoom de audio: la ganancia del micrófono sigue al zoom (1× → 4×).
    func setAudioZoom(_ z: CGFloat) {
        guard audioZoomOn else { return }
        let s = AVAudioSession.sharedInstance()
        guard s.isInputGainSettable else { return }
        let g = Float(min(max(0.45 + 0.2 * log2(max(z, 1)), 0.45), 1))
        try? s.setInputGain(g)
    }

    // MARK: - Botones rápidos (TF, HDRnet)

    func setTrackFocus(_ on: Bool) {
        sessionQueue.async {
            guard on != self.trackFocus else { return }
            self.trackFocus = on
            self.tracker.stop()
            // Antes de arrancar solo queda anotado: la primera configuración lo usa.
            if self.session.isRunning && self.mode.pipeline == .raw { self.applyMode(self.mode, video: self.lastVideo) }
        }
    }

    func setSubjectAI(_ on: Bool) {
        sessionQueue.async {
            self.subjectAI = on
            if !on { self.subjects.reset() }
        }
    }

    /// Cámara AI (escenas de MIUI): usa el mismo análisis del visor.
    func setSceneAI(_ on: Bool) {
        sessionQueue.async { self.subjects.classifyScenes = on }
    }

    /// Sin toque del usuario, foco y exposición van a la cara principal (o al
    /// animal / la persona), como la medición por caras de GCam y la cámara de iOS;
    /// sin sujeto vuelven al centro. No toca nada con foco o exposición manual,
    /// bloqueados o siguiendo un sujeto tocado.
    func autoMeter(_ p: CGPoint?) {
        sessionQueue.async {
            guard self.subjectAI, !self.userTap, !self.tracker.isTracking, self.mode.pipeline == .raw,
                  let dev = self.device, dev.exposureMode != .custom, dev.exposureMode != .locked,
                  dev.focusMode != .locked else { return }
            if let p, let a = self.autoPoint, hypot(p.x - a.x, p.y - a.y) < 0.04 { return }
            if p == nil && self.autoPoint == nil { return }
            guard (try? dev.lockForConfiguration()) != nil else { return }
            self.autoPoint = p
            let c = p ?? CGPoint(x: 0.5, y: 0.5)
            if dev.isFocusPointOfInterestSupported { dev.focusPointOfInterest = c }
            if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
            if dev.isExposurePointOfInterestSupported { dev.exposurePointOfInterest = c }
            if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
            dev.unlockForConfiguration()
        }
    }

    /// El foco y la exposición siguen al sujeto (punto en coordenadas de dispositivo).
    func follow(_ p: CGPoint) {
        sessionQueue.async {
            guard hypot(p.x - self.lastFollow.x, p.y - self.lastFollow.y) > 0.015,
                  let dev = self.device, (try? dev.lockForConfiguration()) != nil else { return }
            self.lastFollow = p
            if dev.isFocusPointOfInterestSupported { dev.focusPointOfInterest = p }
            if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
            if dev.isExposurePointOfInterestSupported { dev.exposurePointOfInterest = p }
            if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
            dev.isSubjectAreaChangeMonitoringEnabled = false
            dev.unlockForConfiguration()
        }
    }

    func setPreviewHDR(_ on: Bool) {
        sessionQueue.async {
            self.previewHDR = on
            self.applyPreviewHDR()
        }
    }

    /// Si el formato activo admite HDR de video (el visor y los cuadros procesados).
    var previewHDRSupported: Bool { device?.activeFormat.isVideoHDRSupported ?? false }

    private func applyPreviewHDR() {
        guard let dev = device, (try? dev.lockForConfiguration()) != nil else { return }
        defer { dev.unlockForConfiguration() }
        if previewHDR && dev.activeFormat.isVideoHDRSupported {
            dev.automaticallyAdjustsVideoHDREnabled = false
            dev.isVideoHDREnabled = true
        } else {
            dev.automaticallyAdjustsVideoHDREnabled = true
        }
    }

    private func detachAll(keepAudio: Bool) {
        for o in session.outputs { session.removeOutput(o) }
        if !keepAudio, let a = audioInput { session.removeInput(a); audioInput = nil }
    }

    private func attachAudio() {
        guard audioInput == nil, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
              let mic = AVCaptureDevice.default(for: .audio),
              let a = try? AVCaptureDeviceInput(device: mic), session.canAddInput(a) else { return }
        session.addInput(a)
        audioInput = a
    }

    // MARK: - Foto (RAW)

    /// Estado del armado de foto que ya está en la sesión: si el modo nuevo usa la
    /// misma cámara y el mismo tipo de visor, no se sacan ni se vuelven a poner las
    /// salidas (cada vez que se tocan, iOS reinicia la cámara por dentro).
    private var photoGraph: (device: AVCaptureDevice, portraitPreview: Bool)?
    /// Si la cámara doble da RAW Bayer en este iPhone (se averigua la primera vez).
    private var dualHasRaw: Bool?
    /// Retrato con muy poca luz: con la profundidad prendida la cámara doble llega a su
    /// tope de exposición y el visor queda oscuro; se pasa a la principal sola (sin
    /// profundidad de hardware, el desenfoque sale de la silueta). Vuelve al salir de Retrato.
    private var portraitLowLight = false
    private var portraitDarkChecks = 0
    private var portraitChecks = 0

    /// Cuadros del visor de Retrato derechos (y espejados en la frontal).
    private func orientPortraitFrames() {
        guard let c = videoDataOutput.connection(with: .video) else { return }
        if #available(iOS 17.0, *) {
            if c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
        } else if c.isVideoOrientationSupported {
            c.videoOrientation = .portrait
        }
        if c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = useFront
        }
    }

    private func configurePhoto(_ m: CaptureMode) {
        let started = Date()
        var commits = 1
        session.beginConfiguration()
        let fromPhoto = photoGraph != nil && session.outputs.contains { $0 === photoOutput }
        if fromPhoto {
            // Entre modos de foto solo se sacan las salidas que no son de foto.
            for o in session.outputs where o !== photoOutput && o !== videoDataOutput { session.removeOutput(o) }
            if let a = audioInput { session.removeInput(a); audioInput = nil }
        } else {
            detachAll(keepAudio: false)
            photoGraph = nil
        }
        macroCrop = 1
        macroUsesTele = false
        if m != .portrait { portraitLowLight = false }
        portraitDarkChecks = 0
        portraitChecks = 0
        switch m {
        case _ where useFront: use(front)
        case .portrait where lens == .ultraWide && ultraWide != nil: use(ultraWide)
        case .portrait where lens == .tele && telephoto != nil: use(telephoto)
        case .portrait where dualHasRaw == false: use(wide)
        case .portrait where portraitLowLight: use(wide)
        case .portrait: use(dual ?? wide)
        case .macro where macroTele && telephoto != nil:
            use(telephoto)
            macroUsesTele = true
        case .macro:
            if let uw = ultraWide, uw.minimumFocusDistance > 0, uw.minimumFocusDistance < (wide?.minimumFocusDistance ?? 1000) {
                use(uw)
                macroCrop = 2
            } else {
                use(wide)
            }
        default: use(mainCamera)
        }
        processedBurst = false
        if !session.outputs.contains(where: { $0 === photoOutput }), session.canAddOutput(photoOutput) {
            session.addOutput(photoOutput)
        }
        if session.sessionPreset != .photo, session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
        photoOutput.maxPhotoQualityPrioritization = .quality
        let wantProRAW = m == .highRes && photoOutput.isAppleProRAWSupported
        proRAW = wantProRAW
        if photoOutput.isAppleProRAWSupported, photoOutput.isAppleProRAWEnabled != wantProRAW {
            photoOutput.isAppleProRAWEnabled = wantProRAW
        }
        if #available(iOS 16.0, *), let dev = device {
            let dims = dev.activeFormat.supportedMaxPhotoDimensions
            if let maxDim = dims.max(by: { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }),
               photoOutput.maxPhotoDimensions.width != maxDim.width || photoOutput.maxPhotoDimensions.height != maxDim.height {
                photoOutput.maxPhotoDimensions = maxDim
            }
        }

        // Retrato: la cámara doble tiene que dar RAW Bayer; si no, se vuelve a la principal.
        // Solo la primera vez hace falta aplicar la configuración para saberlo.
        var formats: [OSType] = []
        if m == .portrait, dualHasRaw == nil, let d = dual, device === d {
            session.commitConfiguration()
            commits += 1
            formats = rawFormats()
            dualHasRaw = !formats.isEmpty
            session.beginConfiguration()
            if formats.isEmpty { use(wide) }
        }
        // Profundidad: se apaga acá; en Retrato se prende después de aplicar la cámara
        // doble (antes iOS todavía no sabe si la admite).
        if m != .portrait {
            if photoOutput.isPortraitEffectsMatteDeliveryEnabled { photoOutput.isPortraitEffectsMatteDeliveryEnabled = false }
            if photoOutput.isDepthDataDeliveryEnabled { photoOutput.isDepthDataDeliveryEnabled = false }
        }

        // Cuadros del visor. Se rearman solo si cambió la cámara o el tipo de visor
        // (Retrato: BGRA derecho para el desenfoque en vivo; el resto: sin girar,
        // para el botón TF y la medición de luces de la ráfaga).
        let portraitPreview = m == .portrait
        let keepFrames = fromPhoto && session.outputs.contains { $0 === videoDataOutput }
            && photoGraph?.device === device && photoGraph?.portraitPreview == portraitPreview
        if !keepFrames {
            if session.outputs.contains(where: { $0 === videoDataOutput }) { session.removeOutput(videoDataOutput) }
            videoDataOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: portraitPreview
                                                ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
            videoDataOutput.alwaysDiscardsLateVideoFrames = true
            videoDataOutput.setSampleBufferDelegate(self, queue: videoQueue)
            if session.canAddOutput(videoDataOutput) { session.addOutput(videoDataOutput) }
        }
        tracker.rotated = m == .portrait
        tracker.stop()
        subjects.rotated = m == .portrait
        subjects.reset()
        userTap = false
        autoPoint = nil
        session.commitConfiguration()
        if m == .portrait, photoOutput.isDepthDataDeliverySupported, !photoOutput.isDepthDataDeliveryEnabled {
            session.beginConfiguration()
            photoOutput.isDepthDataDeliveryEnabled = true
            photoOutput.isPortraitEffectsMatteDeliveryEnabled = photoOutput.isPortraitEffectsMatteDeliverySupported
            session.commitConfiguration()
            commits += 1
        }
        // El giro se aplica con la cámara ya armada: dentro de la misma configuración
        // en que cambia la lente, iOS puede no aceptarlo y el visor de Retrato
        // recibía cuadros acostados (se veía una imagen de costado encima).
        if portraitPreview { orientPortraitFrames() }
        formats = rawFormats()
        if let dev = device { photoGraph = (dev, portraitPreview) }
        ShotLog.write(String(format: "MODO %@ · cámara lista en %.0f ms (%@, %d aplicación%@)", m.rawValue,
                             Date().timeIntervalSince(started) * 1000, fromPhoto ? "sin rearmar" : "armado completo",
                             commits, commits == 1 ? "" : "es"))

        // Cámara virtual (doble): en Retrato se fija la lente principal. Si al hacer
        // zoom pasara al tele, cambian el ISO, los tiempos y el RAW en plena ráfaga.
        if #available(iOS 15.0, *), let dev = device, dev.isVirtualDevice,
           (try? dev.lockForConfiguration()) != nil {
            let behavior: AVCaptureDevice.PrimaryConstituentDeviceSwitchingBehavior = m == .portrait ? .locked : .auto
            if dev.activePrimaryConstituentDeviceSwitchingBehavior != behavior {
                dev.setPrimaryConstituentDeviceSwitchingBehavior(behavior, restrictedSwitchingBehaviorConditions: [])
            }
            dev.unlockForConfiguration()
        }

        if let dev = device {
            if m == .macro, dev.isAutoFocusRangeRestrictionSupported, (try? dev.lockForConfiguration()) != nil {
                dev.autoFocusRangeRestriction = .near
                dev.unlockForConfiguration()
            } else if dev.isAutoFocusRangeRestrictionSupported, (try? dev.lockForConfiguration()) != nil {
                dev.autoFocusRangeRestriction = .none
                dev.unlockForConfiguration()
            }
            setZoom(dev, 1)
        }

        guard let format = formats.first else {
            rawFormat = 0
            // Sin RAW (cámara frontal): la ráfaga usa frames procesados y el mismo merge.
            processedBurst = m != .highRes
            let front = useFront
            DispatchQueue.main.async {
                self.isReady = true
                self.status = m == .highRes ? "Alta resolución (HEIF del sensor)"
                    : (front ? "Frontal · ráfaga procesada" : "Ráfaga procesada (sin RAW)")
            }
            return
        }
        rawFormat = format
        let maxExp = CMTimeGetSeconds(device?.activeFormat.maxExposureDuration ?? .zero)
        let depth = photoOutput.isDepthDataDeliveryEnabled
        let pro = proRAW
        DispatchQueue.main.async {
            self.isReady = true
            var s = String(format: "%@ listo · exp. máx. %.2f s", pro ? "ProRAW" : "RAW", maxExp)
            if depth { s += " · profundidad" }
            self.status = s
        }
    }

    private func rawFormats() -> [OSType] {
        photoOutput.availableRawPhotoPixelFormatTypes.filter {
            proRAW ? AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) : !AVCapturePhotoOutput.isAppleProRAWPixelFormat($0)
        }
    }

    // MARK: - Video (película)

    private func configureMovie(_ m: CaptureMode, _ base: VideoSettings) {
        photoGraph = nil
        var vs = base
        switch m {
        case .slowMotion:
            vs.resolution = .hd1080
            vs.fps = base.slowMotionFps
            vs.stabilization = .standard
        case .cinematicPan:
            vs.fps = 60
            vs.stabilization = .active
        default: break
        }
        session.beginConfiguration()
        detachAll(keepAudio: true)
        use(m == .video && !useFront ? (virtualBack ?? mainCamera) : mainCamera)
        attachAudio()
        configureAudio(vs)
        if session.canAddOutput(movieOutput) { session.addOutput(movieOutput) }
        session.sessionPreset = .inputPriority
        let chosen = applyVideoFormat(vs, connection: { self.movieOutput.connection(with: .video) })
        if let c = movieOutput.connection(with: .video) {
            // Códec y bitrate elegido (LMC pref_bitrate_key).
            let codec: AVVideoCodecType = vs.hevc && movieOutput.availableVideoCodecTypes.contains(.hevc) ? .hevc : .h264
            var out: [String: Any] = [AVVideoCodecKey: codec]
            if vs.bitrate > 0 {
                out[AVVideoCompressionPropertiesKey] = [AVVideoAverageBitRateKey: vs.bitrate * 1_000_000]
            }
            var err: NSError?
            if !HPTryObjC({ self.movieOutput.setOutputSettings(out, for: c) }, &err) {
                _ = HPTryObjC({ self.movieOutput.setOutputSettings([AVVideoCodecKey: codec], for: c) }, &err)
            }
        }
        if let a = movieOutput.connection(with: .audio) {
            // Estéreo: AAC de 2 canales a 48 kHz y 256 kbps.
            let keys = movieOutput.supportedOutputSettingsKeys(for: a)
            if vs.audioMode == .stereo, keys.contains(AVNumberOfChannelsKey) {
                let audio: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: 2,
                                            AVSampleRateKey: 48_000, AVEncoderBitRateKey: 256_000]
                var err: NSError?
                _ = HPTryObjC({ self.movieOutput.setOutputSettings(audio, for: a) }, &err)
            }
        }
        session.commitConfiguration()
        if let dev = device {
            if usingVirtual {
                guard (try? dev.lockForConfiguration()) != nil else { return }
                dev.videoZoomFactor = virtualZoom(dev, vs.stabilization.zoom)
                dev.unlockForConfiguration()
            } else {
                setZoom(dev, vs.stabilization.zoom)
            }
        }
        publishVideoReady(vs, chosen)
    }

    // MARK: - Frames (timelapse, video nocturno, panorama, photo sphere)

    private func configureFrames(_ m: CaptureMode, _ base: VideoSettings) {
        photoGraph = nil
        var vs = base
        switch m {
        case .timelapse:
            vs.fps = 30
        case .nightVideo:
            vs.fps = 30
            vs.resolution = .hd1080
        case .pixelHDR:
            vs.fps = min(vs.fps, 30)
        case .pixelStable, .pixelBokeh:
            // La estabilización y el desenfoque los hace iCam: la de Apple, apagada.
            vs.fps = 30
            vs.resolution = .hd1080
            vs.stabilization = .off
        case .magicZoom:
            // 4K a 60 fps: el zoom es un recorte digital por cuadro, así que la
            // resolución extra es la que se gasta al acercar.
            vs.fps = 60
            vs.resolution = .uhd4k
            // Estabilización estándar: la "active" (cinematicExtended) suma 150–250 ms de retraso.
            // El seguimiento de la persona ya suaviza el encuadre.
            vs.stabilization = .standard
        default:
            vs.fps = 30
            vs.resolution = .hd1080
            vs.stabilization = .off
        }
        session.beginConfiguration()
        let withAudio = m == .nightVideo || m == .magicZoom || m == .pixelHDR || m == .pixelStable || m == .pixelBokeh
            || [.slowShutter, .parallelWorld, .timeFreeze, .clone, .vlog].contains(m)
        // Apple Log: la sesión no debe elegir sola el espacio de color.
        session.automaticallyConfiguresCaptureDeviceForWideColor = m != .pixelHDR
        detachAll(keepAudio: withAudio)
        use(m.pipeline == .stitch ? wide : m == .pixelBokeh ? (depthCamera ?? mainCamera)
            : m == .pixelHDR ? logCamera : mainCamera)
        if withAudio { attachAudio(); configureAudio(vs) }
        if m == .magicZoom, let dev = device {
            if pickVideoFormat(dev, vs) == nil { vs.resolution = .hd1080 }
            if pickVideoFormat(dev, vs) == nil { vs.fps = 30; vs.resolution = .uhd4k }
            if pickVideoFormat(dev, vs) == nil { vs.resolution = .hd1080 }
        }
        // x420 (10 bits) recién está disponible con el formato Apple Log activo: se pone más abajo.
        let pixelFormat = m == .magicZoom || m == .pixelHDR ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            : kCVPixelFormatType_32BGRA
        videoDataOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat]
        videoDataOutput.alwaysDiscardsLateVideoFrames = m != .timelapse
        videoDataOutput.setSampleBufferDelegate(self, queue: videoQueue)
        if session.canAddOutput(videoDataOutput) { session.addOutput(videoDataOutput) }
        if withAudio {
            audioDataOutput.setSampleBufferDelegate(self, queue: videoQueue)
            if session.canAddOutput(audioDataOutput) { session.addOutput(audioDataOutput) }
        }
        session.sessionPreset = .inputPriority
        let chosen = applyVideoFormat(vs, connection: { self.videoDataOutput.connection(with: .video) })
        if m == .pixelHDR { pixelHDRReady = false; applyAppleLog(vs) }
        if m == .pixelBokeh { attachDepth(vs) }
        if m == .magicZoom, let c = videoDataOutput.connection(with: .video) {
            // Horizontal, como Xiaomi: cuadros apaisados en la orientación nativa del sensor.
            if #available(iOS 17.0, *) {
                if c.isVideoRotationAngleSupported(0) { c.videoRotationAngle = 0 }
            } else if c.isVideoOrientationSupported {
                c.videoOrientation = .landscapeRight
            }
        }
        session.commitConfiguration()
        if m == .pixelHDR {
            // La lista de formatos de la salida se actualiza recién con la configuración aplicada:
            // antes, x420 no aparecía aunque el formato Apple Log ya estuviera elegido.
            // Pedir un formato que la salida no ofrece cierra la app (excepción de AVFoundation).
            let tenBit = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            let avail = videoDataOutput.availableVideoPixelFormatTypes
            if avail.contains(tenBit) {
                videoDataOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: tenBit]
                pixelHDRReady = true
            } else {
                publishAudio("Este iPhone no entrega video de 10 bits en este modo")
            }
            var log = "VIDEO HDR: cámara \(device?.localizedName ?? "-"), salida \(avail.map { String(format: "%08x", $0) })"
            if #available(iOS 17.0, *), let d = device {
                log += ", Apple Log activo \(d.activeColorSpace == .appleLog), formatos Log \(d.formats.filter { $0.supportedColorSpaces.contains(.appleLog) }.count)"
            }
            ShotLog.write(log + ", listo \(pixelHDRReady)")
        }
        if let dev = device {
            setZoom(dev, 1)
            // Dos lentes con ultra gran angular: arrancar en la principal (1× de la app).
            if m == .pixelBokeh, dev.deviceType == .builtInDualWideCamera,
               let z = dev.virtualDeviceSwitchOverVideoZoomFactors.first, (try? dev.lockForConfiguration()) != nil {
                dev.videoZoomFactor = CGFloat(truncating: z)
                dev.unlockForConfiguration()
            }
            if m == .nightVideo, (try? dev.lockForConfiguration()) != nil {
                if dev.isLowLightBoostSupported { dev.automaticallyEnablesLowLightBoostWhenAvailable = true }
                dev.unlockForConfiguration()
            }
        }
        publishVideoReady(vs, chosen)
    }

    @discardableResult
    private func applyVideoFormat(_ vs: VideoSettings,
                                  connection: () -> AVCaptureConnection?) -> AVCaptureVideoStabilizationMode {
        guard let dev = device else { return .off }
        // Como los fps por lente de LMC (pref_4k_60fps, pref_60_fps_*): si esta
        // lente no da la resolución a esos fps, primero se bajan los fps y después
        // la resolución.
        var vs = vs
        if pickVideoFormat(dev, vs) == nil {
            let wanted = vs
            for f in [60, 30, 24] where f < wanted.fps {
                vs.fps = f
                if pickVideoFormat(dev, vs) != nil { break }
            }
            if pickVideoFormat(dev, vs) == nil { vs = wanted; vs.resolution = .hd1080 }
        }
        if let format = pickVideoFormat(dev, vs), (try? dev.lockForConfiguration()) != nil {
            dev.activeFormat = format
            let fps = Int32(vs.fps)
            if format.videoSupportedFrameRateRanges.contains(where: { $0.maxFrameRate >= Double(fps) }) {
                dev.activeVideoMinFrameDuration = CMTime(value: 1, timescale: fps)
                dev.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: fps)
            }
            dev.unlockForConfiguration()
        }
        var chosen: AVCaptureVideoStabilizationMode = .off
        if let c = connection() {
            chosen = vs.stabilization.candidates.first { dev.activeFormat.isVideoStabilizationModeSupported($0) } ?? .off
            if c.isVideoStabilizationSupported { c.preferredVideoStabilizationMode = chosen }
            if #available(iOS 17.0, *) {
                if c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
            } else if c.isVideoOrientationSupported {
                c.videoOrientation = .portrait
            }
        }
        return chosen
    }

    /// Formato de 10 bits con Apple Log (iPhone 15 Pro+) y espacio de color Apple Log.
    private func applyAppleLog(_ vs: VideoSettings) {
        guard #available(iOS 17.0, *) else {
            publishAudio("Apple Log necesita iOS 17 o posterior")
            return
        }
        guard let dev = device else { return }
        let logFormats = dev.formats.filter { f in
            f.supportedColorSpaces.contains(.appleLog)
                && CMFormatDescriptionGetMediaSubType(f.formatDescription) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                && f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= Double(vs.fps) }
        }
        let format = logFormats.first { CMVideoFormatDescriptionGetDimensions($0.formatDescription).width == vs.resolution.width }
            ?? logFormats.first
        guard let format, (try? dev.lockForConfiguration()) != nil else {
            publishAudio("Este iPhone no graba en Apple Log: el modo necesita un iPhone 15 Pro o posterior")
            return
        }
        dev.activeFormat = format
        if dev.activeFormat.supportedColorSpaces.contains(.appleLog) { dev.activeColorSpace = .appleLog }
        let fps = Int32(vs.fps)
        if format.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= Double(fps) && Double(fps) <= $0.maxFrameRate }) {
            dev.activeVideoMinFrameDuration = CMTime(value: 1, timescale: fps)
            dev.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: fps)
        }
        dev.unlockForConfiguration()
    }

    /// BV de la escena (APEX: Bv = Av + Tv − Sv, Sv = log2(0.3·ISO)), para el árbol de tuning de Pixel.
    var sceneBrightnessValue: Float {
        guard let d = device else { return 5 }
        let t = CMTimeGetSeconds(d.exposureDuration)
        let n = Double(d.lensAperture), iso = Double(d.iso)
        guard t > 0, iso > 0, n > 0 else { return 5 }
        return Float(log2(n * n) + log2(1 / t) - log2(0.3 * iso))
    }

    private func publishVideoReady(_ vs: VideoSettings, _ stab: AVCaptureVideoStabilizationMode) {
        guard let dev = device else { return }
        let d = CMVideoFormatDescriptionGetDimensions(dev.activeFormat.formatDescription)
        let fps = Int((1 / CMTimeGetSeconds(dev.activeVideoMinFrameDuration)).rounded())
        let stabName = Self.name(of: stab)
        DispatchQueue.main.async {
            self.isReady = true
            self.status = "\(d.width)x\(d.height) · \(fps) fps · estab. \(stabName)"
        }
    }

    private func pickVideoFormat(_ dev: AVCaptureDevice, _ vs: VideoSettings) -> AVCaptureDevice.Format? {
        let matching = dev.formats.filter { f in
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return d.width == vs.resolution.width
                && f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= Double(vs.fps) }
        }
        let eightBit = matching.filter {
            CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        }
        let pool = eightBit.isEmpty ? matching : eightBit
        return pool.first { f in vs.stabilization.candidates.contains { f.isVideoStabilizationModeSupported($0) } }
            ?? pool.first
    }

    private func setZoom(_ dev: AVCaptureDevice, _ z: CGFloat) {
        guard (try? dev.lockForConfiguration()) != nil else { return }
        dev.videoZoomFactor = min(max(z, 1), dev.activeFormat.videoMaxZoomFactor)
        dev.unlockForConfiguration()
    }

    // MARK: - Controles (toque para enfocar, exposición, enfoque manual, zoom, linterna)

    /// Punto en coordenadas de dispositivo (0..1), como lo da la vista previa.
    /// Como GCam: el toque mueve el punto de medición y la exposición sigue
    /// ajustándose; con \`lock\` (toque largo) foco y exposición quedan fijos.
    func focus(at p: CGPoint, lock: Bool = false) {
        sessionQueue.async {
            guard let dev = self.device, (try? dev.lockForConfiguration()) != nil else { return }
            self.tapLocked = lock
            self.userTap = true
            if self.areaObserver == nil {
                self.areaObserver = NotificationCenter.default.addObserver(
                    forName: .AVCaptureDeviceSubjectAreaDidChange, object: nil, queue: nil) { [weak self] _ in
                    self?.releaseTap()
                }
            }
            if dev.isFocusPointOfInterestSupported { dev.focusPointOfInterest = p }
            if dev.isFocusModeSupported(.autoFocus) { dev.focusMode = .autoFocus }
            if dev.isExposurePointOfInterestSupported { dev.exposurePointOfInterest = p }
            let ae: AVCaptureDevice.ExposureMode = lock ? .autoExpose : .continuousAutoExposure
            if dev.isExposureModeSupported(ae) { dev.exposureMode = ae }
            dev.isSubjectAreaChangeMonitoringEnabled = true
            dev.unlockForConfiguration()
        }
    }

    func setExposureBias(_ ev: Float) {
        sessionQueue.async {
            guard let dev = self.device, (try? dev.lockForConfiguration()) != nil else { return }
            dev.setExposureTargetBias(min(max(ev, dev.minExposureTargetBias), dev.maxExposureTargetBias))
            dev.unlockForConfiguration()
        }
    }

    /// Zoom mágico: como DollyZoomModule de Xiaomi, exposición y balance de
    /// blancos quedan fijos mientras se graba (si no, al alejarse cambian la luz
    /// y el color del fondo y se nota como parpadeo). El foco sigue en continuo,
    /// pero suave, porque la persona cambia de distancia.
    /// Zoom mágico en vertical u horizontal: rota los cuadros de la salida.
    func setDollyPortrait(_ portrait: Bool) {
        sessionQueue.async {
            guard let c = self.videoDataOutput.connection(with: .video) else { return }
            if #available(iOS 17.0, *) {
                let a: CGFloat = portrait ? 90 : 0
                if c.isVideoRotationAngleSupported(a) { c.videoRotationAngle = a }
            } else if c.isVideoOrientationSupported {
                c.videoOrientation = portrait ? .portrait : .landscapeRight
            }
        }
    }

    /// Toque corto con enfoque de una vez (.autoFocus) y medición en el punto: si nadie
    /// lo suelta, el foco queda clavado a esa distancia y la exposición sigue midiendo
    /// ese punto aunque se mueva la cámara (visor oscuro si se tocó algo claro). Como
    /// la cámara de iOS y GCam, cuando cambia la escena vuelve a foco y exposición
    /// continuos en el centro. El toque largo (bloqueo) no se suelta.
    private var tapLocked = false
    private var areaObserver: NSObjectProtocol?

    /// Vuelve a foco y exposición automáticos (también al perder un sujeto seguido).
    func releaseTap() {
        sessionQueue.async {
            guard !self.tapLocked, let dev = self.device, (try? dev.lockForConfiguration()) != nil else { return }
            self.userTap = false
            self.autoPoint = nil
            let c = CGPoint(x: 0.5, y: 0.5)
            if dev.isFocusPointOfInterestSupported { dev.focusPointOfInterest = c }
            if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
            if dev.isExposurePointOfInterestSupported { dev.exposurePointOfInterest = c }
            if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
            dev.isSubjectAreaChangeMonitoringEnabled = false
            dev.unlockForConfiguration()
        }
    }

    func setDollyLock(_ on: Bool) {
        sessionQueue.async {
            guard let dev = self.device, (try? dev.lockForConfiguration()) != nil else { return }
            defer { dev.unlockForConfiguration() }
            if on {
                if dev.isExposureModeSupported(.locked) { dev.exposureMode = .locked }
                if dev.isWhiteBalanceModeSupported(.locked) { dev.whiteBalanceMode = .locked }
                // Xiaomi graba el dolly con el foco fijo (DollyZoomModule.FIXED_AF_DISTANCE): si el foco
                // se mueve, la imagen cambia de tamaño (focus breathing) y el seguimiento lo toma como
                // zoom, que era el salto que se veía. Queda donde estaba la persona al empezar.
                if dev.isFocusModeSupported(.locked) { dev.focusMode = .locked }
            } else {
                if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
                if dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    dev.whiteBalanceMode = .continuousAutoWhiteBalance
                }
                if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
            }
        }
    }

    /// Exposición prolongada: la exposición de cada escena de Xiaomi
    /// (AmbilightModule.updateExposureParameters): tiempo e ISO fijos donde los fija, la
    /// compensación, y el fps máximo bajo para que con poca luz cada cuadro exponga más.
    /// nil vuelve a la exposición automática y a 30 fps.
    func applyAmbilight(_ scene: AmbilightScene?) {
        sessionQueue.async {
            guard let dev = self.device, (try? dev.lockForConfiguration()) != nil else { return }
            defer { dev.unlockForConfiguration() }
            let f = dev.activeFormat
            let minFps = f.videoSupportedFrameRateRanges.map { $0.minFrameRate }.min() ?? 30
            guard let scene else {
                if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
                dev.setExposureTargetBias(0)
                dev.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
                return
            }
            let fps = max(Double(scene.fps), minFps)
            dev.activeVideoMaxFrameDuration = CMTime(seconds: 1 / fps, preferredTimescale: 1_000_000)
            if let secs = scene.exposure {
                let longest = min(CMTimeGetSeconds(f.maxExposureDuration), 1 / minFps)
                let dur = min(max(secs, CMTimeGetSeconds(f.minExposureDuration)), longest)
                // ISO: el de Xiaomi si lo fija; si no, el que mantiene la exposición actual con la compensación.
                let tet = CMTimeGetSeconds(dev.exposureDuration) * Double(dev.iso) * pow(2, Double(scene.ev))
                let iso = scene.iso > 0 ? scene.iso : Float(tet / dur)
                if dur > 1 / 30 { dev.activeVideoMaxFrameDuration = CMTime(seconds: dur, preferredTimescale: 1_000_000) }
                dev.setExposureModeCustom(duration: CMTime(seconds: dur, preferredTimescale: 1_000_000),
                                          iso: min(max(iso, f.minISO), f.maxISO), completionHandler: nil)
            } else {
                if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
                dev.setExposureTargetBias(max(min(scene.ev, dev.maxExposureTargetBias), dev.minExposureTargetBias))
            }
        }
    }

    /// Video doble usa su propia sesión de dos cámaras: la principal se apaga mientras tanto.
    func pauseSession(_ paused: Bool, then: (() -> Void)? = nil) {
        sessionQueue.async {
            if paused { if self.session.isRunning { self.session.stopRunning() } }
            else if !self.session.isRunning { self.session.startRunning() }
            then?()
        }
    }

    /// Enfoque manual: 0 = lo más cerca, 1 = infinito. nil vuelve al autofoco.
    func setManualFocus(_ lens: Float?) {
        sessionQueue.async {
            guard let dev = self.device, (try? dev.lockForConfiguration()) != nil else { return }
            if let lens, dev.isLockingFocusWithCustomLensPositionSupported {
                dev.setFocusModeLocked(lensPosition: min(max(lens, 0), 1))
            } else if dev.isFocusModeSupported(.continuousAutoFocus) {
                dev.focusMode = .continuousAutoFocus
            }
            dev.unlockForConfiguration()
        }
    }

    /// Zoom máximo útil del sensor activo (tope de calidad: 6×).
    var maxZoomFactor: CGFloat {
        if usingVirtual, let d = device { return min(d.maxAvailableVideoZoomFactor / virtualBase, 10) }
        return min(device?.activeFormat.videoMaxZoomFactor ?? 1, 6)
    }

    /// Zoom real del sensor en este momento (durante un cambio, el valor intermedio).
    var currentZoomFactor: CGFloat {
        guard let d = device else { return 1 }
        return usingVirtual ? d.videoZoomFactor / virtualBase : d.videoZoomFactor
    }

    func setZoomFactor(_ z: CGFloat) {
        // Con RAW Bayer iOS exige zoom 1 en el sensor: el zoom es digital (visor
        // escalado y recorte en el pipeline).
        sessionQueue.async {
            if self.usingVirtual, let dev = self.device {
                // Cámara virtual: Apple cambia de lente sola, sin reconfigurar la sesión.
                guard (try? dev.lockForConfiguration()) != nil else { return }
                dev.videoZoomFactor = self.virtualZoom(dev, z)
                dev.unlockForConfiguration()
                return
            }
            // Como GCam: cada rango de zoom usa su lente física. Grabando no se cambia
            // de lente (rearmar la sesión cortaría la toma): se sigue con zoom en la actual.
            let want = self.lens(for: z, mode: self.mode)
            if want != self.lens && !self.recordingFlag {
                self.lens = want
                self.applyMode(self.mode, video: self.lastVideo)
            }
            if let dev = self.device {
                let base: CGFloat = self.lens == .ultraWide ? 0.5 : (self.lens == .tele ? max(self.teleFactor, 1) : 1)
                self.setZoom(dev, self.digitalZoom ? 1 : (want == self.lens ? self.residualZoom(z, mode: self.mode) : max(z / base, 1)))
            }
        }
    }

    /// El zoom se hace en software: modos de foto con RAW Bayer.
    var digitalZoom: Bool {
        mode == .magicZoom || (mode.isPhoto && rawFormat != 0)
    }

    var hasTorch: Bool { device?.hasTorch ?? false }

    func setTorch(_ on: Bool) {
        sessionQueue.async {
            guard let dev = self.device, dev.hasTorch, (try? dev.lockForConfiguration()) != nil else { return }
            dev.torchMode = on ? .on : .off
            dev.unlockForConfiguration()
        }
    }

    /// Fija exposición y balance de blancos (panorama / photo sphere).
    func lockExposure(_ locked: Bool) {
        sessionQueue.async {
            guard let dev = self.device, (try? dev.lockForConfiguration()) != nil else { return }
            if locked {
                if dev.isExposureModeSupported(.locked) { dev.exposureMode = .locked }
                if dev.isWhiteBalanceModeSupported(.locked) { dev.whiteBalanceMode = .locked }
            } else {
                if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
                if dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { dev.whiteBalanceMode = .continuousAutoWhiteBalance }
            }
            dev.unlockForConfiguration()
        }
    }

    /// Campo visual del lado largo del sensor, en radianes.
    var fieldOfViewLong: Double {
        Double(device?.activeFormat.videoFieldOfView ?? 65) * .pi / 180
    }

    static func name(of m: AVCaptureVideoStabilizationMode) -> String {
        switch m {
        case .off: return "apagada"
        case .standard: return "estándar"
        case .cinematic: return "cinemática"
        case .cinematicExtended: return "activa"
        case .auto: return "auto"
        default: return "bloqueada"
        }
    }

    // MARK: - Ráfagas RAW

    /// Exposición del visor guardada al tocar el obturador.
    private var frozenExposure: (duration: Double, iso: Float)?

    /// Poca luz (para la noche automática): tiempo × ISO del visor alto, como
    /// 1/30 s a ISO 1250 o más.
    var isDark: Bool {
        guard let dev = device else { return false }
        return CMTimeGetSeconds(dev.exposureDuration) * Double(dev.iso) >= 40
    }

    func freezeExposure() {
        guard let dev = device else { frozenExposure = nil; return }
        frozenExposure = (CMTimeGetSeconds(dev.exposureDuration), dev.iso)
    }

    /// Exposición del visor que usó el último plan (para el log).
    private(set) var lastViewfinder: (duration: Double, iso: Float, frozen: Bool, mode: String) = (0, 0, false, "")
    /// Luces del visor (parte casi blanca) que usó el último plan.
    private(set) var lastClipped: Float = 0
    /// Sombras del visor (lineal, percentil 25) al disparar.
    private(set) var lastShadow: Float = -1
    /// Mediana de la luma del visor al disparar (0…255).
    private(set) var lastPreviewMedian: Int = -1
    let highlights = HighlightMeter()

    func plan(tuning: Tuning, kind: ShotKind) -> ExposurePlan? {
        guard let dev = device else { return nil }
        defer { frozenExposure = nil }
        let modes: [AVCaptureDevice.ExposureMode: String] = [.locked: "fija", .autoExpose: "toque", .continuousAutoExposure: "continua", .custom: "manual"]
        lastViewfinder = (frozenExposure?.duration ?? CMTimeGetSeconds(dev.exposureDuration),
                          frozenExposure?.iso ?? dev.iso, frozenExposure != nil, modes[dev.exposureMode] ?? "?")
        lastClipped = highlights.clippedFraction
        lastShadow = highlights.shadowLevel
        lastPreviewMedian = highlights.previewMedian
        return ExposurePlanner.plan(device: dev, tuning: tuning, kind: kind,
                                    astroSeconds: tuning.astroDuration.rawValue, viewfinder: frozenExposure,
                                    clipped: lastClipped, shadowLevel: lastShadow, bias: dev.exposureTargetBias)
    }

    /// Plan estimado para mostrar la duración en el obturador (sin tocar el estado del disparo).
    func estimatePlan(tuning: Tuning, kind: ShotKind) -> ExposurePlan? {
        guard let dev = device else { return nil }
        return ExposurePlanner.plan(device: dev, tuning: tuning, kind: kind,
                                    astroSeconds: tuning.astroDuration.rawValue, clipped: highlights.clippedFraction,
                                    shadowLevel: highlights.shadowLevel, bias: dev.exposureTargetBias)
    }

    var hasRaw: Bool { rawFormat != 0 }

    /// Captura `plan.frameCount` frames RAW y entrega cada uno apenas llega
    /// (no se guardan todos: astro puede tener cientos). iOS limita la cantidad por
    /// pedido (`maxBracketedCapturePhotoCount`), así que se encadenan pedidos.
    func captureBurst(plan: ExposurePlan,
                      keepBayer: Bool = false,
                      onFrame: @escaping @Sendable (CapturedFrame, Int) -> Void,
                      completion: @escaping @Sendable (Result<Int, Error>) -> Void) {
        sessionQueue.async {
            guard let dev = self.device, self.mode.isPhoto, self.rawFormat != 0 || self.processedBurst,
                  self.activeBurst == nil else {
                completion(.failure(CameraError.notReady))
                return
            }
            // Astro: foco al infinito (como Pixel). El cielo no tiene contraste y el
            // autofoco se iba a cerca (foto desenfocada del 8/12). Si el usuario puso
            // foco manual, se respeta; al terminar vuelve el autofoco.
            var astroFocus = false
            if plan.kind == .astro, dev.focusMode != .locked, dev.isLockingFocusWithCustomLensPositionSupported,
               (try? dev.lockForConfiguration()) != nil {
                dev.setFocusModeLocked(lensPosition: 1.0)
                dev.unlockForConfiguration()
                astroFocus = true
                ShotLog.write("Astro: foco fijo al infinito (lente 1.0)")
                Thread.sleep(forTimeInterval: 0.4)   // que la lente llegue antes del primer cuadro
            }
            let burst = BurstCaptureDelegate(target: plan.frameCount, plan: plan,
                                             minISO: dev.activeFormat.minISO,
                                             keepBayer: keepBayer,
                                             onFrame: onFrame) { [weak self] result in
                self?.sessionQueue.async {
                    self?.activeBurst = nil
                    if astroFocus, let d = self?.device, d.isFocusModeSupported(.continuousAutoFocus),
                       (try? d.lockForConfiguration()) != nil {
                        d.focusMode = .continuousAutoFocus
                        d.unlockForConfiguration()
                    }
                }
                completion(result)
            }
            burst.requestNext = { [weak self, weak burst] count in
                guard let self, let burst else { return }
                self.issue(count: count, plan: plan, delegate: burst)
            }
            self.activeBurst = burst
            let perRequest = plan.kind == .highRes ? 1 : self.photoOutput.maxBracketedCapturePhotoCount
            burst.start(maxPerRequest: perRequest)
        }
    }

    /// Corta la ráfaga en curso (Noche/Astro): termina con los cuadros que ya llegaron.
    func stopBurst() {
        sessionQueue.async { self.activeBurst?.stop() }
    }

    private func issue(count: Int, plan: ExposurePlan, delegate: BurstCaptureDelegate) {
        sessionQueue.async {
            if plan.kind == .highRes {
                // ProRAW: una sola toma a máxima resolución (Apple ya fusiona varios frames).
                let s = AVCapturePhotoSettings(rawPixelFormatType: self.rawFormat)
                if #available(iOS 16.0, *) { s.maxPhotoDimensions = self.photoOutput.maxPhotoDimensions }
                self.safeCapture(s, delegate) { delegate.fail($0) }
                return
            }
            // ISO y tiempo dentro del rango real del formato activo (fuera de rango,
            // AVFoundation lanza una excepción y la app se cierra).
            var iso = plan.iso, duration = plan.duration
            if let f = self.device?.activeFormat {
                iso = min(max(iso, f.minISO), f.maxISO)
                if CMTimeCompare(duration, f.minExposureDuration) < 0 { duration = f.minExposureDuration }
                if CMTimeCompare(duration, f.maxExposureDuration) > 0 { duration = f.maxExposureDuration }
            }
            let items = (0..<count).map { _ in
                AVCaptureManualExposureBracketedStillImageSettings.manualExposureSettings(
                    exposureDuration: duration, iso: iso)
            }
            let settings = self.rawFormat != 0
                ? AVCapturePhotoBracketSettings(rawPixelFormatType: self.rawFormat, processedFormat: nil,
                                                bracketedSettings: items)
                : AVCapturePhotoBracketSettings(rawPixelFormatType: 0,
                                                processedFormat: [AVVideoCodecKey: AVVideoCodecType.hevc],
                                                bracketedSettings: items)
            settings.isLensStabilizationEnabled = self.photoOutput.isLensStabilizationDuringBracketedCaptureSupported
            self.safeCapture(settings, delegate) { delegate.fail($0) }
        }
    }

    /// Llama a capturePhoto atrapando las excepciones de AVFoundation.
    private func safeCapture(_ s: AVCapturePhotoSettings, _ d: AVCapturePhotoCaptureDelegate,
                             onError: (Error) -> Void) {
        applyShutterSound(s)
        var err: NSError?
        if !HPTryObjC({ self.photoOutput.capturePhoto(with: s, delegate: d) }, &err) {
            onError(err ?? CameraError.notReady)
        }
    }

    /// Retrato: una toma procesada con profundidad (cámara doble) antes de la ráfaga RAW.
    /// Devuelve la disparidad normalizada a [0, 1] (1 = cerca) y el matte de persona
    /// de Apple (pelo incluido), los dos derechos.
    /// El tercer valor es la disparidad real (1/m, derecha), para guardarla en el archivo
    /// y que Fotos / Google Fotos puedan volver a enfocar o cambiar el desenfoque.
    func captureDepth(completion done: @escaping @Sendable (CIImage?, CIImage?, CIImage?) -> Void) {
        // Una sola respuesta: la foto de profundidad o, si no llega en 3 s, sin profundidad
        // (antes, si iOS no la entregaba, el Retrato quedaba esperando para siempre).
        let once = OnceFlag()
        let completion: @Sendable (CIImage?, CIImage?, CIImage?) -> Void = { d, m, r in
            if once.take() { done(d, m, r) }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if once.take() {
                ShotLog.write("Retrato: la foto de profundidad no llegó en 3 s, sigo sin ella")
                done(nil, nil, nil)
            }
        }
        sessionQueue.async {
            guard self.photoOutput.isDepthDataDeliveryEnabled else { completion(nil, nil, nil); return }
            let s = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
            s.isDepthDataDeliveryEnabled = true
            s.isPortraitEffectsMatteDeliveryEnabled = self.photoOutput.isPortraitEffectsMatteDeliveryEnabled
            let d = SinglePhotoDelegate { [weak self] photo in
                self?.sessionQueue.async { self?.singleDelegate = nil }
                // La disparidad real se copia antes: normalizedDepth reescribe el mapa.
                let raw = photo.flatMap(Self.rawDisparity)
                completion(photo.flatMap(Self.normalizedDepth), photo.flatMap(Self.matte), raw)
            }
            self.singleDelegate = d
            self.safeCapture(s, d) { _ in
                self.singleDelegate = nil
                completion(nil, nil, nil)
            }
        }
    }

    /// Disparidad en Float16 (un búfer nuevo, separado del que se normaliza), derecha.
    private static func rawDisparity(_ photo: AVCapturePhoto) -> CIImage? {
        guard let depth = photo.depthData?.converting(toDepthDataType: kCVPixelFormatType_DisparityFloat16) else { return nil }
        var img = CIImage(cvPixelBuffer: depth.depthDataMap, options: [.colorSpace: NSNull()])
        if let o = photo.metadata[kCGImagePropertyOrientation as String] as? UInt32,
           let orient = CGImagePropertyOrientation(rawValue: o) {
            img = img.oriented(orient)
        }
        return img
    }

    /// Datos de la lente para el EXIF: apertura real y focal equivalente a 35 mm con el zoom.
    var lensInfo: (fNumber: Float, focal35: Float) {
        guard let d = device else { return (1.78, 24) }
        let fov = Double(d.activeFormat.videoFieldOfView) * .pi / 180
        // El campo del formato es el de la lente más abierta del dispositivo (zoom 1).
        let z = Double(max(d.videoZoomFactor, 1))
        let eff = 2 * atan(tan(fov / 2) / z)
        return (d.lensAperture, Float(18 / tan(eff / 2)))
    }

    private static func matte(_ photo: AVCapturePhoto) -> CIImage? {
        guard let m = photo.portraitEffectsMatte else { return nil }
        var img = CIImage(cvPixelBuffer: m.mattingImage, options: [.colorSpace: NSNull()])
        if let o = photo.metadata[kCGImagePropertyOrientation as String] as? UInt32,
           let orient = CGImagePropertyOrientation(rawValue: o) {
            img = img.oriented(orient)
        }
        return img
    }

    /// Alta resolución en iPhones sin ProRAW: HEIF a la resolución máxima del sensor.
    func captureProcessedMax(completion: @escaping @Sendable (Data?) -> Void) {
        sessionQueue.async {
            let s = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
            if #available(iOS 16.0, *) { s.maxPhotoDimensions = self.photoOutput.maxPhotoDimensions }
            s.photoQualityPrioritization = .quality
            let d = SinglePhotoDelegate { [weak self] photo in
                self?.sessionQueue.async { self?.singleDelegate = nil }
                completion(photo?.fileDataRepresentation())
            }
            self.singleDelegate = d
            self.applyShutterSound(s)
            self.photoOutput.capturePhoto(with: s, delegate: d)
        }
    }

    private static func normalizedDepth(_ photo: AVCapturePhoto) -> CIImage? {
        guard var depth = photo.depthData else { return nil }
        if depth.depthDataType != kCVPixelFormatType_DisparityFloat32 {
            depth = depth.converting(toDepthDataType: kCVPixelFormatType_DisparityFloat32)
        }
        let map = depth.depthDataMap
        CVPixelBufferLockBaseAddress(map, [])
        defer { CVPixelBufferUnlockBaseAddress(map, []) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return nil }
        let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map)
        let row = CVPixelBufferGetBytesPerRow(map) / 4
        let p = base.assumingMemoryBound(to: Float32.self)
        var vals: [Float] = []
        vals.reserveCapacity(w * h / 4)
        for y in stride(from: 0, to: h, by: 2) {
            for x in stride(from: 0, to: w, by: 2) where p[y * row + x].isFinite { vals.append(p[y * row + x]) }
        }
        guard vals.count > 16 else { return nil }
        vals.sort()
        let lo = vals[vals.count / 50], hi = vals[vals.count * 49 / 50]
        guard hi - lo > 1e-6 else { return nil }
        for y in 0..<h {
            for x in 0..<w {
                let v = p[y * row + x]
                p[y * row + x] = v.isFinite ? min(max((v - lo) / (hi - lo), 0), 1) : 0
            }
        }
        var img = CIImage(cvPixelBuffer: map)
        if let o = photo.metadata[kCGImagePropertyOrientation as String] as? UInt32,
           let orient = CGImagePropertyOrientation(rawValue: o) {
            img = img.oriented(orient)
        }
        return img
    }

    // MARK: - Video (grabación a archivo)

    func toggleRecording(completion: @escaping @Sendable (Result<URL, Error>) -> Void) {
        sessionQueue.async {
            if self.movieOutput.isRecording {
                self.movieOutput.stopRecording()
                return
            }
            guard self.mode.pipeline == .movie, self.session.outputs.contains(self.movieOutput) else {
                completion(.failure(CameraError.notReady))
                return
            }
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("video-\(Int(Date().timeIntervalSince1970)).mov")
            let delegate = RecordingDelegate { [weak self] result in
                DispatchQueue.main.async { self?.isRecording = false }
                self?.sessionQueue.async { self?.recordingDelegate = nil }
                completion(result)
            }
            self.recordingDelegate = delegate
            self.movieOutput.startRecording(to: url, recordingDelegate: delegate)
            DispatchQueue.main.async { self.isRecording = true }
        }
    }

    /// Grabando (para no cambiar de lente en medio de la toma).
    private var recordingFlag = false

    func setRecordingFlag(_ on: Bool) {
        sessionQueue.async { self.recordingFlag = on }
        DispatchQueue.main.async { self.isRecording = on }
    }

    // MARK: - Segundo plano y visor trabado

    /// Volviendo de segundo plano: el visor muestra "Reanudando…" hasta el primer cuadro.
    @Published var resuming = false
    private var waitingFirstFrame = false
    private var observers: [NSObjectProtocol] = []

    /// Al ir a segundo plano se para la sesión (iOS la interrumpe igual) para que al volver
    /// arranque limpia en vez de quedar en el último cuadro.
    func suspend() {
        sessionQueue.async {
            guard !self.recordingFlag, self.session.isRunning else { return }
            self.session.stopRunning()
        }
    }

    func resume() {
        DispatchQueue.main.async { self.resuming = true }
        sessionQueue.async {
            self.installObservers()
            self.waitingFirstFrame = true
            if !self.session.isRunning, self.device != nil { self.session.startRunning() }
            // Video (película) no tiene cuadros propios: se da por listo al ratito.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { self.resuming = false }
        }
    }

    /// Errores de la sesión (p. ej. después de una llamada): se vuelve a arrancar sola.
    private func installObservers() {
        guard observers.isEmpty else { return }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .AVCaptureSessionRuntimeError, object: session, queue: nil) { [weak self] n in
            guard let self else { return }
            let err = n.userInfo?[AVCaptureSessionErrorKey] as? NSError
            ShotLog.write("SESIÓN error \(err?.code ?? 0): se reinicia")
            self.sessionQueue.async { if !self.session.isRunning { self.session.startRunning() } }
        })
        observers.append(nc.addObserver(forName: .AVCaptureSessionInterruptionEnded, object: session, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.sessionQueue.async {
                self.waitingFirstFrame = true
                if !self.session.isRunning { self.session.startRunning() }
            }
        })
    }

    /// AE trabado (visor muy oscuro o quemado sin que la exposición intente corregir, p. ej.
    /// después de tapar el lente): se vuelve a exposición continua en el centro.
    private var aeStuckChecks = 0
    private var aeFrame = 0

    private func watchExposure() {
        aeFrame &+= 1
        guard aeFrame % 15 == 0, activeBurst == nil, !tapLocked, let dev = device else { return }
        let median = highlights.previewMedian
        guard median >= 0 else { return }
        let f = dev.activeFormat
        let dur = CMTimeGetSeconds(dev.exposureDuration)
        let frameDur = CMTimeGetSeconds(dev.activeVideoMaxFrameDuration)
        let maxExp = CMTimeGetSeconds(f.maxExposureDuration)
        let maxDur = frameDur.isFinite && frameDur > 0 ? min(frameDur, maxExp) : maxExp
        // Solo cuando la exposición claramente no está intentando corregir (en una escena
        // oscura de verdad el AE ya está cerca del tope y no se toca nada).
        watchPortraitLight(dev, median: median, dur: dur, maxDur: maxDur)
        let tooDark = median < 14 && dur < maxDur * 0.5 && dev.iso < f.maxISO * 0.5
        let tooBright = median > 240 && dur > 1.0 / 100 && dev.iso > f.minISO * 2
        let wrongMode = dev.exposureMode == .custom || dev.exposureMode == .locked
        if (tooDark || tooBright) && (dev.exposureMode == .continuousAutoExposure || (wrongMode && !userTap)) {
            aeStuckChecks += 1
        } else {
            aeStuckChecks = 0
        }
        guard aeStuckChecks >= 4 else { return }
        aeStuckChecks = 0
        ShotLog.write(String(format: "AE trabado (mediana %ld, 1/%.0f s, ISO %.0f, modo %ld): se reinicia",
                             median, 1 / max(dur, 1e-6), Double(dev.iso), dev.exposureMode.rawValue))
        sessionQueue.async {
            guard let dev = self.device, (try? dev.lockForConfiguration()) != nil else { return }
            defer { dev.unlockForConfiguration() }
            self.userTap = false
            self.autoPoint = nil
            let c = CGPoint(x: 0.5, y: 0.5)
            if dev.isExposurePointOfInterestSupported { dev.exposurePointOfInterest = c }
            // Pasar por un ajuste de una vez y volver a continuo destraba el AE de iOS.
            if dev.isExposureModeSupported(.autoExpose) { dev.exposureMode = .autoExpose }
            if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
            if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
        }
    }

    /// Retrato: anota la exposición del visor una vez por entrada (para medir) y, si la
    /// cámara doble está al tope con el visor oscuro ~2 s seguidos, pasa a la principal.
    private func watchPortraitLight(_ dev: AVCaptureDevice, median: Int, dur: Double, maxDur: Double) {
        guard mode == .portrait, !useFront else { portraitDarkChecks = 0; return }
        let f = dev.activeFormat
        let atLimit = dur >= maxDur * 0.9 || dev.iso >= f.maxISO * 0.9
        let usesDepth = photoOutput.isDepthDataDeliveryEnabled
        portraitChecks += 1
        if portraitChecks == 4 {
            ShotLog.write(String(format: "Retrato visor: mediana %ld · 1/%.0f s (tope 1/%.0f) · ISO %.0f (tope %.0f) · %@ · profundidad %@",
                                 median, 1 / max(dur, 1e-6), 1 / max(maxDur, 1e-6), Double(dev.iso), Double(f.maxISO),
                                 dev.localizedName, usesDepth ? "sí" : "no"))
        }
        guard !portraitLowLight, dev === dual, wide != nil else { portraitDarkChecks = 0; return }
        if median < 22 && atLimit { portraitDarkChecks += 1 } else { portraitDarkChecks = 0 }
        guard portraitDarkChecks >= 4 else { return }
        portraitDarkChecks = 0
        ShotLog.write(String(format: "Retrato: poca luz (mediana %ld, 1/%.0f s, ISO %.0f al tope con profundidad): pasa a la cámara principal sin profundidad",
                             median, 1 / max(dur, 1e-6), Double(dev.iso)))
        sessionQueue.async {
            guard self.mode == .portrait, !self.portraitLowLight, self.activeBurst == nil else { return }
            self.portraitLowLight = true
            self.applyMode(.portrait, video: self.lastVideo)
            self.publishAudio("Poca luz: Retrato con la cámara principal (el desenfoque sale de la silueta)")
        }
    }

    static func requestMicrophone(_ done: @escaping () -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { _ in done() }
    }

    private func publish(_ text: String) {
        DispatchQueue.main.async { self.status = text }
    }
}

extension CameraController: AVCaptureDepthDataOutputDelegate {
    func depthDataOutput(_ output: AVCaptureDepthDataOutput, didOutput depthData: AVDepthData,
                         timestamp: CMTime, connection: AVCaptureConnection) {
        depthHandler?(depthData)
    }
}

extension CameraController: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        if output === videoDataOutput {
            if waitingFirstFrame {
                waitingFirstFrame = false
                DispatchQueue.main.async { self.resuming = false }
            }
            if mode.pipeline == .raw && tracker.isTracking { tracker.process(sampleBuffer) }
            // En Retrato las caras se buscan igual con la AI apagada (sin recuadros ni seguimiento):
            // la exposición a contraluz se mide sobre la cara, como en Pixel.
            if (subjectAI || mode == .portrait) && mode.pipeline == .raw && !useFront { subjects.process(sampleBuffer) }
            if mode.pipeline == .raw { highlights.process(sampleBuffer); watchExposure() }
            if let h = frameHandler { h(sampleBuffer) } else { portraitPreviewHandler?(sampleBuffer) }
        } else {
            audioHandler?(sampleBuffer)
        }
    }
}

final class SinglePhotoDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    private let completion: (AVCapturePhoto?) -> Void
    private var done = false

    init(completion: @escaping (AVCapturePhoto?) -> Void) {
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        guard !done else { return }
        done = true
        completion(error == nil ? photo : nil)
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        guard !done else { return }
        done = true
        completion(nil)
    }
}

final class RecordingDelegate: NSObject, AVCaptureFileOutputRecordingDelegate {
    private let completion: (Result<URL, Error>) -> Void

    init(completion: @escaping (Result<URL, Error>) -> Void) {
        self.completion = completion
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        // Un "error" con el archivo bien terminado (p. ej. tope de duración) se acepta.
        if let error {
            let ok = (error as NSError).userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool ?? false
            if !ok {
                completion(.failure(error))
                return
            }
        }
        completion(.success(outputFileURL))
    }
}

/// Entrega los frames de uno o varios pedidos a medida que llegan.
final class BurstCaptureDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    var requestNext: ((Int) -> Void)?

    private let target: Int
    private let plan: ExposurePlan
    private let minISO: Float
    private let keepBayer: Bool
    private let onFrame: (CapturedFrame, Int) -> Void
    private let completion: (Result<Int, Error>) -> Void
    private let lock = NSLock()
    private var count = 0
    private var countAtRequestStart = 0
    private var maxPerRequest = 1
    private var finished = false
    /// Cortada por el usuario (obturador o descartar): no se piden más cuadros.
    private var stopped = false

    init(target: Int, plan: ExposurePlan, minISO: Float, keepBayer: Bool = false,
         onFrame: @escaping (CapturedFrame, Int) -> Void,
         completion: @escaping (Result<Int, Error>) -> Void) {
        self.target = max(1, target)
        self.plan = plan
        self.minISO = minISO
        self.keepBayer = keepBayer
        self.onFrame = onFrame
        self.completion = completion
    }

    func start(maxPerRequest: Int) {
        self.maxPerRequest = max(1, maxPerRequest)
        requestMore()
    }

    private func requestMore() {
        lock.lock()
        let remaining = target - count
        countAtRequestStart = count
        lock.unlock()
        requestNext?(min(maxPerRequest, remaining))
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishProcessingPhoto photo: AVCapturePhoto,
                     error: Error?) {
        if let error {
            finish(.failure(error))
            return
        }
        guard let data = photo.fileDataRepresentation() else { return }
        let exif = photo.metadata[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let iso = (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.floatValue ?? plan.iso
        let exposure = (exif?[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.doubleValue
            ?? plan.durationSeconds
        var frame = CapturedFrame(dng: data, iso: iso, exposureSeconds: exposure, analogGain: iso / minISO)
        // Zoom por superresolución: se copia el mosaico Bayer y se suelta el buffer enseguida.
        if keepBayer, let pb = photo.pixelBuffer { frame.bayer = BayerFrame.from(pb) }

        lock.lock()
        if count >= target || stopped { lock.unlock(); return }
        count += 1
        let n = count
        lock.unlock()
        onFrame(frame, n)
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        if let error {
            finish(.failure(error))
            return
        }
        lock.lock()
        let n = count
        let gotNew = n > countAtRequestStart
        let wasStopped = stopped
        lock.unlock()

        if wasStopped {
            finish(n > 0 ? .success(n) : .failure(CameraError.noFrames))
        } else if n >= target {
            finish(.success(n))
        } else if !gotNew {
            finish(n > 0 ? .success(n) : .failure(CameraError.noFrames))
        } else {
            requestMore()
        }
    }

    func fail(_ error: Error) { finish(.failure(error)) }

    /// Como el obturador de Night Sight durante la captura (ic_cancel_night): no se piden
    /// más cuadros y la toma termina cuando iOS entrega el pedido en curso.
    func stop() {
        lock.lock(); stopped = true; lock.unlock()
    }

    private func finish(_ result: Result<Int, Error>) {
        lock.lock()
        if finished { lock.unlock(); return }
        finished = true
        lock.unlock()
        completion(result)
    }
}

/// Bandera de "una sola vez" segura entre hilos.
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    /// true solo la primera vez.
    func take() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if used { return false }
        used = true
        return true
    }
}
