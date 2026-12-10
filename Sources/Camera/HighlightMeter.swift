import AVFoundation

/// Medición de luces del visor, como el AE de HDR+ (que mira cuánto de la
/// escena se quema para elegir la exposición corta): cada 6 cuadros cuenta qué
/// parte de la imagen está casi en blanco. Con lámparas o ventanas en cuadro
/// la ráfaga se subexpone más para que conserven la forma.
final class HighlightMeter {
    private let lock = NSLock()
    private var value: Float = 0
    private var shadow: Float = -1
    private var median: Int = -1
    private var frame = 0

    /// Parte de la imagen casi blanca (0…1) en el último cuadro medido.
    var clippedFraction: Float {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    /// Nivel de las sombras del visor: valor lineal (sRGB decodificado, 0…1) en el
    /// percentil 25 de la luma. −1 si todavía no se midió.
    var shadowLevel: Float {
        lock.lock(); defer { lock.unlock() }
        return shadow
    }

    /// Mediana de la luma del visor (0…255, como se ve en pantalla). −1 sin medir.
    var previewMedian: Int {
        lock.lock(); defer { lock.unlock() }
        return median
    }

    /// EV que hay que aclarar la exposición larga (la de las sombras) sobre el AE del
    /// visor. HDR+ elige por separado la exposición corta (luces) y la larga (sombras)
    /// y aplica su cociente en el tono local; el AE de Apple da una sola, que con
    /// contraluz baja por la ventana o el cielo. Acá la larga se lleva hasta que el
    /// percentil 25 llegue a `target` (lineal), sin pasar de `maxEV`. El visor ya trae
    /// el sesgo de exposición del usuario: se descuenta para no anularlo.
    static func shadowBoostEV(level: Float, bias: Float, target: Float, maxEV: Float) -> Float {
        guard level >= 0, maxEV > 0, target > 0 else { return 0 }
        let neutral = max(level * pow(2, -bias), 1e-4)
        return min(max(log2(target / neutral), 0), maxEV)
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
        let videoRange = fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let nx = 64, ny = 48
        var hot = 0
        var hist = [Int](repeating: 0, count: 256)
        for j in 0..<ny {
            let y = (j * h + h / 2) / ny
            for i in 0..<nx {
                let x = (i * w + w / 2) / nx
                let v: Int
                let luma: Int
                if bgra {
                    let o = y * row + x * 4
                    let b = Int(p[o]), g = Int(p[o + 1]), r = Int(p[o + 2])
                    v = max(r, g, b)
                    luma = (54 * r + 183 * g + 19 * b) >> 8
                } else {
                    v = Int(p[y * row + x])
                    luma = videoRange ? min(max((v - 16) * 255 / 219, 0), 255) : v
                }
                if v >= 250 { hot += 1 }
                hist[luma] += 1
            }
        }
        let f = Float(hot) / Float(nx * ny)
        // Percentil 25 de la luma, decodificado a lineal (curva sRGB).
        var acc = 0, p25 = -1, p50 = 0
        for (i, n) in hist.enumerated() {
            acc += n
            if p25 < 0, acc * 4 >= nx * ny { p25 = i }
            if acc * 2 >= nx * ny { p50 = i; break }
        }
        let e = Float(p25) / 255
        let lin = e <= 0.04045 ? e / 12.92 : pow((e + 0.055) / 1.055, 2.4)
        lock.lock(); value = f; shadow = lin; median = p50; lock.unlock()
    }
}
