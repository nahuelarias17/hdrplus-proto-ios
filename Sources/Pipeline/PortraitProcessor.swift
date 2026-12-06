import CoreImage
import Metal
import Vision

struct PortraitParams {
    var maxRadius: Float
    var brighten: Float
    var faceCount: UInt32
    var pad: UInt32 = 0
    var faces: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
}

/// Posproceso de Retrato: segmentación de personas (Vision) en lugar de la
/// máscara/profundidad de GCam, realce de caras (PortraitBrighteningProcessor)
/// y bokeh de disco en Metal.
///
/// Coordenadas: la imagen pasa por Core Image en ambos sentidos, así que la fila 0
/// de las texturas coincide con el origen abajo-izquierda de Vision; las cajas de
/// caras se usan tal cual, sin invertir Y.
final class PortraitProcessor {
    private let metal: MetalContext
    private let ciContext: CIContext

    init(metal: MetalContext, ciContext: CIContext) {
        self.metal = metal
        self.ciContext = ciContext
    }

    struct Result {
        var faces = 0
        var personFound = false
    }

    func process(source: MTLTexture, destination: MTLTexture, tuning: Tuning) throws -> Result {
        var result = Result()
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let image = CIImage(mtlTexture: source, options: [.colorSpace: srgb]) else {
            throw PipelineError.output
        }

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
        while faces.count < 4 { faces.append(.zero) }

        // Máscara a 1/4 de resolución (se muestrea con filtro lineal en el shader).
        let mw = max(source.width / 4, 1), mh = max(source.height / 4, 1)
        let maskTex = try metal.makeTexture(.rgba16Float, width: mw, height: mh)
        var blur = tuning.portraitBlur * Float(source.width)
        if let pb = seg.results?.first?.pixelBuffer, maskCoverage(pb) > 0.01 {
            result.personFound = true
            let m = CIImage(cvPixelBuffer: pb)
            let scaled = m.transformed(by: CGAffineTransform(scaleX: CGFloat(mw) / m.extent.width,
                                                             y: CGFloat(mh) / m.extent.height))
            guard let cb = metal.queue.makeCommandBuffer() else { throw PipelineError.allocation("command buffer") }
            ciContext.render(scaled, to: maskTex, commandBuffer: cb,
                             bounds: CGRect(x: 0, y: 0, width: mw, height: mh),
                             colorSpace: CGColorSpace(name: CGColorSpace.linearSRGB)!)
            cb.commit()
            cb.waitUntilCompleted()
        } else {
            // Sin persona: GCam usaría profundidad; acá no se desenfoca nada.
            blur = 0
        }

        var p = PortraitParams(maxRadius: blur, brighten: tuning.portraitBrighten,
                               faceCount: UInt32(result.faces),
                               faces: (faces[0], faces[1], faces[2], faces[3]))
        guard let cb = metal.queue.makeCommandBuffer(),
              let enc = cb.makeComputeCommandEncoder() else { throw PipelineError.allocation("command buffer") }
        enc.setTexture(source, index: 0)
        enc.setTexture(maskTex, index: 1)
        enc.setTexture(destination, index: 2)
        enc.setBytes(&p, length: MemoryLayout<PortraitParams>.stride, index: 0)
        metal.dispatch(enc, "portrait_finish", width: destination.width, height: destination.height)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        return result
    }

    /// Fracción de la máscara que es persona (> 50 %).
    private func maskCoverage(_ pb: CVPixelBuffer) -> Float {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return 0 }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let stride = CVPixelBufferGetBytesPerRow(pb)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        var count = 0
        for y in Swift.stride(from: 0, to: h, by: 2) {
            for x in Swift.stride(from: 0, to: w, by: 2) where ptr[y * stride + x] > 127 {
                count += 1
            }
        }
        return Float(count) / Float(max((w / 2) * (h / 2), 1))
    }
}
