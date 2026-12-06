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

struct CapturedBurst {
    let frames: [CapturedFrame]
    let plan: ExposurePlan
}

enum CameraError: LocalizedError {
    case notReady
    case noFrames

    var errorDescription: String? {
        switch self {
        case .notReady: return "La cámara no está lista o no ofrece RAW."
        case .noFrames: return "La ráfaga no devolvió frames."
        }
    }
}

final class CameraController: NSObject, ObservableObject {
    let session = AVCaptureSession()

    @Published var status = "Iniciando cámara…"
    @Published var isReady = false

    private let photoOutput = AVCapturePhotoOutput()
    private let sessionQueue = DispatchQueue(label: "hdrplus.camera.session")
    private var device: AVCaptureDevice?
    private var rawFormat: OSType = 0
    private var activeBurst: BurstCaptureDelegate?

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { granted in
            guard granted else {
                self.publish("Sin permiso de cámara")
                return
            }
            self.sessionQueue.async { self.configure() }
        }
    }

    private func configure() {
        session.beginConfiguration()
        session.sessionPreset = .photo
        guard let dev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: dev),
              session.canAddInput(input),
              session.canAddOutput(photoOutput) else {
            session.commitConfiguration()
            publish("No se pudo configurar la cámara")
            return
        }
        session.addInput(input)
        session.addOutput(photoOutput)
        photoOutput.maxPhotoQualityPrioritization = .quality
        if photoOutput.isAppleProRAWSupported {
            // Queremos el Bayer crudo, no ProRAW (que ya viene fusionado por Apple).
            photoOutput.isAppleProRAWEnabled = false
        }
        session.commitConfiguration()
        device = dev

        let bayer = photoOutput.availableRawPhotoPixelFormatTypes.filter {
            !AVCapturePhotoOutput.isAppleProRAWPixelFormat($0)
        }
        session.startRunning()
        guard let format = bayer.first else {
            publish("Este iPhone no ofrece RAW Bayer en esta cámara")
            return
        }
        rawFormat = format
        DispatchQueue.main.async {
            self.isReady = true
            self.status = "Listo · bracketing máx. \(self.photoOutput.maxBracketedCapturePhotoCount) por pedido"
        }
    }

    /// Captura `tuning.burstCount` frames RAW con la misma exposición corta.
    /// iOS limita la cantidad por pedido (`maxBracketedCapturePhotoCount`), así que
    /// se encadenan varios pedidos hasta completar la ráfaga.
    func captureBurst(tuning: Tuning,
                      progress: @escaping @Sendable (Int, Int) -> Void,
                      completion: @escaping @Sendable (Result<CapturedBurst, Error>) -> Void) {
        sessionQueue.async {
            guard let dev = self.device, self.rawFormat != 0, self.activeBurst == nil else {
                completion(.failure(CameraError.notReady))
                return
            }
            let plan = ExposurePlanner.plan(device: dev, tuning: tuning)
            let burst = BurstCaptureDelegate(target: tuning.burstCount,
                                             plan: plan,
                                             minISO: dev.activeFormat.minISO,
                                             progress: progress) { [weak self] result in
                self?.sessionQueue.async { self?.activeBurst = nil }
                completion(result.map { CapturedBurst(frames: $0, plan: plan) })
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

    private func publish(_ text: String) {
        DispatchQueue.main.async { self.status = text }
    }
}

/// Junta los frames de uno o varios pedidos de bracketing.
final class BurstCaptureDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    var requestNext: ((Int) -> Void)?

    private let target: Int
    private let plan: ExposurePlan
    private let minISO: Float
    private let progress: (Int, Int) -> Void
    private let completion: (Result<[CapturedFrame], Error>) -> Void
    private let lock = NSLock()
    private var frames: [CapturedFrame] = []
    private var framesAtRequestStart = 0
    private var maxPerRequest = 1
    private var finished = false

    init(target: Int, plan: ExposurePlan, minISO: Float,
         progress: @escaping (Int, Int) -> Void,
         completion: @escaping (Result<[CapturedFrame], Error>) -> Void) {
        self.target = max(1, target)
        self.plan = plan
        self.minISO = minISO
        self.progress = progress
        self.completion = completion
    }

    func start(maxPerRequest: Int) {
        self.maxPerRequest = max(1, maxPerRequest)
        requestMore()
    }

    private func requestMore() {
        lock.lock()
        let remaining = target - frames.count
        framesAtRequestStart = frames.count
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
            ?? CMTimeGetSeconds(plan.duration)
        let frame = CapturedFrame(dng: data, iso: iso, exposureSeconds: exposure, analogGain: iso / minISO)

        lock.lock()
        frames.append(frame)
        let count = frames.count
        lock.unlock()
        DispatchQueue.main.async { self.progress(min(count, self.target), self.target) }
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        if let error {
            finish(.failure(error))
            return
        }
        lock.lock()
        let count = frames.count
        let gotNew = count > framesAtRequestStart
        lock.unlock()

        if count >= target {
            finish(.success(Array(frames.prefix(target))))
        } else if !gotNew {
            // El pedido no devolvió nada: cortar con lo que haya para no quedar en bucle.
            finish(count > 0 ? .success(frames) : .failure(CameraError.noFrames))
        } else {
            requestMore()
        }
    }

    private func finish(_ result: Result<[CapturedFrame], Error>) {
        lock.lock()
        if finished { lock.unlock(); return }
        finished = true
        lock.unlock()
        completion(result)
    }
}
