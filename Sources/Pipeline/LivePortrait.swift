import AVFoundation
import CoreImage
import Vision

/// Vista previa de Retrato en vivo: el visor muestra el desenfoque con el valor
/// actual del control, como la cámara del iPhone. Usa la segmentación de
/// personas de Vision y, si no hay persona, la máscara de "levantar sujeto"
/// (objetos). Es una aproximación rápida (desenfoque gaussiano con máscara); la
/// foto final usa el bokeh completo de PortraitProcessor.
final class LivePortrait {
    let sink = DollyPreviewSink()

    private let ci = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: NSNull()])
    private let visionQueue = DispatchQueue(label: "liveportrait.vision", qos: .userInitiated)
    private let lock = NSLock()
    private var mask: CIImage?           // 1 = sujeto, en coordenadas del cuadro
    private var maskCoverage: Float = 0
    private var tuning = Tuning()
    private var busy = false
    private var blur: Float = 0.012
    private var minBlur: Float = 0.6
    private var zoom: CGFloat = 1
    private var pool: CVPixelBufferPool?
    private var poolSize = CGSize.zero
    private var lastObjectMask = Date.distantPast
    /// Punto tocado en el cuadro vertical (0…1, origen arriba a la izquierda).
    private var tap: CGPoint?
    /// Lecturas seguidas sin sujeto: a las 2 se saca el desenfoque.
    private var misses = 0

    private enum MaskResult { case mask(CIImage, Float), none, skip }

    /// Tocar un objeto lo elige como sujeto del desenfoque (nil = automático).
    func setTap(_ p: CGPoint?) {
        lock.lock(); tap = p; lastObjectMask = .distantPast; lock.unlock()
    }

    private var frozen = false

    /// Durante la captura el visor queda en el último cuadro desenfocado: la foto de
    /// profundidad y la ráfaga cambian la exposición y traban los cuadros, y se veía
    /// alternar con la imagen de la cámara de abajo.
    func freeze(_ on: Bool) {
        lock.lock(); frozen = on; lock.unlock()
    }

    func update(blur: Float, minBlur: Float) {
        lock.lock(); self.blur = blur; self.minBlur = minBlur; lock.unlock()
    }

    func update(tuning t: Tuning) {
        lock.lock(); tuning = t; blur = t.portraitBlur; minBlur = t.portraitMinBlur; lock.unlock()
    }

    /// Zoom digital del visor: se recorta acá, a resolución completa del sensor,
    /// en vez de agrandar la vista (que se veía pixelada a 5×).
    func update(zoom: CGFloat) {
        lock.lock(); self.zoom = max(zoom, 1); lock.unlock()
    }

    func clear() {
        lock.lock(); mask = nil; tap = nil; misses = 0; lock.unlock()
        sink.clear()
    }

    /// Cola de video.
    func handle(_ sample: CMSampleBuffer) {
        // Solo cuadros derechos: al entrar a Retrato todavía pueden llegar cuadros
        // acostados del modo anterior y quedaban pintados encima del visor.
        guard let pb = CMSampleBufferGetImageBuffer(sample),
              CVPixelBufferGetHeight(pb) >= CVPixelBufferGetWidth(pb) else { return }
        lock.lock()
        if frozen { lock.unlock(); return }
        let launch = !busy
        if launch { busy = true }
        let m = mask, mb = minBlur, z = zoom
        let r = tuning.portraitBlurRadius(coverage: maskCoverage)
        lock.unlock()
        if launch {
            visionQueue.async { [self] in
                let result = computeMask(pb)
                lock.lock()
                switch result {
                case .mask(let m, let c): mask = m; maskCoverage = c; misses = 0
                case .none:
                    // Sin sujeto no se desenfoca nada (antes quedaba la última máscara
                    // o se recortaba cualquier objeto y el visor se veía borroso al azar).
                    misses += 1
                    if misses >= 2 { mask = nil }
                case .skip: break
                }
                busy = false
                lock.unlock()
            }
        }

        // Recorte del zoom sobre el cuadro completo y salida de ~1200 px de ancho:
        // el visor no necesita más y así va fluido.
        let full = CIImage(cvPixelBuffer: pb)
        let fe = full.extent
        let crop = CGRect(x: fe.midX - fe.width / z / 2, y: fe.midY - fe.height / z / 2,
                          width: fe.width / z, height: fe.height / z)
        let s = min(1200 / crop.width, 1)
        let toOut = CGAffineTransform(translationX: -crop.minX, y: -crop.minY).concatenating(CGAffineTransform(scaleX: s, y: s))
        let img = full.cropped(to: crop).transformed(by: toOut)
        let size = CGSize(width: (crop.width * s).rounded(.down), height: (crop.height * s).rounded(.down))
        var output = img
        if let m {
            let e = m.extent
            let fitted = m.transformed(by: CGAffineTransform(scaleX: fe.width / e.width, y: fe.height / e.height))
                .cropped(to: crop).transformed(by: toOut)
            // Cantidad de desenfoque: el fondo entero (1) y el sujeto nada; con un
            // piso para que el borde no quede duro.
            let bg = fitted.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: -1, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: -1, y: 0, z: 0, w: 0),
                "inputBVector": CIVector(x: -1, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: 1, y: 1, z: 1, w: 0),
            ]).applyingGaussianBlur(sigma: 2).cropped(to: img.extent)
            let radius = CGFloat(r) * size.width * (0.5 + 0.5 * CGFloat(max(mb, 0.3)))
            output = img.clampedToExtent()
                .applyingFilter("CIMaskedVariableBlur", parameters: ["inputMask": bg, "inputRadius": radius])
                .cropped(to: img.extent)
        }
        guard let out = buffer(size) else { return }
        ci.render(output, to: out, bounds: CGRect(origin: .zero, size: size), colorSpace: nil)
        sink.show(out, at: CMSampleBufferGetPresentationTimeStamp(sample))
    }

    private func computeMask(_ pb: CVPixelBuffer) -> MaskResult {
        let handler = VNImageRequestHandler(cvPixelBuffer: pb, options: [:])
        lock.lock(); let tapped = tap; lock.unlock()
        if tapped == nil {
            let seg = VNGeneratePersonSegmentationRequest()
            seg.qualityLevel = .balanced
            seg.outputPixelFormat = kCVPixelFormatType_OneComponent8
            try? handler.perform([seg])
            if let m = seg.results?.first?.pixelBuffer {
                let c = coverage(m)
                if c > 0.01 { return .mask(CIImage(cvPixelBuffer: m, options: [.colorSpace: NSNull()]), c) }
            }
        }
        // Mascotas u objeto tocado: la máscara de sujeto es más pesada; unas 4 veces por segundo.
        guard #available(iOS 17.0, *) else { return .none }
        guard Date().timeIntervalSince(lastObjectMask) > 0.25 else { return .skip }
        lastObjectMask = Date()
        let animals = VNRecognizeAnimalsRequest()
        try? handler.perform([animals])
        let boxes = tapped == nil ? SubjectMask.animalBoxes(animals) : []
        guard !boxes.isEmpty || tapped != nil else { return .none }
        let fg = VNGenerateForegroundInstanceMaskRequest()
        try? handler.perform([fg])
        guard let obs = fg.results?.first else { return .none }
        let pick = SubjectMask.instances(obs, boxes: boxes, point: tapped)
        if pick.isEmpty, tapped != nil {
            // Se tocó el vacío (piso, pared): vuelve a automático.
            lock.lock(); tap = nil; lastObjectMask = .distantPast; lock.unlock()
            return .skip
        }
        if !pick.isEmpty, let m = try? obs.generateScaledMaskForImage(forInstances: pick, from: handler) {
            // Máscara en float: cobertura aproximada por la caja del sujeto.
            let ci = CIImage(cvPixelBuffer: m, options: [.colorSpace: NSNull()])
            let avg = ci.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: ci.extent)])
            var px = [Float](repeating: 0, count: 4)
            self.ci.render(avg, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                           format: .RGBAf, colorSpace: nil)
            return .mask(ci, px[0])
        }
        return .none
    }

    private func buffer(_ size: CGSize) -> CVPixelBuffer? {
        if pool == nil || poolSize != size {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Int(size.width),
                kCVPixelBufferHeightKey as String: Int(size.height),
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            ]
            pool = nil
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
            poolSize = size
        }
        guard let pool else { return nil }
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        return pb
    }

    private func coverage(_ pb: CVPixelBuffer) -> Float {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return 0 }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let row = CVPixelBufferGetBytesPerRow(pb)
        let p = base.assumingMemoryBound(to: UInt8.self)
        var n = 0
        for y in stride(from: 0, to: h, by: 4) {
            for x in stride(from: 0, to: w, by: 4) where p[y * row + x] > 127 { n += 1 }
        }
        return Float(n) / Float(max((w / 4) * (h / 4), 1))
    }
}
