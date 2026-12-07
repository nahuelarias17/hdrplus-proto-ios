import Accelerate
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
    /// RAW con CIRAWFilter; si no es RAW (frames procesados de la frontal), HEIF
    /// leído por Core Image, que lo pasa a lineal en el espacio de trabajo.
    func image(_ data: Data, scale: Float = 1) -> CIImage? {
        if let raw = makeFilter(data, scale: scale)?.outputImage { return raw }
        guard let img = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return nil }
        if scale == 1 { return img }
        return img.transformed(by: CGAffineTransform(scaleX: CGFloat(scale), y: CGFloat(scale)))
    }

    func decode(_ data: Data) throws -> MTLTexture {
        guard let cb = metal.queue.makeCommandBuffer() else { throw PipelineError.rawDecode }
        let tex = try decode(data, into: cb)
        cb.commit()
        cb.waitUntilCompleted()
        return tex
    }

    /// Encola el decodificado en `cb` sin enviarlo, así el que llama suma sus etapas
    /// (hot pixels, alineado, fusión) en el mismo command buffer y espera una sola vez.
    /// `pool`: textura reciclada del disparo; `usage`: uso extra (p. ej. `.pixelFormatView`).
    func decode(_ data: Data, into cb: MTLCommandBuffer, pool: TexturePool? = nil,
                usage: MTLTextureUsage = [.shaderRead, .shaderWrite]) throws -> MTLTexture {
        // El filtro RAW y sus objetos autoreleased se sueltan acá y no al final del frame.
        try autoreleasepool {
            guard let image = image(data) else { throw PipelineError.rawDecode }
            let extent = image.extent.integral
            let shifted = image.transformed(by: CGAffineTransform(translationX: -extent.origin.x,
                                                                  y: -extent.origin.y))
            let w = Int(extent.width), h = Int(extent.height)
            let tex = try pool?.take(.rgba16Float, width: w, height: h, usage: usage)
                ?? metal.makeTexture(.rgba16Float, width: w, height: h, usage: usage)
            ciContext.render(shifted, to: tex, commandBuffer: cb,
                             bounds: CGRect(x: 0, y: 0, width: extent.width, height: extent.height),
                             colorSpace: linearSpace)
            return tex
        }
    }

    /// Luma lineal a baja resolución en memoria de CPU (para elegir el frame base).
    func lumaThumbnail(_ data: Data, scale: Float = 0.25) -> (values: [Float], width: Int, height: Int)? {
        autoreleasepool {
            guard let image = image(data, scale: scale) else { return nil }
            let extent = image.extent.integral
            let w = Int(extent.width), h = Int(extent.height)
            guard w > 2, h > 2 else { return nil }
            let n = w * h
            var rgba = [Float](repeating: 0, count: n * 4)
            ciContext.render(image, toBitmap: &rgba, rowBytes: w * 16, bounds: extent,
                             format: .RGBAf, colorSpace: linearSpace)
            // Luma Rec.709 vectorizada: tres multiplicaciones-suma con paso 4 (vDSP).
            var luma = [Float](repeating: 0, count: n)
            rgba.withUnsafeBufferPointer { src in
                luma.withUnsafeMutableBufferPointer { dst in
                    let s = src.baseAddress!, d = dst.baseAddress!
                    var kr: Float = 0.2126, kg: Float = 0.7152, kb: Float = 0.0722
                    vDSP_vsmul(s, 4, &kr, d, 1, vDSP_Length(n))
                    vDSP_vsma(s + 1, 4, &kg, d, 1, d, 1, vDSP_Length(n))
                    vDSP_vsma(s + 2, 4, &kb, d, 1, d, 1, vDSP_Length(n))
                }
            }
            return (luma, w, h)
        }
    }
}
