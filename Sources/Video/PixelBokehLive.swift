import AVFoundation
import Metal

/// Retrato de video de Pixel en vivo: el mismo renderizado (pixel_bokeh_gather) en el visor
/// antes y durante la grabación, y en el archivo. Cola de video.
final class PixelBokehLive {
    let bokeh = PixelVideoBokeh()
    let sink = DollyPreviewSink()
    /// Avisa al visor qué está usando para separar el fondo (cambia poco: solo en los saltos).
    var onState: ((PixelVideoBokeh.State) -> Void)?

    private let metal: MetalContext
    private var cache: CVMetalTextureCache?
    private var pool: CVPixelBufferPool?
    private var poolSize = (0, 0)
    private var lastState: PixelVideoBokeh.State?
    private let lock = NSLock()

    init(metal: MetalContext) {
        self.metal = metal
        CVMetalTextureCacheCreate(nil, nil, metal.device, nil, &cache)
    }

    /// Visor sin grabar.
    func preview(_ sample: CMSampleBuffer) {
        guard let pb = CMSampleBufferGetImageBuffer(sample) else { return }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        lock.lock()
        if pool == nil || poolSize != (w, h) {
            pool = nil
            let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                        kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
                                        kCVPixelBufferMetalCompatibilityKey as String: true,
                                        kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
            poolSize = (w, h)
        }
        let p = pool
        lock.unlock()
        if let out = render(pb, pool: p) {
            sink.show(out, at: CMSampleBufferGetPresentationTimeStamp(sample))
        }
    }

    /// Un cuadro BGRA → cuadro desenfocado (o el mismo si todavía no hay profundidad ni máscara).
    func render(_ pb: CVPixelBuffer, pool: CVPixelBufferPool?) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        if !bokeh.hasDepth { bokeh.updateMask(from: pb) }
        report(bokeh.state)
        guard let pool, let src = texture(pb, w: w, h: h) else { return nil }
        guard let prep = bokeh.prepare(outputWidth: min(w, h)) else { return pb }
        var outPB: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outPB)
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: prep.w, height: prep.h, mipmapped: false)
        desc.usage = .shaderRead
        guard let outPB, let dst = texture(outPB, w: w, h: h),
              let levels = metal.device.makeTexture(descriptor: desc),
              let cb = metal.queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return nil }
        prep.levels.withUnsafeBytes {
            levels.replace(region: MTLRegionMake2D(0, 0, prep.w, prep.h), mipmapLevel: 0,
                           withBytes: $0.baseAddress!, bytesPerRow: prep.w * 4)
        }
        var lut = prep.lut
        var p = PixelBokehParams(maxRadius: lut.map(abs).max() ?? 0, samples: 48)
        enc.setTexture(src, index: 0)
        enc.setTexture(levels, index: 1)
        enc.setTexture(dst, index: 2)
        enc.setBytes(&p, length: MemoryLayout<PixelBokehParams>.stride, index: 0)
        enc.setBytes(&lut, length: lut.count * 4, index: 1)
        metal.dispatch(enc, "pixel_bokeh_gather", width: w, height: h)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        return outPB
    }

    private func report(_ s: PixelVideoBokeh.State) {
        guard s != lastState else { return }
        lastState = s
        onState?(s)
    }

    private func texture(_ pb: CVPixelBuffer, w: Int, h: Int) -> MTLTexture? {
        guard let cache else { return nil }
        var cv: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm, w, h, 0, &cv)
        return cv.flatMap(CVMetalTextureGetTexture)
    }

    func clear() {
        bokeh.reset()
        lastState = nil
        sink.clear()
    }
}
