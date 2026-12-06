import CoreGraphics
import CoreImage
import Metal

/// Puente entre las texturas del pipeline y los arrays de los modelos.
/// Todo pasa por Core Image y CGImage, que tienen la orientación bien definida:
/// los arrays quedan "derechos" (fila 0 = arriba), sin importar cómo guarda
/// Metal las filas.
struct ImageBridge {
    let ciContext: CIContext
    private let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

    /// CIImage de una textura del pipeline (ya en sRGB).
    func ciImage(_ tex: MTLTexture) -> CIImage? {
        CIImage(mtlTexture: tex, options: [.colorSpace: srgb])
    }

    /// RGB en [0, 1], tamaño w×h, fila 0 arriba. `orientation` rota antes de escalar
    /// (p. ej. `.right` para pasar un retrato a apaisado como el sensor).
    func rgb(_ image: CIImage, width w: Int, height h: Int,
             orientation: CGImagePropertyOrientation = .up) -> [Float]? {
        let img = image.oriented(orientation)
        let scaled = img.transformed(by: CGAffineTransform(scaleX: CGFloat(w) / img.extent.width,
                                                           y: CGFloat(h) / img.extent.height))
        let ext = scaled.extent.integral
        guard let cg = ciContext.createCGImage(scaled, from: CGRect(x: ext.minX, y: ext.minY, width: CGFloat(w), height: CGFloat(h)),
                                               format: .RGBA8, colorSpace: srgb) else { return nil }
        return rgb(cg, width: w, height: h)
    }

    func rgb(_ cg: CGImage, width w: Int, height h: Int) -> [Float]? {
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var out = [Float](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) {
            out[i * 3] = Float(px[i * 4]) / 255
            out[i * 3 + 1] = Float(px[i * 4 + 1]) / 255
            out[i * 3 + 2] = Float(px[i * 4 + 2]) / 255
        }
        return out
    }

    /// Un canal (p. ej. profundidad o máscara) de una CIImage, w×h, fila 0 arriba.
    func gray(_ image: CIImage, width w: Int, height h: Int,
              orientation: CGImagePropertyOrientation = .up) -> [Float]? {
        // Mismo camino que rgb() (CGImage), así la orientación es idéntica. 8 bits
        // alcanzan: los mapas llegan ya normalizados a [0, 1].
        guard let v = rgb(image, width: w, height: h, orientation: orientation) else { return nil }
        return (0..<(w * h)).map { v[$0 * 3] }
    }

    /// Mapa w×h (fila 0 arriba) → CIImage en escala de grises, deshaciendo `orientation`.
    func ciImage(map: [Float], width w: Int, height h: Int,
                 orientation: CGImagePropertyOrientation = .up, colorManaged: Bool = true) -> CIImage? {
        var bytes = map.map { UInt8(max(0, min(255, $0 * 255))) }
        let gray = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: gray, bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let cg = ctx.makeImage() else { return nil }
        let inverse: CGImagePropertyOrientation
        switch orientation {
        case .right: inverse = .left
        case .left: inverse = .right
        default: inverse = orientation
        }
        // colorManaged = false: los valores pasan tal cual a la textura (sin linealizar).
        let opts: [CIImageOption: Any] = colorManaged ? [:] : [.colorSpace: NSNull()]
        return CIImage(cgImage: cg, options: opts).oriented(inverse)
    }

    /// Renderiza una CIImage (máscara) en una textura nueva del tamaño pedido, con la
    /// misma convención que el resto del pipeline (Core Image ↔ Metal).
    func texture(from image: CIImage, width w: Int, height h: Int, metal: MetalContext) throws -> MTLTexture {
        let ext = image.extent
        let shifted = image.transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(w) / ext.width, y: CGFloat(h) / ext.height))
        let tex = try metal.makeTexture(.rgba16Float, width: w, height: h)
        guard let cb = metal.queue.makeCommandBuffer() else { throw PipelineError.allocation("command buffer") }
        ciContext.render(shifted, to: tex, commandBuffer: cb, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                         colorSpace: CGColorSpace(name: CGColorSpace.linearSRGB)!)
        cb.commit()
        cb.waitUntilCompleted()
        return tex
    }
}
