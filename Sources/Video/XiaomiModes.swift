import AVFoundation
import CoreImage
import Metal
import UIKit
import Vision

struct XMParams {
    var a: Float
    var b: Float
    var n: UInt32
    var mode: UInt32
}

/// Modos de la cámara de Xiaomi (MIUI Camera) llevados a iCam. Lo que MIUI hace en Java se
/// copia tal cual (escenas, exposición por escena, tiempos, topes de sujetos); los
/// algoritmos son librerías nativas del sistema que no vienen en el APK
/// (libcamera_mialgo_ambilight, FenShenCam, plantillas de Película), así que acá cada uno
/// hace la misma operación sobre los cuadros del visor (kernels xm_* de Video.metal):
///
/// - Exposición prolongada (AmbilightModule): se acumula mientras dura la toma y el visor
///   muestra cómo se va formando (updatePreview). Por escena: media (agua sedosa, cielo
///   mágico), aclarar (estelas de luz, rastro de estrellas), fondo + luces (tráfico) y
///   mediana (gente en movimiento: lo que pasa no queda).
/// - Obturador lento: estela de movimiento en el video.
/// - Exposición retardada (VideoModule, 208): timelapse de un cuadro cada 10 s
///   (FAST_MOTION_SPEED_300X) y cada cuadro es la exposición larga de esos 10 s.
/// - Mundo paralelo: reflejo.
/// - Congelar tiempo (FenShenCam TIMEFREEZE): la persona queda quieta donde estaba
///   (hasta 4) o, con "congelar fondo", se congela el fondo y solo se mueve la persona.
/// - Clon (FenShenCam PHOTO/VIDEO): foto con hasta 4 sujetos (MAX_PHOTO_SUBJECT_COUNT) y
///   video con la persona repetida con retraso (MAX_VIDEO_SUBJECT_COUNT = 2 copias).
/// - Vlog: clips cortos que se unen con fundidos.
final class XiaomiEngine {
    enum Effect: Equatable {
        case ambilight(AmbilightScene), slowShutter, exposureDelay, parallelWorld(horizontal: Bool),
             timeFreeze(background: Bool), clonePhoto, cloneVideo, vlog

        /// Graba video (los demás dan una foto).
        var records: Bool {
            switch self {
            case .ambilight, .clonePhoto: return false
            default: return true
            }
        }
        var withAudio: Bool {
            switch self {
            case .ambilight, .clonePhoto, .exposureDelay: return false
            default: return true
            }
        }
    }

    static let exposureDelayInterval = 10.0
    static let maxSubjects = 4
    static let cloneDelays: [Double] = [2, 1]
    static let vlogClipSeconds = 10.0
    /// Obturador lento: peso del cuadro nuevo (≈ 4 cuadros de estela).
    static let slowShutterWeight: Float = 0.25
    /// Mediana aproximada: paso por cuadro (lineal).
    static let medianStep: Float = 0.02
    /// Cielo mágico: ganancia sobre la media (las estrellas salen del ruido).
    static let magicStarGain: Float = 2

    let effect: Effect
    let sink = DollyPreviewSink()
    var onStatus: ((String) -> Void)?
    /// Foto terminada (Exposición prolongada, Clon foto): HEIC y miniatura.
    var onPhoto: ((Data, UIImage?) -> Void)?
    /// Cantidad de sujetos congelados / clones / clips.
    var onCount: ((Int) -> Void)?
    /// Clip de Vlog que llegó al tope de duración.
    var onAutoStop: (() -> Void)?

    private let metal: MetalContext
    private let hevc: Bool
    private let bitrate: Int
    private let stereo: Bool
    private let lock = NSLock()
    private let ci: CIContext
    private var cache: CVMetalTextureCache?
    private var pool: CVPixelBufferPool?
    private var poolW = 0, poolH = 0

    private var recorder: FrameRecorder?
    private var recordStart: CMTime?
    private var written = 0
    private var autoStopped = false
    private var capturing = false
    private var n: UInt32 = 0
    private var acc: [MTLTexture] = []
    private var flip = 0
    private var intervalStart: CMTime?
    private var frozen: [(frame: MTLTexture, mask: MTLTexture)] = []
    private var frozenBackground: MTLTexture?
    private var cloneBase: MTLTexture?
    private var history: [(t: Double, frame: MTLTexture, mask: MTLTexture)] = []
    private var spare: [(frame: MTLTexture, mask: MTLTexture)] = []
    private var temps: [MTLTexture] = []
    private var liveMask: MTLTexture?
    private var pendingFreeze = false
    private var pendingClone = false
    /// Parte del cuadro que ocupa la persona en la última silueta guardada.
    private var lastMaskCoverage: Float = 0
    private var lastOut: CVPixelBuffer?
    private(set) var clips: [URL] = []
    private let liveRequest = VNGeneratePersonSegmentationRequest()
    private let stillRequest = VNGeneratePersonSegmentationRequest()

    init(effect: Effect, metal: MetalContext, hevc: Bool, bitrate: Int, stereo: Bool) {
        self.effect = effect
        self.metal = metal
        self.hevc = hevc
        self.bitrate = bitrate
        self.stereo = stereo
        ci = CIContext(mtlDevice: metal.device)
        CVMetalTextureCacheCreate(nil, nil, metal.device, nil, &cache)
        liveRequest.qualityLevel = .balanced
        liveRequest.outputPixelFormat = kCVPixelFormatType_OneComponent8
        stillRequest.qualityLevel = .accurate
        stillRequest.outputPixelFormat = kCVPixelFormatType_OneComponent8
    }

    // MARK: - Acciones (cola principal)

    var isRecording: Bool { lock.lock(); defer { lock.unlock() }; return recorder != nil }
    var isCapturing: Bool { lock.lock(); defer { lock.unlock() }; return capturing }

    /// Exposición prolongada: empieza a acumular.
    func startCapture() {
        lock.lock(); capturing = true; n = 0; lock.unlock()
    }

    /// Exposición prolongada: termina y entrega la foto (MIN_SHOOTING_TIME = 600 ms).
    func stopCapture() {
        lock.lock()
        let out = n > 0 ? lastOut : nil
        capturing = false
        n = 0
        lock.unlock()
        guard let out else { onStatus?("No llegó ningún cuadro"); return }
        deliverPhoto(out)
    }

    /// Congelar tiempo: congela en el próximo cuadro.
    func freeze() { lock.lock(); pendingFreeze = true; lock.unlock() }

    /// Congelar tiempo / Clon: vuelve a empezar (film_timefreeze_reset).
    func resetLayers() {
        lock.lock()
        frozen.removeAll(); frozenBackground = nil; cloneBase = nil
        lock.unlock()
        onCount?(0)
    }

    /// Clon foto: quita el último sujeto.
    func undoClone() {
        lock.lock()
        if !frozen.isEmpty { frozen.removeLast() } else { cloneBase = nil }
        let c = (cloneBase == nil ? 0 : 1) + frozen.count
        lock.unlock()
        onCount?(c)
    }

    /// Clon foto: el obturador agrega a la persona donde está ahora.
    func addClone() { lock.lock(); pendingClone = true; lock.unlock() }

    /// Clon foto: une el fondo y los sujetos y entrega la foto.
    func saveClone() {
        lock.lock()
        var result: CVPixelBuffer?
        if let base = cloneBase, let out = newOutput(width: base.width, height: base.height),
           let dst = texture(out, .bgra8Unorm) {
            if compose(base: base, layers: frozen, into: dst) { result = out }
        }
        lock.unlock()
        guard let result else { onStatus?("Tocá el obturador para agregar a la persona"); return }
        deliverPhoto(result)
    }

    func startRecording() {
        lock.lock(); defer { lock.unlock() }
        guard recorder == nil, poolW > 0 else { return }
        recorder = try? FrameRecorder(width: poolW, height: poolH, hevc: hevc, withAudio: effect.withAudio,
                                      bitrate: bitrate, stereo: stereo)
        recordStart = nil
        written = 0
        autoStopped = false
        intervalStart = nil
        n = 0
    }

    func stopRecording(_ completion: @escaping (URL?) -> Void) {
        lock.lock()
        let r = recorder
        recorder = nil
        lock.unlock()
        guard let r else { completion(nil); return }
        r.finish { [weak self] url in
            guard let self else { completion(url); return }
            if self.effect == .vlog, let url {
                self.lock.lock(); self.clips.append(url); let c = self.clips.count; self.lock.unlock()
                self.onCount?(c)
                completion(nil)
                return
            }
            completion(url)
        }
    }

    /// Vlog: une los clips con fundidos y los saca de la lista.
    func takeClips() -> [URL] {
        lock.lock(); defer { lock.unlock() }
        let c = clips
        clips = []
        return c
    }

    func clear() {
        sink.clear()
        lock.lock()
        acc = []; temps = []; history = []; spare = []; frozen = []
        frozenBackground = nil; cloneBase = nil; liveMask = nil; lastOut = nil
        lock.unlock()
    }

    // MARK: - Cuadros (cola de video)

    func handle(_ sample: CMSampleBuffer) {
        guard let pb = CMSampleBufferGetImageBuffer(sample) else { return }
        let t = CMSampleBufferGetPresentationTimeStamp(sample)
        lock.lock()
        let out = process(pb, t: t) ?? pb
        lastOut = out
        if let recorder, effect != .exposureDelay {
            if recordStart == nil { recordStart = t }
            recorder.append(out, at: t)
            written += 1
            if effect == .vlog, let s = recordStart, !autoStopped,
               CMTimeGetSeconds(CMTimeSubtract(t, s)) >= Self.vlogClipSeconds {
                autoStopped = true
                let cb = onAutoStop
                DispatchQueue.main.async { cb?() }
            }
        }
        lock.unlock()
        sink.show(out, at: t)
    }

    func handleAudio(_ sample: CMSampleBuffer) {
        lock.lock(); defer { lock.unlock() }
        if effect.withAudio { recorder?.appendAudio(sample) }
    }

    private func process(_ pb: CVPixelBuffer, t: CMTime) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        if poolW != w || poolH != h {
            pool = nil; acc = []; temps = []; history = []; spare = []; n = 0
            poolW = w; poolH = h
        }
        guard let src = texture(pb, .bgra8Unorm) else { return nil }
        switch effect {
        case .ambilight(let scene):
            guard capturing else { return nil }
            return accumulate(src, w: w, h: h, scene: UInt32(scene.rawValue),
                              gain: scene == .magicStar ? Self.magicStarGain : 1)
        case .exposureDelay:
            if intervalStart == nil { intervalStart = t; n = 0 }
            let out = accumulate(src, w: w, h: h, scene: UInt32(AmbilightScene.silkyWater.rawValue), gain: 1)
            if let s = intervalStart, CMTimeGetSeconds(CMTimeSubtract(t, s)) >= Self.exposureDelayInterval {
                if let recorder, let out {
                    recorder.append(out, at: CMTime(value: CMTimeValue(written), timescale: 30))
                    written += 1
                    let k = written
                    onStatus?("Exposición retardada: \(k) cuadro\(k == 1 ? "" : "s") (\(k * 10) s)")
                }
                intervalStart = t
                n = 0
            }
            return out
        case .slowShutter:
            guard ensureAcc(2, w: w, h: h), let out = newOutput(width: w, height: h),
                  let dst = texture(out, .bgra8Unorm) else { return nil }
            n += 1
            let prev = acc[flip], next = acc[1 - flip]
            flip = 1 - flip
            var p = XMParams(a: Self.slowShutterWeight, b: 0, n: n, mode: 0)
            run("xm_ema", w, h, [src, prev, next, dst], &p)
            return out
        case .parallelWorld(let horizontal):
            guard let out = newOutput(width: w, height: h), let dst = texture(out, .bgra8Unorm) else { return nil }
            var p = XMParams(a: 0, b: 0, n: 0, mode: horizontal ? 1 : 0)
            run("xm_mirror", w, h, [src, dst], &p)
            return out
        case .timeFreeze(let background):
            if background {
                if pendingFreeze {
                    pendingFreeze = false
                    frozenBackground = copy(src)
                    onCount?(frozenBackground == nil ? 0 : 1)
                }
                guard let bg = frozenBackground, let m = mask(pb, still: false),
                      let out = newOutput(width: w, height: h), let dst = texture(out, .bgra8Unorm) else { return nil }
                run("xm_layer", w, h, [bg, src, m, dst], nil)
                return out
            }
            if pendingFreeze {
                pendingFreeze = false
                if frozen.count < Self.maxSubjects, let m = mask(pb, still: true, owned: true), let f = copy(src) {
                    if lastMaskCoverage < 0.004 {
                        onStatus?("No se ve a la persona para congelarla: que entre entera en el cuadro.")
                    } else {
                        frozen.append((f, m))
                        onCount?(frozen.count)
                        onStatus?("Congelada \(frozen.count) de \(Self.maxSubjects): la persona puede seguir moviéndose")
                    }
                } else if frozen.count >= Self.maxSubjects {
                    onStatus?("Hasta \(Self.maxSubjects) sujetos congelados")
                }
            }
            guard !frozen.isEmpty, let out = newOutput(width: w, height: h),
                  let dst = texture(out, .bgra8Unorm) else { return nil }
            return compose(base: src, layers: frozen, into: dst) ? out : nil
        case .clonePhoto:
            if pendingClone {
                pendingClone = false
                if cloneBase == nil {
                    // Primera toma: el fondo con la persona en su primer lugar (como MIUI).
                    cloneBase = copy(src)
                    onStatus?("Clon 1 listo. Ahora la persona se mueve a otro lugar y tocás otra vez (hasta \(Self.maxSubjects)).")
                } else if frozen.count < Self.maxSubjects - 1, let m = mask(pb, still: true, owned: true),
                          let f = copy(src) {
                    if lastMaskCoverage < 0.004 {
                        // Sin persona en la silueta no hay nada que clonar: no se cuenta.
                        onStatus?("No se ve a la persona: que entre entera en el cuadro, con buena luz, y tocá otra vez.")
                    } else {
                        frozen.append((f, m))
                        let k = frozen.count + 1
                        onStatus?(k >= Self.maxSubjects ? "Clon \(k) listo: guardando…"
                                  : "Clon \(k) listo. Otro lugar y tocá otra vez, o «Guardar».")
                    }
                } else {
                    onStatus?("Hasta \(Self.maxSubjects) sujetos por foto")
                }
                onCount?((cloneBase == nil ? 0 : 1) + frozen.count)
            }
            guard !frozen.isEmpty || cloneBase != nil, let out = newOutput(width: w, height: h),
                  let dst = texture(out, .bgra8Unorm) else { return nil }
            // Visor: el fondo guardado con los sujetos ya agregados y, encima, la persona
            // ahora, para ubicarse antes de tocar.
            if let base = cloneBase, let m = mask(pb, still: false) {
                let live: [(frame: MTLTexture, mask: MTLTexture)] = frozen + [(frame: src, mask: m)]
                return compose(base: base, layers: live, into: dst) ? out : nil
            }
            return compose(base: src, layers: frozen, into: dst) ? out : nil
        case .cloneVideo:
            let now = CMTimeGetSeconds(t)
            guard let m = mask(pb, still: false) else { return nil }
            // Historia a media resolución para repetir a la persona con retraso.
            let keep = (Self.cloneDelays.max() ?? 2) + 0.2
            while let first = history.first, now - first.t > keep {
                spare.append((first.frame, first.mask))
                history.removeFirst()
            }
            let hw = w / 2, hh = h / 2
            var entry = spare.popLast()
            if entry == nil, let f = try? metal.makeTexture(.bgra8Unorm, width: hw, height: hh),
               let mk = try? metal.makeTexture(.r8Unorm, width: m.width, height: m.height) {
                entry = (f, mk)
            }
            if let e = entry, e.mask.width == m.width, e.mask.height == m.height {
                run("xm_scale", hw, hh, [src, e.frame], nil)
                blit(m, e.mask)
                history.append((now, e.frame, e.mask))
            }
            let past = Self.cloneDelays.compactMap { d in history.first { now - $0.t <= d } }
                .filter { now - $0.t >= 0.3 }
            guard !past.isEmpty, let out = newOutput(width: w, height: h), let dst = texture(out, .bgra8Unorm),
                  let tmp = temp(1, w, h) else { return nil }
            let layers: [(frame: MTLTexture, mask: MTLTexture)] = past.map { (frame: $0.frame, mask: $0.mask) }
                + [(frame: src, mask: m)]
            return compose(base: src, layers: layers, into: dst, scratch: tmp) ? out : nil
        case .vlog:
            return nil
        }
    }

    /// Media / máximo / mediana en ping-pong y el resultado de la escena.
    private func accumulate(_ src: MTLTexture, w: Int, h: Int, scene: UInt32, gain: Float) -> CVPixelBuffer? {
        guard ensureAcc(6, w: w, h: h), let out = newOutput(width: w, height: h),
              let dst = texture(out, .bgra8Unorm) else { return nil }
        n += 1
        let r = flip, wr = 1 - flip
        flip = wr
        var p = XMParams(a: Self.medianStep, b: 0, n: n, mode: scene)
        run("xm_accum", w, h, [src, acc[r], acc[2 + r], acc[4 + r], acc[wr], acc[2 + wr], acc[4 + wr]], &p)
        var q = XMParams(a: gain, b: 0, n: n, mode: scene)
        run("xm_ambi_out", w, h, [acc[wr], acc[2 + wr], acc[4 + wr], dst], &q)
        return out
    }

    /// Pega las capas (cuadro + silueta) una sobre otra encima de `base`.
    private func compose(base: MTLTexture, layers: [(frame: MTLTexture, mask: MTLTexture)], into dst: MTLTexture,
                         scratch: MTLTexture? = nil) -> Bool {
        let w = dst.width, h = dst.height
        guard !layers.isEmpty else {
            run("xm_scale", w, h, [base, dst], nil)
            return true
        }
        guard let a = scratch ?? temp(1, w, h), let b = temp(2, w, h) else { return false }
        var cur = base
        for (i, l) in layers.enumerated() {
            let target = i == layers.count - 1 ? dst : (i % 2 == 0 ? a : b)
            run("xm_layer", w, h, [cur, l.frame, l.mask, target], nil)
            cur = target
        }
        return true
    }

    // MARK: - Foto

    private func deliverPhoto(_ pb: CVPixelBuffer) {
        let img = CIImage(cvPixelBuffer: pb)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let data = ci.heifRepresentation(of: img, format: .RGBA8, colorSpace: space,
                                         options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.95])
        let thumb = ci.createCGImage(img, from: img.extent).map { UIImage(cgImage: $0) }
        guard let data else { onStatus?("No se pudo guardar la foto"); return }
        onPhoto?(data, thumb)
    }

    // MARK: - Metal

    private func run(_ name: String, _ w: Int, _ h: Int, _ textures: [MTLTexture], _ params: UnsafeMutablePointer<XMParams>?) {
        guard let cb = metal.queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return }
        for (i, t) in textures.enumerated() { enc.setTexture(t, index: i) }
        if let params { enc.setBytes(params, length: MemoryLayout<XMParams>.stride, index: 0) }
        metal.dispatch(enc, name, width: w, height: h)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
    }

    private func blit(_ s: MTLTexture, _ d: MTLTexture) {
        guard let cb = metal.queue.makeCommandBuffer(), let b = cb.makeBlitCommandEncoder() else { return }
        b.copy(from: s, to: d)
        b.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
    }

    private func copy(_ src: MTLTexture) -> MTLTexture? {
        guard let d = try? metal.makeTexture(.bgra8Unorm, width: src.width, height: src.height) else { return nil }
        blit(src, d)
        return d
    }

    private func ensureAcc(_ count: Int, w: Int, h: Int) -> Bool {
        if acc.count != count || acc.first?.width != w || acc.first?.height != h {
            acc = (0..<count).compactMap { _ in try? metal.makeTexture(.rgba32Float, width: w, height: h) }
            flip = 0
            n = 0
        }
        return acc.count == count
    }

    private func temp(_ i: Int, _ w: Int, _ h: Int) -> MTLTexture? {
        while temps.count <= i {
            guard let t = try? metal.makeTexture(.bgra8Unorm, width: w, height: h) else { return nil }
            temps.append(t)
        }
        return temps[i]
    }

    /// Silueta de la persona (Vision). `owned`: copia propia que se puede guardar.
    private func mask(_ pb: CVPixelBuffer, still: Bool, owned: Bool = false) -> MTLTexture? {
        let req = still ? stillRequest : liveRequest
        try? VNImageRequestHandler(cvPixelBuffer: pb, orientation: .up).perform([req])
        guard let m = req.results?.first?.pixelBuffer else { return nil }
        let w = CVPixelBufferGetWidth(m), h = CVPixelBufferGetHeight(m)
        // La máscara es chica: se copia por CPU a una textura propia (el buffer de Vision se
        // reusa y no siempre sirve para Metal directo).
        let target: MTLTexture?
        if owned {
            target = sharedMask(w, h)
        } else {
            if liveMask?.width != w || liveMask?.height != h { liveMask = sharedMask(w, h) }
            target = liveMask
        }
        guard let target else { return nil }
        CVPixelBufferLockBaseAddress(m, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(m, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(m) else { return nil }
        let row = CVPixelBufferGetBytesPerRow(m)
        target.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: row)
        if owned {
            // Qué parte del cuadro es persona (para no "clonar" una silueta vacía).
            let p = base.assumingMemoryBound(to: UInt8.self)
            var on = 0, total = 0
            for y in stride(from: 0, to: h, by: 4) {
                for x in stride(from: 0, to: w, by: 4) { total += 1; if p[y * row + x] > 127 { on += 1 } }
            }
            lastMaskCoverage = Float(on) / Float(max(total, 1))
        }
        return target
    }

    private func sharedMask(_ w: Int, _ h: Int) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: w, height: h, mipmapped: false)
        d.usage = [.shaderRead]
        d.storageMode = .shared
        return metal.device.makeTexture(descriptor: d)
    }

    private func texture(_ pb: CVPixelBuffer, _ format: MTLPixelFormat) -> MTLTexture? {
        guard let cache else { return nil }
        var cv: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, format,
                                                  CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb), 0, &cv)
        return cv.flatMap(CVMetalTextureGetTexture)
    }

    private func newOutput(width w: Int, height h: Int) -> CVPixelBuffer? {
        if pool == nil || poolW != w || poolH != h {
            let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                        kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
                                        kCVPixelBufferMetalCompatibilityKey as String: true,
                                        kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
            pool = nil
            CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey as String: 6] as CFDictionary,
                                    attrs as CFDictionary, &pool)
            poolW = w; poolH = h
        }
        var out: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess else { return nil }
        return out
    }
}

/// Vlog de Xiaomi (VlogViewModel / FilmDream): une los clips en un solo video.
/// - Con música: como las plantillas de MIUI, los cortes caen en el pulso de la canción
///   (se detectan los golpes de la música), cada clip dura un número entero de pulsos,
///   la música va de fondo y el sonido de los clips queda bajo.
/// - Sin música: fundido cruzado de 0,5 s (la transición base de FilmDream).
/// La música de las plantillas de Xiaomi tiene derechos y no se puede incluir: se elige
/// una canción propia (archivo de audio).
///
/// Antes fallaba al exportar: el sonido de cada clip se insertaba completo encima del
/// fundido y la pista de audio quedaba más larga que el video, así que las
/// instrucciones de video no cubrían todo el tiempo y AVFoundation rechazaba la exportación.
enum VlogJoiner {
    static func join(_ clips: [URL], music: URL? = nil, completion: @escaping (URL?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let usable = clips.filter { AVURLAsset(url: $0).tracks(withMediaType: .video).first != nil }
            guard !usable.isEmpty else { completion(nil); return }
            if let music, let beats = BeatDetector.beats(in: music) {
                cutToBeat(usable, music: music, beats: beats, completion: completion)
            } else if usable.count == 1 {
                completion(usable[0])
            } else {
                crossfade(usable, completion: completion)
            }
        }
    }

    // MARK: Con música

    private static func cutToBeat(_ clips: [URL], music: URL, beats: BeatDetector.Result,
                                  completion: @escaping (URL?) -> Void) {
        let comp = AVMutableComposition()
        guard let video = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { completion(nil); return }
        let original = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        let period = beats.period
        var cursor = CMTime.zero
        var size = CGSize.zero
        var transform = CGAffineTransform.identity
        for url in clips {
            let asset = AVURLAsset(url: url)
            guard let vt = asset.tracks(withMediaType: .video).first else { continue }
            let total = CMTimeGetSeconds(vt.timeRange.duration)
            // Se saltea el arranque (el toque del obturador mueve el teléfono).
            let skip = total > 2 ? 0.3 : 0
            let avail = total - skip
            guard avail > 0.2 else { continue }
            // Hasta 8 pulsos por clip (cortes cortos, como las plantillas).
            var n = (avail / period).rounded(.down)
            n = min(max(n, 1), 8)
            let len = min(n * period, avail)
            let range = CMTimeRange(start: CMTime(seconds: skip, preferredTimescale: 600),
                                    duration: CMTime(seconds: len, preferredTimescale: 600))
            try? video.insertTimeRange(range, of: vt, at: cursor)
            if let at = asset.tracks(withMediaType: .audio).first {
                let ar = CMTimeRangeGetIntersection(range, otherRange: at.timeRange)
                if CMTimeCompare(ar.duration, .zero) > 0 { try? original?.insertTimeRange(ar, of: at, at: cursor) }
            }
            if size == .zero { size = vt.naturalSize; transform = vt.preferredTransform }
            cursor = CMTimeAdd(cursor, range.duration)
        }
        guard CMTimeCompare(cursor, .zero) > 0 else { completion(nil); return }
        video.preferredTransform = transform
        // Música desde el primer golpe, recortada al largo del video, con salida en fundido.
        let song = AVURLAsset(url: music)
        let mix = AVMutableAudioMix()
        var params: [AVMutableAudioMixInputParameters] = []
        if let mt = song.tracks(withMediaType: .audio).first,
           let musicTrack = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let start = CMTime(seconds: beats.firstBeat, preferredTimescale: 600)
            let avail = CMTimeSubtract(mt.timeRange.duration, start)
            let dur = CMTimeMinimum(cursor, avail)
            if CMTimeCompare(dur, .zero) > 0 {
                try? musicTrack.insertTimeRange(CMTimeRange(start: start, duration: dur), of: mt, at: .zero)
                let p = AVMutableAudioMixInputParameters(track: musicTrack)
                let fade = CMTimeMinimum(CMTime(seconds: 1.5, preferredTimescale: 600), dur)
                p.setVolume(1, at: .zero)
                p.setVolumeRamp(fromStartVolume: 1, toEndVolume: 0,
                                timeRange: CMTimeRange(start: CMTimeSubtract(dur, fade), duration: fade))
                params.append(p)
            }
        }
        if let original {
            let p = AVMutableAudioMixInputParameters(track: original)
            p.setVolume(params.isEmpty ? 1 : 0.3, at: .zero)
            params.append(p)
        }
        mix.inputParameters = params
        export(comp, videoComposition: nil, audioMix: mix, clips: clips, completion: completion)
    }

    // MARK: Sin música

    private static func crossfade(_ clips: [URL], completion: @escaping (URL?) -> Void) {
        let comp = AVMutableComposition()
        guard let v1 = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let v2 = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            completion(nil); return
        }
        // El sonido también va en dos pistas alternadas: insertarlo en una sola encima del
        // fundido corría todo lo que seguía y la composición quedaba más larga que el video.
        let a1 = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        let a2 = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        let fade = CMTime(value: 1, timescale: 2)
        var cursor = CMTime.zero
        var size = CGSize.zero
        var ranges: [(track: AVMutableCompositionTrack, audio: AVMutableCompositionTrack?, range: CMTimeRange)] = []
        for url in clips {
            let asset = AVURLAsset(url: url)
            guard let vt = asset.tracks(withMediaType: .video).first else { continue }
            let i = ranges.count
            let track = i % 2 == 0 ? v1 : v2
            let audio = i % 2 == 0 ? a1 : a2
            let dur = vt.timeRange.duration
            guard CMTimeGetSeconds(dur) > 1.1 || clips.count == 1 else { continue }
            try? track.insertTimeRange(CMTimeRange(start: vt.timeRange.start, duration: dur), of: vt, at: cursor)
            if let at = asset.tracks(withMediaType: .audio).first {
                let ar = CMTimeRangeGetIntersection(CMTimeRange(start: vt.timeRange.start, duration: dur),
                                                    otherRange: at.timeRange)
                if CMTimeCompare(ar.duration, .zero) > 0 { try? audio?.insertTimeRange(ar, of: at, at: cursor) }
            }
            if size == .zero { size = vt.naturalSize }
            ranges.append((track, audio, CMTimeRange(start: cursor, duration: dur)))
            cursor = CMTimeAdd(cursor, CMTimeSubtract(dur, fade))
        }
        guard !ranges.isEmpty, size != .zero else { completion(nil); return }
        let end = ranges.last!.range.end
        var instructions: [AVMutableVideoCompositionInstruction] = []
        let mix = AVMutableAudioMix()
        var audioParams: [AVMutableAudioMixInputParameters] = []
        for (i, r) in ranges.enumerated() {
            let soloStart = i == 0 ? CMTime.zero : CMTimeAdd(r.range.start, fade)
            let hasNext = i < ranges.count - 1
            let soloEnd = hasNext ? CMTimeSubtract(r.range.end, fade) : end
            if CMTimeCompare(soloEnd, soloStart) > 0 {
                let ins = AVMutableVideoCompositionInstruction()
                ins.timeRange = CMTimeRange(start: soloStart, end: soloEnd)
                ins.layerInstructions = [AVMutableVideoCompositionLayerInstruction(assetTrack: r.track)]
                instructions.append(ins)
            }
            if hasNext {
                let next = ranges[i + 1]
                let range = CMTimeRange(start: soloEnd, duration: fade)
                let ins = AVMutableVideoCompositionInstruction()
                ins.timeRange = range
                let out = AVMutableVideoCompositionLayerInstruction(assetTrack: r.track)
                out.setOpacityRamp(fromStartOpacity: 1, toEndOpacity: 0, timeRange: range)
                ins.layerInstructions = [out, AVMutableVideoCompositionLayerInstruction(assetTrack: next.track)]
                instructions.append(ins)
                if let a = r.audio {
                    let p = AVMutableAudioMixInputParameters(track: a)
                    p.setVolumeRamp(fromStartVolume: 1, toEndVolume: 0, timeRange: range)
                    audioParams.append(p)
                }
            }
        }
        mix.inputParameters = audioParams
        // Las instrucciones tienen que cubrir toda la composición, sin huecos.
        let total = comp.duration
        if let last = instructions.last, CMTimeCompare(last.timeRange.end, total) < 0 {
            last.timeRange = CMTimeRange(start: last.timeRange.start, end: total)
        }
        let vc = AVMutableVideoComposition()
        vc.renderSize = size
        vc.frameDuration = CMTime(value: 1, timescale: 30)
        vc.instructions = instructions
        export(comp, videoComposition: vc, audioMix: mix, clips: clips, completion: completion)
    }

    private static func export(_ comp: AVMutableComposition, videoComposition: AVVideoComposition?,
                               audioMix: AVAudioMix?, clips: [URL], completion: @escaping (URL?) -> Void) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vlog-\(UUID().uuidString).mov")
        let preset = AVAssetExportSession.exportPresets(compatibleWith: comp).contains(AVAssetExportPresetHEVCHighestQuality)
            ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality
        guard let export = AVAssetExportSession(asset: comp, presetName: preset) else { completion(nil); return }
        export.outputURL = url
        export.outputFileType = .mov
        export.videoComposition = videoComposition
        export.audioMix = audioMix
        export.exportAsynchronously {
            if export.status == .completed {
                clips.forEach { try? FileManager.default.removeItem(at: $0) }
                completion(url)
            } else {
                ShotLog.write("VLOG error al unir: \(export.error?.localizedDescription ?? "desconocido")")
                completion(nil)
            }
        }
    }
}

/// Pulso de una canción para los cortes del Vlog: envolvente de energía (golpes),
/// tempo por autocorrelación (60–180 BPM) y fase del primer golpe fuerte.
enum BeatDetector {
    struct Result {
        let period: Double
        let firstBeat: Double
    }

    static func beats(in url: URL) -> Result? {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let rate = 11025.0
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
            AVNumberOfChannelsKey: 1, AVSampleRateKey: rate,
        ])
        guard reader.canAdd(out) else { return nil }
        reader.add(out)
        // Hasta 90 s alcanzan para el tempo.
        reader.timeRange = CMTimeRange(start: .zero, duration: CMTimeMinimum(asset.duration, CMTime(seconds: 90, preferredTimescale: 600)))
        guard reader.startReading() else { return nil }
        let hop = 256
        var energy: [Float] = []
        var acc: Float = 0, count = 0
        while let sb = out.copyNextSampleBuffer(), let block = CMSampleBufferGetDataBuffer(sb) {
            var len = 0
            var ptr: UnsafeMutablePointer<Int8>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &len, totalLengthOut: nil,
                                              dataPointerOut: &ptr) == kCMBlockBufferNoErr, let ptr else { continue }
            let n = len / 4
            ptr.withMemoryRebound(to: Float.self, capacity: n) { f in
                for i in 0..<n {
                    acc += f[i] * f[i]
                    count += 1
                    if count == hop { energy.append(acc); acc = 0; count = 0 }
                }
            }
        }
        guard energy.count > 200 else { return nil }
        // Golpes: subida de la energía en escala logarítmica.
        let logE = energy.map { log10($0 + 1e-6) }
        var onset = [Float](repeating: 0, count: logE.count)
        for i in 1..<logE.count { onset[i] = max(logE[i] - logE[i - 1], 0) }
        let fps = rate / Double(hop)
        // Tempo: autocorrelación de la envolvente entre 60 y 180 BPM.
        let minLag = Int((fps * 60 / 180).rounded()), maxLag = Int((fps * 60 / 60).rounded())
        var bestLag = 0
        var best: Float = 0
        for lag in minLag...maxLag where lag < onset.count / 2 {
            var sum: Float = 0
            for i in lag..<onset.count { sum += onset[i] * onset[i - lag] }
            // Leve preferencia por tempos cercanos a 120 BPM (como hacen los detectores de pulso).
            let bpm = 60 * fps / Double(lag)
            let w = Float(exp(-pow(log2(bpm / 120), 2) / 2))
            if sum * w > best { best = sum * w; bestLag = lag }
        }
        guard bestLag > 0 else { return nil }
        // Fase: el desplazamiento dentro de un período que junta más golpes, desde el primer segundo útil.
        var bestPhase = 0
        var phaseScore: Float = -1
        for ph in 0..<bestLag {
            var sum: Float = 0
            var i = ph
            while i < onset.count { sum += onset[i]; i += bestLag }
            if sum > phaseScore { phaseScore = sum; bestPhase = ph }
        }
        return Result(period: Double(bestLag) / fps, firstBeat: Double(bestPhase) / fps)
    }
}

/// Video doble (dualvideo/DualVideoRecordModule de Xiaomi): cámara de atrás y frontal a la
/// vez con AVCaptureMultiCamSession; la frontal va en un recuadro arriba a la derecha.
final class DualVideoController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
                                 AVCaptureAudioDataOutputSampleBufferDelegate {
    static var isSupported: Bool { AVCaptureMultiCamSession.isMultiCamSupported }

    let session = AVCaptureMultiCamSession()
    let sink = DollyPreviewSink()
    private let queue = DispatchQueue(label: "dualvideo", qos: .userInitiated)
    private let backOut = AVCaptureVideoDataOutput()
    private let frontOut = AVCaptureVideoDataOutput()
    private let audioOut = AVCaptureAudioDataOutput()
    private let ci = CIContext()
    private let lock = NSLock()
    private var lastFront: CIImage?
    private var recorder: FrameRecorder?
    private var pool: CVPixelBufferPool?
    private var size = CGSize.zero
    private let hevc: Bool

    init(hevc: Bool) {
        self.hevc = hevc
        super.init()
    }

    func start(_ done: @escaping (String?) -> Void) {
        queue.async {
            do {
                try self.configure()
                self.session.startRunning()
                done(nil)
            } catch {
                done(error.localizedDescription)
            }
        }
    }

    func stop(_ done: @escaping () -> Void) {
        sink.clear()
        queue.async {
            self.session.stopRunning()
            done()
        }
    }

    private func configure() throws {
        guard Self.isSupported,
              let back = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let front = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) else {
            throw CameraError.recording("este iPhone no graba con dos cámaras a la vez")
        }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        for (dev, out, pos) in [(back, backOut, AVCaptureDevice.Position.back), (front, frontOut, .front)] {
            pickMultiCamFormat(dev)
            let input = try AVCaptureDeviceInput(device: dev)
            guard session.canAddInput(input) else { throw CameraError.recording("no se pudo abrir la cámara") }
            session.addInputWithNoConnections(input)
            out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            out.alwaysDiscardsLateVideoFrames = true
            out.setSampleBufferDelegate(self, queue: queue)
            guard session.canAddOutput(out) else { throw CameraError.recording("no se pudo agregar la salida") }
            session.addOutputWithNoConnections(out)
            guard let port = input.ports(for: .video, sourceDeviceType: dev.deviceType, sourceDevicePosition: pos).first
            else { throw CameraError.recording("sin puerto de video") }
            let conn = AVCaptureConnection(inputPorts: [port], output: out)
            guard session.canAddConnection(conn) else { throw CameraError.recording("sin conexión de video") }
            session.addConnection(conn)
            if #available(iOS 17.0, *) {
                if conn.isVideoRotationAngleSupported(90) { conn.videoRotationAngle = 90 }
            } else if conn.isVideoOrientationSupported {
                conn.videoOrientation = .portrait
            }
            if pos == .front, conn.isVideoMirroringSupported {
                conn.automaticallyAdjustsVideoMirroring = false
                conn.isVideoMirrored = true
            }
        }
        if let mic = AVCaptureDevice.default(for: .audio), let micIn = try? AVCaptureDeviceInput(device: mic),
           session.canAddInput(micIn) {
            session.addInput(micIn)
            audioOut.setSampleBufferDelegate(self, queue: queue)
            if session.canAddOutput(audioOut) { session.addOutput(audioOut) }
        }
    }

    /// Formato con multicámara, ≤ 1920 de ancho y 30 fps.
    private func pickMultiCamFormat(_ dev: AVCaptureDevice) {
        let f = dev.formats.filter { f in
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return f.isMultiCamSupported && d.width <= 1920
                && f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 30 }
        }.max { CMVideoFormatDescriptionGetDimensions($0.formatDescription).width
            < CMVideoFormatDescriptionGetDimensions($1.formatDescription).width }
        guard let f, (try? dev.lockForConfiguration()) != nil else { return }
        dev.activeFormat = f
        dev.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
        dev.unlockForConfiguration()
    }

    var isRecording: Bool { lock.lock(); defer { lock.unlock() }; return recorder != nil }

    func startRecording() {
        lock.lock(); defer { lock.unlock() }
        guard recorder == nil, size != .zero else { return }
        recorder = try? FrameRecorder(width: Int(size.width), height: Int(size.height), hevc: hevc, withAudio: true)
    }

    func stopRecording(_ completion: @escaping (URL?) -> Void) {
        lock.lock(); let r = recorder; recorder = nil; lock.unlock()
        guard let r else { completion(nil); return }
        r.finish(completion)
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        if output === audioOut {
            lock.lock(); recorder?.appendAudio(sampleBuffer); lock.unlock()
            return
        }
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        if output === frontOut {
            lock.lock(); lastFront = CIImage(cvPixelBuffer: pb); lock.unlock()
            return
        }
        let back = CIImage(cvPixelBuffer: pb)
        let W = back.extent.width, H = back.extent.height
        lock.lock()
        let front = lastFront
        if size != back.extent.size || pool == nil {
            size = back.extent.size
            let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                        kCVPixelBufferWidthKey as String: Int(W), kCVPixelBufferHeightKey as String: Int(H),
                                        kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
            pool = nil
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        }
        let pool = self.pool
        lock.unlock()
        var image = back
        if let front {
            // Recuadro de 1/3 del ancho, arriba a la derecha (origen de Core Image abajo a la izquierda).
            let s = (W / 3) / front.extent.width
            let fw = front.extent.width * s, fh = front.extent.height * s
            let m = W * 0.04
            let pip = front.transformed(by: CGAffineTransform(scaleX: s, y: s))
                .transformed(by: CGAffineTransform(translationX: W - fw - m, y: H - fh - m * 2))
            image = pip.composited(over: back)
        }
        var out: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let out else { return }
        ci.render(image, to: out)
        let t = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        sink.show(out, at: t)
        lock.lock(); recorder?.append(out, at: t); lock.unlock()
    }
}
