import AVFoundation
import ImageIO

struct CapturedFrame {
    /// DNG tal como lo entrega AVFoundation (RAW Bayer, sin procesar).
    let dng: Data
    let iso: Float
    let exposureSeconds: Double
    /// ISO / ISO base del formato.
    let analogGain: Float
}

enum CameraError: LocalizedError {
    case notReady
    case noFrames
    case recording(String)

    var errorDescription: String? {
        switch self {
        case .notReady: return "La cámara no está lista o no ofrece RAW."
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

    private let photoOutput = AVCapturePhotoOutput()
    private let movieOutput = AVCaptureMovieFileOutput()
    private let sessionQueue = DispatchQueue(label: "hdrplus.camera.session")
    private var device: AVCaptureDevice?
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private var rawFormat: OSType = 0
    private var activeBurst: BurstCaptureDelegate?
    private var recordingDelegate: RecordingDelegate?
    private(set) var mode: CaptureMode = .photo

    func start(mode: CaptureMode, video: VideoSettings) {
        AVCaptureDevice.requestAccess(for: .video) { granted in
            guard granted else {
                self.publish("Sin permiso de cámara")
                return
            }
            self.sessionQueue.async {
                self.setupInput()
                self.applyMode(mode, video: video)
                if !self.session.isRunning { self.session.startRunning() }
            }
        }
    }

    private func setupInput() {
        guard videoInput == nil else { return }
        guard let dev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: dev) else {
            publish("No se pudo abrir la cámara")
            return
        }
        session.beginConfiguration()
        if session.canAddInput(input) { session.addInput(input) }
        session.commitConfiguration()
        device = dev
        videoInput = input
    }

    /// Cambia de modo reconfigurando la sesión: los modos de foto usan el preset
    /// `.photo` con salida RAW; el video elige un formato por resolución, fps y
    /// estabilización, y suma micrófono y salida de película.
    func setMode(_ mode: CaptureMode, video: VideoSettings) {
        sessionQueue.async { self.applyMode(mode, video: video) }
    }

    private func applyMode(_ newMode: CaptureMode, video: VideoSettings) {
        guard let dev = device else { return }
        mode = newMode
        DispatchQueue.main.async { self.isReady = false }
        if newMode == .video {
            configureVideo(dev, video)
        } else {
            configurePhoto(dev)
        }
    }

    private func configurePhoto(_ dev: AVCaptureDevice) {
        session.beginConfiguration()
        if session.outputs.contains(movieOutput) { session.removeOutput(movieOutput) }
        if let a = audioInput { session.removeInput(a); audioInput = nil }
        if !session.outputs.contains(photoOutput), session.canAddOutput(photoOutput) {
            session.addOutput(photoOutput)
        }
        if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
        photoOutput.maxPhotoQualityPrioritization = .quality
        if photoOutput.isAppleProRAWSupported {
            // Queremos el Bayer crudo, no ProRAW (que ya viene fusionado por Apple).
            photoOutput.isAppleProRAWEnabled = false
        }
        session.commitConfiguration()
        setZoom(dev, 1)

        let bayer = photoOutput.availableRawPhotoPixelFormatTypes.filter {
            !AVCapturePhotoOutput.isAppleProRAWPixelFormat($0)
        }
        guard let format = bayer.first else {
            publish("Este iPhone no ofrece RAW Bayer en esta cámara")
            return
        }
        rawFormat = format
        let maxExp = CMTimeGetSeconds(dev.activeFormat.maxExposureDuration)
        DispatchQueue.main.async {
            self.isReady = true
            self.status = String(format: "RAW listo · exposición máx. %.2f s", maxExp)
        }
    }

    private func configureVideo(_ dev: AVCaptureDevice, _ vs: VideoSettings) {
        session.beginConfiguration()
        if session.outputs.contains(photoOutput) { session.removeOutput(photoOutput) }
        if audioInput == nil, AVCaptureDevice.authorizationStatus(for: .audio) != .denied,
           let mic = AVCaptureDevice.default(for: .audio),
           let a = try? AVCaptureDeviceInput(device: mic), session.canAddInput(a) {
            session.addInput(a)
            audioInput = a
        }
        if !session.outputs.contains(movieOutput), session.canAddOutput(movieOutput) {
            session.addOutput(movieOutput)
        }
        session.sessionPreset = .inputPriority

        let format = pickVideoFormat(dev, vs)
        var chosenStab: AVCaptureVideoStabilizationMode = .off
        do {
            try dev.lockForConfiguration()
            if let format { dev.activeFormat = format }
            let fps = Int32(vs.fps)
            if dev.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.maxFrameRate >= Double(fps) }) {
                dev.activeVideoMinFrameDuration = CMTime(value: 1, timescale: fps)
                dev.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: fps)
            }
            dev.unlockForConfiguration()
        } catch {
            publish("No se pudo configurar el formato de video")
        }

        if let c = movieOutput.connection(with: .video) {
            chosenStab = vs.stabilization.candidates.first { dev.activeFormat.isVideoStabilizationModeSupported($0) } ?? .off
            if c.isVideoStabilizationSupported { c.preferredVideoStabilizationMode = chosenStab }
            if #available(iOS 17.0, *) {
                if c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
            } else if c.isVideoOrientationSupported {
                c.videoOrientation = .portrait
            }
            if vs.hevc, movieOutput.availableVideoCodecTypes.contains(.hevc) {
                movieOutput.setOutputSettings([AVVideoCodecKey: AVVideoCodecType.hevc], for: c)
            }
        }
        session.commitConfiguration()
        setZoom(dev, vs.stabilization.zoom)

        let d = CMVideoFormatDescriptionGetDimensions(dev.activeFormat.formatDescription)
        let stabName = Self.name(of: chosenStab)
        DispatchQueue.main.async {
            self.isReady = true
            self.status = "Video \(d.width)x\(d.height) · \(vs.fps) fps · estab. \(stabName)"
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

    static func name(of m: AVCaptureVideoStabilizationMode) -> String {
        switch m {
        case .off: return "apagada"
        case .standard: return "estándar"
        case .cinematic: return "cinemática"
        case .cinematicExtended: return "cinemática extendida"
        case .auto: return "auto"
        default: return "mejorada"
        }
    }

    // MARK: - Ráfagas RAW

    /// Plan de exposición con el AE actual del visor.
    func plan(tuning: Tuning, kind: ShotKind) -> ExposurePlan? {
        guard let dev = device else { return nil }
        return ExposurePlanner.plan(device: dev, tuning: tuning, kind: kind,
                                    astroSeconds: tuning.astroDuration.rawValue)
    }

    /// Captura `plan.frameCount` frames RAW iguales y entrega cada uno apenas llega
    /// (no se guardan todos: astro puede tener cientos). iOS limita la cantidad por
    /// pedido (`maxBracketedCapturePhotoCount`), así que se encadenan pedidos.
    func captureBurst(plan: ExposurePlan,
                      onFrame: @escaping @Sendable (CapturedFrame, Int) -> Void,
                      completion: @escaping @Sendable (Result<Int, Error>) -> Void) {
        sessionQueue.async {
            guard let dev = self.device, self.mode.isPhoto, self.rawFormat != 0, self.activeBurst == nil else {
                completion(.failure(CameraError.notReady))
                return
            }
            let burst = BurstCaptureDelegate(target: plan.frameCount, plan: plan,
                                             minISO: dev.activeFormat.minISO,
                                             onFrame: onFrame) { [weak self] result in
                self?.sessionQueue.async { self?.activeBurst = nil }
                completion(result)
            }
            burst.requestNext = { [weak self, weak burst] count in
                guard let self, let burst else { return }
                self.issueBracket(count: count, plan: plan, delegate: burst)
            }
            self.activeBurst = burst
            burst.start(maxPerRequest: self.photoOutput.maxBracketedCapturePhotoCount)
        }
    }

    private func issueBracket(count: Int, plan: ExposurePlan, delegate: BurstCaptureDelegate) {
        sessionQueue.async {
            let items = (0..<count).map { _ in
                AVCaptureManualExposureBracketedStillImageSettings.manualExposureSettings(
                    exposureDuration: plan.duration, iso: plan.iso)
            }
            let settings = AVCapturePhotoBracketSettings(rawPixelFormatType: self.rawFormat,
                                                         processedFormat: nil,
                                                         bracketedSettings: items)
            settings.isLensStabilizationEnabled = self.photoOutput.isLensStabilizationDuringBracketedCaptureSupported
            self.photoOutput.capturePhoto(with: settings, delegate: delegate)
        }
    }

    // MARK: - Video

    func toggleRecording(completion: @escaping @Sendable (Result<URL, Error>) -> Void) {
        sessionQueue.async {
            if self.movieOutput.isRecording {
                self.movieOutput.stopRecording()
                return
            }
            guard self.mode == .video, self.session.outputs.contains(self.movieOutput) else {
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

    static func requestMicrophone(_ done: @escaping () -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { _ in done() }
    }

    private func publish(_ text: String) {
        DispatchQueue.main.async { self.status = text }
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

/// Entrega los frames de uno o varios pedidos de bracketing a medida que llegan.
final class BurstCaptureDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    var requestNext: ((Int) -> Void)?

    private let target: Int
    private let plan: ExposurePlan
    private let minISO: Float
    private let onFrame: (CapturedFrame, Int) -> Void
    private let completion: (Result<Int, Error>) -> Void
    private let lock = NSLock()
    private var count = 0
    private var countAtRequestStart = 0
    private var maxPerRequest = 1
    private var finished = false

    init(target: Int, plan: ExposurePlan, minISO: Float,
         onFrame: @escaping (CapturedFrame, Int) -> Void,
         completion: @escaping (Result<Int, Error>) -> Void) {
        self.target = max(1, target)
        self.plan = plan
        self.minISO = minISO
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
        guard photo.isRawPhoto, let data = photo.fileDataRepresentation() else { return }
        let exif = photo.metadata[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let iso = (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.floatValue ?? plan.iso
        let exposure = (exif?[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.doubleValue
            ?? plan.durationSeconds
        let frame = CapturedFrame(dng: data, iso: iso, exposureSeconds: exposure, analogGain: iso / minISO)

        lock.lock()
        if count >= target { lock.unlock(); return }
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
        lock.unlock()

        if n >= target {
            finish(.success(n))
        } else if !gotNew {
            // El pedido no devolvió nada: cortar con lo que haya para no quedar en bucle.
            finish(n > 0 ? .success(n) : .failure(CameraError.noFrames))
        } else {
            requestMore()
        }
    }

    private func finish(_ result: Result<Int, Error>) {
        lock.lock()
        if finished { lock.unlock(); return }
        finished = true
        lock.unlock()
        completion(result)
    }
}
