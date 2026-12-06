import CoreImage
import Metal

/// Decodifica el DNG con CIRAWFilter a RGB **lineal**: demosaico, black level,
/// balance de blancos y matriz de color los hace Apple; todo lo "creativo"
/// (curva, ruido, nitidez, tone mapping local) queda apagado para hacerlo nosotros.
final class RawDecoder {
    let ciContext: CIContext
    let linearSpace: CGColorSpace
    private let metal: MetalContext

    init(metal: MetalContext) {
        self.metal = metal
        linearSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        ciContext = CIContext(mtlDevice: metal.device, options: [
            .workingColorSpace: linearSpace,
            .workingFormat: CIFormat.RGBAh,
            .cacheIntermediates: false,
        ])
    }

    func makeFilter(_ data: Data, scale: Float = 1) -> CIRAWFilter? {
        guard let f = CIRAWFilter(imageData: data, identifierHint: "com.adobe.raw-image") else { return nil }
        f.boostAmount = 0                 // respuesta lineal (sin curva de "look")
        f.boostShadowAmount = 0
        f.luminanceNoiseReductionAmount = 0
        f.colorNoiseReductionAmount = 0
        f.sharpnessAmount = 0
        f.contrastAmount = 0
        f.detailAmount = 0
        f.moireReductionAmount = 0
        f.localToneMapAmount = 0
        f.extendedDynamicRangeAmount = 0
        f.isGamutMappingEnabled = false
        f.scaleFactor = scale
        return f
    }

    /// RGB lineal a resolución completa en una textura rgba16Float.
    func decode(_ data: Data) throws -> MTLTexture {
        guard let image = makeFilter(data)?.outputImage else { throw PipelineError.rawDecode }
        let extent = image.extent.integral
        let shifted = image.transformed(by: CGAffineTransform(translationX: -extent.origin.x,
                                                              y: -extent.origin.y))
        let tex = try metal.makeTexture(.rgba16Float, width: Int(extent.width), height: Int(extent.height))
        guard let cb = metal.queue.makeCommandBuffer() else { throw PipelineError.rawDecode }
        ciContext.render(shifted, to: tex, commandBuffer: cb,
                         bounds: CGRect(x: 0, y: 0, width: extent.width, height: extent.height),
                         colorSpace: linearSpace)
        cb.commit()
        cb.waitUntilCompleted()
        return tex
    }

    /// Luma lineal a baja resolución en memoria de CPU (para elegir el frame base).
    func lumaThumbnail(_ data: Data, scale: Float = 0.25) -> (values: [Float], width: Int, height: Int)? {
        guard let image = makeFilter(data, scale: scale)?.outputImage else { return nil }
        let extent = image.extent.integral
        let w = Int(extent.width), h = Int(extent.height)
        guard w > 2, h > 2 else { return nil }
        var rgba = [Float](repeating: 0, count: w * h * 4)
        ciContext.render(image, toBitmap: &rgba, rowBytes: w * 16, bounds: extent,
                         format: .RGBAf, colorSpace: linearSpace)
        var luma = [Float](repeating: 0, count: w * h)
        for i in 0..<(w * h) {
            luma[i] = 0.2126 * rgba[i * 4] + 0.7152 * rgba[i * 4 + 1] + 0.0722 * rgba[i * 4 + 2]
        }
        return (luma, w, h)
    }
}
