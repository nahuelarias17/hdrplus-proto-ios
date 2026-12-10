import CoreImage
import Metal
import Vision

struct PortraitParams {
    var maxRadius: Float
    var brighten: Float
    var faceCount: UInt32
    var minBlur: Float
    var faces: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
}

/// Posproceso de Retrato, como GCam:
/// 1. Segmentación: personas (Vision); si no hay, el sujeto principal
///    (máscara de primer plano de iOS 17) o, en iOS 16, la saliencia.
/// 2. Profundidad: la de la cámara doble si se capturó; si no, una aproximada
///    a partir de la segmentación.
/// 3. Refinado con el modelo de profundidad de GCam (rgb + profundidad +
///    confianza + segmentación), si está en el pack.
/// 4. Desenfoque según la distancia a la profundidad del sujeto, realce de caras
///    (PortraitBrighteningProcessor) y bokeh de disco en Metal.
final class PortraitProcessor {
    private let metal: MetalContext
    private let bridge: ImageBridge
    private lazy var refiner = DepthRefiner()

    init(metal: MetalContext, ciContext: CIContext) {
        self.metal = metal
        bridge = ImageBridge(ciContext: ciContext)
    }

    struct Result {
        var faces = 0
        var subject = "—"
        var refined = false
        var hardwareDepth = false
        var appleMatte = false
        var extra = ""
    }

    func process(source: MTLTexture, destination: MTLTexture, tuning: Tuning,
                 depth: CIImage?, matte appleMatte: CIImage? = nil) throws -> Result {
        var result = Result()
        guard let image = bridge.ciImage(source) else { throw PipelineError.output }

        // 1. Segmentación y caras.
        let seg = VNGeneratePersonSegmentationRequest()
        seg.qualityLevel = .accurate
        seg.outputPixelFormat = kCVPixelFormatType_OneComponent8
        let faceReq = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(ciImage: image, options: [:])
        try handler.perform([seg, faceReq])

        var faces: [SIMD4<Float>] = []
        for f in (faceReq.results ?? []).prefix(4) {
            let b = f.boundingBox
            faces.append(SIMD4(Float(b.midX), Float(b.midY), Float(b.width / 2), Float(b.height / 2)))
        }
        result.faces = faces.count

        var mask: CIImage?
        // Sin persona ni mascota y sin profundidad real no hay cómo saber qué es el sujeto:
        // la máscara de objetos de Apple agarraba pedazos (medio árbol nítido, medio no).
        // Ahí no se desenfoca nada (mejor nítida que con un recorte falso).
        var noBlur = false
        // Matte fino (borde y pelo): el de Apple si vino con la toma de profundidad;
        // si no, la máscara de Vision. Sin gestión de color: son valores 0…1.
        var fineMatte: CIImage?
        // La imagen llega acostada (sensor apaisado): a veces Vision no ve a la persona así.
        // Si no la encuentra, se prueba girada 90° y la máscara se vuelve a girar.
        // Foto horizontal o vertical, el sensor la entrega en una sola orientación: se prueban
        // las otras tres (giro y su inverso para volver la máscara).
        var personPB: CVPixelBuffer? = nil
        if let pb0 = seg.results?.first?.pixelBuffer, coverage(pb0) > 0.01 { personPB = pb0 }
        var undo: CGImagePropertyOrientation?
        if personPB == nil {
            for (turn, back) in [(CGImagePropertyOrientation.right, CGImagePropertyOrientation.left),
                                 (.left, .right), (.down, .down)] {
                let seg2 = VNGeneratePersonSegmentationRequest()
                seg2.qualityLevel = .accurate
                seg2.outputPixelFormat = kCVPixelFormatType_OneComponent8
                try? VNImageRequestHandler(ciImage: image.oriented(turn), options: [:]).perform([seg2])
                if let pb2 = seg2.results?.first?.pixelBuffer, coverage(pb2) > 0.01 { personPB = pb2; undo = back; break }
            }
        }
        let personTurned = undo != nil
        if let pb = personPB {
            let m0 = CIImage(cvPixelBuffer: pb), f0 = CIImage(cvPixelBuffer: pb, options: [.colorSpace: NSNull()])
            mask = undo.map { m0.oriented($0) } ?? m0
            fineMatte = undo.map { f0.oriented($0) } ?? f0
            if personTurned { result.extra = "persona (girada)" }
            result.subject = "persona"
            if let appleMatte, !personTurned {
                fineMatte = appleMatte
                result.appleMatte = true
            }
        } else if #available(iOS 17.0, *) {
            let fg = VNGenerateForegroundInstanceMaskRequest()
            let animals = VNRecognizeAnimalsRequest()
            try? handler.perform([fg, animals])
            // Con un perro o gato, solo esa instancia (no el pie ni lo que haya alrededor).
            let boxes = SubjectMask.animalBoxes(animals)
            if let obs = fg.results?.first,
               case let pick = boxes.isEmpty ? obs.allInstances : SubjectMask.instances(obs, boxes: boxes, point: nil),
               !pick.isEmpty,
               let pb = try? obs.generateScaledMaskForImage(forInstances: pick, from: handler) {
                mask = CIImage(cvPixelBuffer: pb)
                // Objetos: la máscara de "levantar sujeto" de Apple es de resolución
                // completa y con buen borde; se usa como matte fino igual que la de
                // una persona (antes el recorte salía de la profundidad gruesa y
                // comía o agregaba pedazos).
                fineMatte = CIImage(cvPixelBuffer: pb, options: [.colorSpace: NSNull()])
                result.subject = "sujeto"
                if boxes.isEmpty && depth == nil && tuning.portraitNoSubjectNoBlur { noBlur = true }
            }
        }
        if mask == nil {
            if depth == nil && tuning.portraitNoSubjectNoBlur { noBlur = true }
            let sal = VNGenerateAttentionBasedSaliencyImageRequest()
            try? handler.perform([sal])
            if let pb = sal.results?.first?.pixelBuffer {
                mask = CIImage(cvPixelBuffer: pb).applyingGaussianBlur(sigma: 2)
                result.subject = "saliencia"
            }
        }

        // 2-3. Profundidad (apaisada, como la usa el modelo de GCam).
        let W = DepthRefiner.width, H = DepthRefiner.height
        let rot: CGImagePropertyOrientation = .right
        let segArr = mask.flatMap { bridge.gray(fit($0, to: image), width: W, height: H, orientation: rot) }
            ?? [Float](repeating: 0.5, count: W * H)
        var depthArr: [Float]
        var conf: [Float]
        if let depth, let d = bridge.gray(fit(depth, to: image), width: W, height: H, orientation: rot) {
            depthArr = d
            conf = d.map { $0 > 0.001 ? 1 : 0 }
            result.hardwareDepth = true
        } else if tuning.portraitAIDepth, let mono = MonoDepth.shared.disparity(for: image),
                  let m = bridge.gray(fit(mono, to: image), width: W, height: H, orientation: rot) {
            // Sin cámara doble (ultra gran angular, tele, 2×): profundidad estimada con AI,
            // como el Retrato de Pixel con una cámara. El sujeto queda en un solo plano (su
            // mediana) y el fondo se desenfoca más cuanto más lejos está, no parejo.
            let inside = zip(m, segArr).filter { $0.1 > 0.5 }.map { $0.0 }.sorted()
            let subject = inside.isEmpty ? Float(0.85) : inside[inside.count / 2]
            // Mapa suavizado (sin saltos de desenfoque entre zonas vecinas del fondo, que
            // dejaban sombras nítidas recortadas como manchas negras) y el fondo siempre
            // algo por detrás del sujeto, para que nunca quede nítido pegado al recorte.
            let ms = Self.boxBlur(m, width: W, height: H, radius: max(W / 40, 2))
            let bgMax = max(subject - 0.15, 0)
            depthArr = (0..<(W * H)).map { i in max(min(ms[i], bgMax), segArr[i] * subject) }
            conf = [Float](repeating: 0.6, count: W * H)
            result.extra = "profundidad AI"
        } else {
            // Sin cámara doble: sujeto cerca (1) y fondo lejos (0.15), con transición suave.
            depthArr = segArr.map { 0.15 + 0.85 * $0 }
            conf = [Float](repeating: 0.3, count: W * H)
        }
        if let refiner, let rgb = bridge.rgb(image, width: W, height: H, orientation: rot),
           let r = refiner.refine(rgb: rgb, depth: depthArr, confidence: conf, segmentation: segArr) {
            depthArr = r
            result.refined = true
        }

        // Radios de desenfoque como el Retrato de Google con una cámara
        // (CreatePortraitModeBlurRadiusLutMonocular, MAPA §5.20.1): disparidad u8,
        // foco y profundidad de campo del sujeto, tabla de 256 radios.
        let lut = GooglePortraitLut.build(disparity: depthArr, confidence: conf, mask: segArr, width: W, height: H)
        result.extra = [result.extra, String(format: "foco %.1f, nítido %.1f…%.1f", lut.inFocus, lut.lo, lut.hi)]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        // Cantidad de desenfoque (0…1) = |radio| / tope.
        var amount: [Float] = depthArr.map { d in
            abs(lut.radii[Int(min(max((d * 255).rounded(), 0), 255))]) / GooglePortraitLut.maxBlur
        }
        if noBlur {
            amount = [Float](repeating: 0, count: amount.count)
            result.extra = [result.extra, "sin sujeto claro: sin desenfoque"].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        guard let amountImg = bridge.ciImage(map: amount, width: W, height: H, orientation: rot, colorManaged: false) else {
            throw PipelineError.output
        }
        let amountTex = try bridge.texture(from: amountImg, width: max(source.width / 8, 1),
                                           height: max(source.height / 8, 1), metal: metal)

        // Qué queda nítido. Con una persona manda el matte fino: la profundidad de la
        // cámara es gruesa y "engorda" lo que está al lado (sillas, paredes), así que
        // solo decide cuánto se desenfoca el fondo, no qué se salva.
        let matteTex: MTLTexture
        if let fineMatte {
            matteTex = try bridge.texture(from: fit(fineMatte, to: image), width: max(source.width / 2, 1),
                                          height: max(source.height / 2, 1), metal: metal)
        } else {
            let keep: [Float] = (0..<(W * H)).map { i in max(1 - amount[i], min(segArr[i] * 1.2, 1) * 0.85) }
            guard let keepImg = bridge.ciImage(map: keep, width: W, height: H, orientation: rot, colorManaged: false) else {
                throw PipelineError.output
            }
            matteTex = try bridge.texture(from: keepImg, width: max(source.width / 4, 1),
                                          height: max(source.height / 4, 1), metal: metal)
        }

        while faces.count < 4 { faces.append(.zero) }
        let coverage = Float(segArr.lazy.filter { $0 > 0.5 }.count) / Float(max(segArr.count, 1))
        var p = PortraitParams(maxRadius: tuning.portraitBlurRadius(coverage: coverage) * Float(source.width),
                               brighten: tuning.portraitBrighten,
                               faceCount: UInt32(result.faces),
                               minBlur: fineMatte != nil ? tuning.portraitMinBlur : 0,
                               faces: (faces[0], faces[1], faces[2], faces[3]))
        guard let cb = metal.queue.makeCommandBuffer(),
              let enc = cb.makeComputeCommandEncoder() else { throw PipelineError.allocation("command buffer") }
        enc.setTexture(source, index: 0)
        enc.setTexture(matteTex, index: 1)
        enc.setTexture(amountTex, index: 2)
        enc.setTexture(destination, index: 3)
        enc.setBytes(&p, length: MemoryLayout<PortraitParams>.stride, index: 0)
        metal.dispatch(enc, "portrait_finish", width: destination.width, height: destination.height)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        return result
    }

    /// Desenfoque de caja separable (dos pasadas) de un mapa w×h.
    static func boxBlur(_ a: [Float], width w: Int, height h: Int, radius r: Int) -> [Float] {
        var tmp = [Float](repeating: 0, count: w * h)
        var out = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                var sum: Float = 0
                var n: Float = 0
                for k in max(0, x - r)...min(w - 1, x + r) { sum += a[y * w + k]; n += 1 }
                tmp[y * w + x] = sum / n
            }
        }
        for y in 0..<h {
            for x in 0..<w {
                var sum: Float = 0
                var n: Float = 0
                for k in max(0, y - r)...min(h - 1, y + r) { sum += tmp[k * w + x]; n += 1 }
                out[y * w + x] = sum / n
            }
        }
        return out
    }

    /// Lleva una máscara o mapa al mismo extent que la imagen (escala y origen).
    private func fit(_ m: CIImage, to image: CIImage) -> CIImage {
        let e = m.extent, t = image.extent
        return m.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            .transformed(by: CGAffineTransform(scaleX: t.width / e.width, y: t.height / e.height))
            .transformed(by: CGAffineTransform(translationX: t.minX, y: t.minY))
    }

    /// Fracción de la máscara que es persona (> 50 %).
    private func coverage(_ pb: CVPixelBuffer) -> Float {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return 0 }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let rowBytes = CVPixelBufferGetBytesPerRow(pb)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        var count = 0
        for y in stride(from: 0, to: h, by: 2) {
            for x in stride(from: 0, to: w, by: 2) where ptr[y * rowBytes + x] > 127 {
                count += 1
            }
        }
        return Float(count) / Float(max((w / 2) * (h / 2), 1))
    }
}
