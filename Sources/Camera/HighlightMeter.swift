import AVFoundation

/// Medición de luces del visor, como el AE de HDR+ (que mira cuánto de la
/// escena se quema para elegir la exposición corta): cada 6 cuadros cuenta qué
/// parte de la imagen está casi en blanco. Con lámparas o ventanas en cuadro
/// la ráfaga se subexpone más para que conserven la forma.
final class HighlightMeter {
    private let lock = NSLock()
    private var value: Float = 0
    private var frame = 0

    /// Parte de la imagen casi blanca (0…1) en el último cuadro medido.
    var clippedFraction: Float {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    /// EV extra de subexposición para proteger las luces: 0 si casi no hay
    /// nada quemado; 1 EV con el 1 %, 2 EV con el 4 %, hasta 3 EV.
    static func extraEV(_ f: Float) -> Float {
        guard f > 0.001 else { return 0 }
        return min(max(1 + log2(f / 0.01) * 0.5, 0), 3)
    }

    func process(_ sampleBuffer: CMSampleBuffer) {
        frame &+= 1
        guard frame % 6 == 0, let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        let planar = CVPixelBufferIsPlanar(pb)
        guard let base = planar ? CVPixelBufferGetBaseAddressOfPlane(pb, 0) : CVPixelBufferGetBaseAddress(pb) else { return }
        let w = planar ? CVPixelBufferGetWidthOfPlane(pb, 0) : CVPixelBufferGetWidth(pb)
        let h = planar ? CVPixelBufferGetHeightOfPlane(pb, 0) : CVPixelBufferGetHeight(pb)
        let row = planar ? CVPixelBufferGetBytesPerRowOfPlane(pb, 0) : CVPixelBufferGetBytesPerRow(pb)
        let bgra = fmt == kCVPixelFormatType_32BGRA
        guard bgra || planar, w > 0, h > 0 else { return }
        let p = base.assumingMemoryBound(to: UInt8.self)
        let nx = 64, ny = 48
        var hot = 0
        for j in 0..<ny {
            let y = (j * h + h / 2) / ny
            for i in 0..<nx {
                let x = (i * w + w / 2) / nx
                let v: Int
                if bgra {
                    let o = y * row + x * 4
                    v = max(Int(p[o]), Int(p[o + 1]), Int(p[o + 2]))
                } else {
                    v = Int(p[y * row + x])
                }
                if v >= 250 { hot += 1 }
            }
        }
        let f = Float(hot) / Float(nx * ny)
        lock.lock(); value = f; lock.unlock()
    }
}
