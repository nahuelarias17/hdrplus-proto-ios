import AVFoundation
import Foundation
import Vision

/// Desenfoque de video de Pixel 10 (libgoog_catpipe, real_time_bokeh), portado desde el HAL:
/// - real_time_blur_radii_calculator.cc (FUN_01177b0c): el foco se sigue en dioptrías y se
///   suaviza entre cuadros: s = s_prev·a + actual·(1−a), a = 0,85 (0,5 en los cuadros 5 y 6
///   tras cambiar el punto de foco, o sin foco válido). Tras 10 cuadros estables, un salto
///   > 0,9 dioptrías se ignora si el suavizado está a < 1,2 del de referencia.
/// - La tabla de 256 radios (depth_blur_helpers.cc FUN_0117a284, la misma forma que el Retrato
///   de foto: GooglePortraitLut) se mezcla con la anterior con el mismo a.
/// - El renderizado es de tipo "gather" (cl_gather_bokeh_renderer.cc): cada píxel junta las
///   muestras vecinas cuyo propio radio lo alcanza (kernel pixel_bokeh_gather).
/// Profundidad: la del iPhone (disparidad en 1/m = dioptrías) cuando la cámara la da; si no,
/// la máscara de persona de Vision como sujeto/fondo.
final class PixelVideoBokeh {
    /// Rango de dioptrías del eje de 256 niveles (FUN_0125420c/0125422c: lineal entre min y max).
    static let minDiopters: Float = 0, maxDiopters: Float = 4
    static let smoothing: Float = 0.85, fastSmoothing: Float = 0.5
    static let jumpDiopters: Float = 0.9, keepDiopters: Float = 1.2
    static let stableFrames = 10
    /// Topes y pendiente del Retrato de Google (px a 1080 de ancho, 1 px por nivel).
    static let maxBlur: Float = 15, slope: Float = 1
    static let defaultHalfDof: Float = 6

    private let lock = NSLock()
    private var depth: (map: [Float], w: Int, h: Int)?     // dioptrías
    private var mask: (map: [Float], w: Int, h: Int)?      // 1 = persona
    private var frame = 0
    private var coverage: Float = 0

    /// Qué separa el fondo: profundidad de la cámara, silueta de persona, o nada todavía.
    enum State: Equatable { case depth, person, noPerson, searching }
    var state: State {
        lock.lock(); defer { lock.unlock() }
        if depth != nil { return .depth }
        guard mask != nil else { return .searching }
        return coverage > 0.01 ? .person : .noPerson
    }

    /// Intensidad elegida (1 = la de Pixel). Escala el radio máximo y la pendiente de la tabla.
    private var strengthValue: Float = 1
    var strength: Float {
        get { lock.lock(); defer { lock.unlock() }; return strengthValue }
        set { lock.lock(); strengthValue = max(newValue, 0); lock.unlock() }
    }

    /// Punto de foco tocado (0…1 en el cuadro vertical); nil = automático (centro).
    /// Cambiarlo reinicia el contador como en Pixel (suavizado rápido en los cuadros 5 y 6).
    private var focusAt: CGPoint?
    private var focusMoved = false
    var focusPoint: CGPoint? {
        get { lock.lock(); defer { lock.unlock() }; return focusAt }
        set { lock.lock(); focusAt = newValue; focusMoved = true; lock.unlock() }
    }

    // Estado temporal (param_2 + 0x38…0x54 en el original)
    private var smoothed: Float = -1
    private var reference: Float = -1
    private var stableCount = 0
    private var sinceChange = 0
    private(set) var lut = [Float](repeating: 0, count: 256)
    private var hasLut = false

    static func level(_ d: Float) -> Float {
        min(max((d - minDiopters) / (maxDiopters - minDiopters) * 255, 0), 255)
    }

    /// Profundidad de la cámara (cola de video).
    func update(depth data: AVDepthData) {
        let d = data.depthDataType == kCVPixelFormatType_DisparityFloat32 ? data
            : data.converting(toDepthDataType: kCVPixelFormatType_DisparityFloat32)
        let pb = d.depthDataMap
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let row = CVPixelBufferGetBytesPerRow(pb) / 4
        guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: Float.self) else { return }
        var out = [Float](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w { let v = base[y * row + x]; out[y * w + x] = v.isFinite ? max(v, 0) : 0 } }
        lock.lock(); depth = (out, w, h); lock.unlock()
    }

    var hasDepth: Bool { lock.lock(); defer { lock.unlock() }; return depth != nil }

    /// Máscara de persona (Vision), cuando no hay profundidad.
    func updateMask(from pb: CVPixelBuffer) {
        frame += 1
        guard frame % 2 == 1 else { return }
        let req = VNGeneratePersonSegmentationRequest()
        req.qualityLevel = .balanced
        req.outputPixelFormat = kCVPixelFormatType_OneComponent8
        try? VNImageRequestHandler(cvPixelBuffer: pb, orientation: .up).perform([req])
        guard let m = req.results?.first?.pixelBuffer else { return }
        CVPixelBufferLockBaseAddress(m, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(m, .readOnly) }
        let w = CVPixelBufferGetWidth(m), h = CVPixelBufferGetHeight(m), row = CVPixelBufferGetBytesPerRow(m)
        guard let base = CVPixelBufferGetBaseAddress(m)?.assumingMemoryBound(to: UInt8.self) else { return }
        var out = [Float](repeating: 0, count: w * h)
        var sum: Float = 0
        for y in 0..<h { for x in 0..<w { let v = Float(base[y * row + x]) / 255; out[y * w + x] = v; sum += v } }
        lock.lock(); mask = (out, w, h); coverage = sum / Float(max(w * h, 1)); lock.unlock()
    }

    /// Mapa de niveles 0…255 para el shader y la tabla de radios del cuadro.
    /// `frameAspectPortrait`: la profundidad llega en horizontal; se rota a vertical.
    func prepare(outputWidth: Int) -> (levels: [Float], w: Int, h: Int, lut: [Float])? {
        lock.lock()
        let dep = depth, msk = mask, k = strengthValue, fp = focusAt
        if focusMoved { focusMoved = false; sinceChange = 0; stableCount = 0; reference = -1 }
        lock.unlock()
        var levels: [Float], w: Int, h: Int
        var focus: Float, hb = Self.defaultHalfDof, hf = Self.defaultHalfDof
        if let dep {
            // AVDepthData viene en la orientación del sensor (horizontal): rotar 90° a vertical.
            w = dep.h; h = dep.w
            levels = [Float](repeating: 0, count: w * h)
            for y in 0..<h { for x in 0..<w { levels[y * w + x] = Self.level(dep.map[(dep.h - 1 - x) * dep.w + y]) } }
            // Punto de foco: el tocado o la zona central (la ROI de AF por defecto), mediana en dioptrías.
            let p = fp ?? CGPoint(x: 0.5, y: 0.5)
            let cx = Int(p.x * CGFloat(w)), cy = Int(p.y * CGFloat(h)), rx = max(w / 10, 1), ry = max(h / 10, 1)
            var c: [Float] = []
            for y in max(cy - ry, 0)..<min(cy + ry, h) { for x in max(cx - rx, 0)..<min(cx + rx, w) { c.append(levels[y * w + x]) } }
            c.sort()
            let cur = (c.isEmpty ? 128 : c[c.count / 2]) / 255 * (Self.maxDiopters - Self.minDiopters) + Self.minDiopters
            focus = Self.level(smoothFocus(cur))
        } else if let msk {
            w = msk.w; h = msk.h
            // Sin profundidad: sujeto en el plano de foco, fondo al fondo de la escala.
            // Si se tocó el fondo, el foco va al fondo y se desenfoca la persona.
            levels = msk.map.map { $0 * 128 }
            var onBackground = false
            if let fp {
                let x = min(max(Int(fp.x * CGFloat(w)), 0), w - 1), y = min(max(Int(fp.y * CGFloat(h)), 0), h - 1)
                onBackground = msk.map[y * w + x] < 0.5
            }
            focus = onBackground ? 0 : 128
            hb = onBackground ? 0 : focus * 0.15; hf = Self.defaultHalfDof
            _ = smoothFocus(Self.minDiopters + focus / 255 * (Self.maxDiopters - Self.minDiopters))
        } else { return nil }
        // Tabla: (f−hb−1, −pendiente), (f−hb, 0), (f+hf, 0), (f+hf+1, pendiente), con topes.
        let scale = Float(outputWidth) / 1080
        let fresh: [Float] = (0..<256).map { i in
            let x = Float(i)
            let v: Float = x < focus - hb ? -Self.slope * (focus - hb - x)
                : x > focus + hf ? Self.slope * (x - focus - hf) : 0
            return min(max(v * k, -Self.maxBlur * k), Self.maxBlur * k) * scale
        }
        let a = sinceChange == 5 || sinceChange == 6 ? Self.fastSmoothing : Self.smoothing
        if hasLut { for i in 0..<256 { lut[i] = fresh[i] * (1 - a) + a * lut[i] } } else { lut = fresh; hasLut = true }
        return (levels, w, h, lut)
    }

    /// Suavizado del foco en dioptrías (FUN_01177b0c).
    private func smoothFocus(_ cur: Float) -> Float {
        sinceChange += 1
        stableCount += 1
        var value = cur
        if smoothed < 0 { smoothed = cur; reference = cur; return cur }
        if stableCount > Self.stableFrames {
            if reference < 0 { reference = cur }
            if abs(cur - reference) > Self.jumpDiopters, abs(smoothed - reference) < Self.keepDiopters { value = smoothed }
        }
        let a = sinceChange == 5 || sinceChange == 6 ? Self.fastSmoothing : Self.smoothing
        smoothed = smoothed * a + value * (1 - a)
        return smoothed
    }

    func reset() {
        lock.lock(); depth = nil; mask = nil; lock.unlock()
        smoothed = -1; reference = -1; stableCount = 0; sinceChange = 0; hasLut = false; frame = 0
        lock.lock(); focusAt = nil; coverage = 0; lock.unlock()
    }
}
