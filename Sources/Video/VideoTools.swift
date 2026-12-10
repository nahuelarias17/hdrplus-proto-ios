import VideoToolbox
import simd
import AVFoundation
import CoreVideo
import Metal

/// Cámara lenta y paneo cinemático: el archivo grabado a 120/240/60 fps se
/// estira en el tiempo y se exporta a 30 fps reales, como guarda GCam.
enum VideoRetimer {
    static func slowDown(_ url: URL, factor: Double, completion: @escaping (Result<URL, Error>) -> Void) {
        let asset = AVURLAsset(url: url)
        let comp = AVMutableComposition()
        let range = CMTimeRange(start: .zero, duration: asset.duration)
        do {
            for track in asset.tracks {
                guard let t = comp.addMutableTrack(withMediaType: track.mediaType,
                                                   preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
                try t.insertTimeRange(range, of: track, at: .zero)
                t.preferredTransform = track.preferredTransform
            }
        } catch {
            completion(.failure(error))
            return
        }
        comp.scaleTimeRange(range, toDuration: CMTimeMultiplyByFloat64(asset.duration, multiplier: factor))
        let out = url.deletingLastPathComponent().appendingPathComponent("lento-\(UUID().uuidString).mov")
        guard let export = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetHEVCHighestQuality)
                ?? AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetHighestQuality) else {
            completion(.failure(CameraError.recording("no se pudo exportar")))
            return
        }
        export.outputURL = out
        export.outputFileType = .mov
        let vc = AVMutableVideoComposition(propertiesOf: comp)
        vc.frameDuration = CMTime(value: 1, timescale: 30)
        export.videoComposition = vc
        export.exportAsynchronously {
            try? FileManager.default.removeItem(at: url)
            if export.status == .completed { completion(.success(out)) }
            else { completion(.failure(export.error ?? CameraError.recording("exportación fallida"))) }
        }
    }
}

/// Formato del video (16:9 → 4:3, 1:1 o 2,39:1): recorte centrado al guardar,
/// respetando la orientación de la toma.
enum VideoCropper {
    static func crop(_ url: URL, ratio: CGFloat, hevc: Bool, completion: @escaping (Result<URL, Error>) -> Void) {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .video).first else { completion(.success(url)); return }
        let t = track.preferredTransform
        let shown = CGRect(origin: .zero, size: track.naturalSize).applying(t)
        let w = abs(shown.width), h = abs(shown.height)
        let long = max(w, h), short = min(w, h)
        var newLong = long, newShort = short
        if long / short > ratio { newLong = short * ratio } else { newShort = long / ratio }
        func even(_ v: CGFloat) -> CGFloat { CGFloat(Int(v) / 2 * 2) }
        let cw = even(w >= h ? newLong : newShort), ch = even(w >= h ? newShort : newLong)
        let x = (w - cw) / 2, y = (h - ch) / 2
        let comp = AVMutableVideoComposition()
        comp.renderSize = CGSize(width: cw, height: ch)
        let fps = max(track.nominalFrameRate.rounded(), 1)
        comp.frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        let ins = AVMutableVideoCompositionInstruction()
        ins.timeRange = CMTimeRange(start: .zero, duration: asset.duration)
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        layer.setTransform(t.concatenating(CGAffineTransform(translationX: -shown.minX - x, y: -shown.minY - y)),
                           at: .zero)
        ins.layerInstructions = [layer]
        comp.instructions = [ins]
        let out = url.deletingLastPathComponent().appendingPathComponent("formato-\(UUID().uuidString).mov")
        guard let export = AVAssetExportSession(asset: asset, presetName: hevc ? AVAssetExportPresetHEVCHighestQuality
                                                : AVAssetExportPresetHighestQuality) else {
            completion(.failure(CameraError.recording("no se pudo recortar")))
            return
        }
        export.outputURL = out
        export.outputFileType = .mov
        export.videoComposition = comp
        export.exportAsynchronously {
            if export.status == .completed {
                try? FileManager.default.removeItem(at: url)
                completion(.success(out))
            } else {
                completion(.failure(export.error ?? CameraError.recording("recorte fallido")))
            }
        }
    }
}

/// Escritor de video cuadro a cuadro (timelapse y video nocturno).
final class FrameRecorder {
    let url: URL
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let audio: AVAssetWriterInput?
    let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private var started = false
    private var startTime = CMTime.zero

    init(width: Int, height: Int, hevc: Bool, withAudio: Bool, bitrate: Int = 0, stereo: Bool = false,
         hlg: Bool = false) throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("frames-\(UUID().uuidString).mov")
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        var video: [String: Any] = [
            AVVideoCodecKey: hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        var compression: [String: Any] = [:]
        if bitrate > 0 { compression[AVVideoAverageBitRateKey] = bitrate * 1_000_000 }
        if hlg {
            // HDR: HEVC Main10, BT.2020 + HLG (como el video HDR de Pixel y del iPhone).
            video[AVVideoCodecKey] = AVVideoCodecType.hevc
            compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String
            video[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020,
            ]
        }
        if !compression.isEmpty { video[AVVideoCompressionPropertiesKey] = compression }
        // Ajustes que el codificador no acepta tiran una excepción (cierre de la app): validar antes.
        guard writer.canApply(outputSettings: video, forMediaType: .video) else { throw RecorderError.unsupportedSettings }
        input = AVAssetWriterInput(mediaType: .video, outputSettings: video)
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String:
                hlg ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        guard writer.canAdd(input) else { throw RecorderError.unsupportedSettings }
        writer.add(input)
        if withAudio {
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: stereo ? 2 : 1,
                AVSampleRateKey: stereo ? 48_000 : 44_100, AVEncoderBitRateKey: stereo ? 256_000 : 96_000,
            ])
            a.expectsMediaDataInRealTime = true
            if writer.canAdd(a) { writer.add(a); audio = a } else { audio = nil }
        } else {
            audio = nil
        }
    }

    /// Arranca la escritura. Hay que llamarlo antes de pedir buffers a
    /// `adaptor.pixelBufferPool`: el pool es nil hasta startWriting().
    @discardableResult
    func begin(at time: CMTime) -> Bool {
        if started { return true }
        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: time)
        startTime = time
        started = true
        return true
    }

    func append(_ buffer: CVPixelBuffer, at time: CMTime) {
        guard begin(at: time) else { return }
        if input.isReadyForMoreMediaData { adaptor.append(buffer, withPresentationTime: time) }
    }

    func appendAudio(_ sample: CMSampleBuffer) {
        guard started, let audio, audio.isReadyForMoreMediaData,
              CMSampleBufferGetPresentationTimeStamp(sample) >= startTime else { return }
        audio.append(sample)
    }

    func finish(_ completion: @escaping (URL?) -> Void) {
        guard started else { completion(nil); return }
        input.markAsFinished()
        audio?.markAsFinished()
        writer.finishWriting { [writer, url] in
            completion(writer.status == .completed ? url : nil)
        }
    }
}

struct NightVideoParams {
    var temporal: Float
    var gain: Float
    var noise: Float
    var first: UInt32
}

/// Video nocturno (VIDEO_NIGHT_SIGHT) y timelapse: reciben los frames de la
/// cámara y escriben el archivo. El nocturno pasa cada frame por `night_video`.
enum RecorderError: Error { case unsupportedSettings }

struct LLVLevelParams {
    var sigma2: Float
    var sigma2uv: Float
    var minCur: Float
    var minCurUV: Float
    var boost: Float
    var first: UInt32
}

struct LLVOutParams { var gain: Float }

struct PixelBokehParams {
    var maxRadius: Float
    var samples: UInt32
}

struct PixelHDRParams {
    var bvMix: Float
    var hasCurve: UInt32
}

struct DollyParams {
    var zoom: Float
    var flip: UInt32
    var band: Float
    var center: SIMD2<Float>
}

final class FrameModeRecorder {
    enum Kind { case timelapse(Int), night, magicZoom(MagicZoomTracker, flip: Bool), pixelHDR,
                pixelStable(PixelEIS), pixelBokeh(PixelBokehLive) }

    private var withAudio: Bool {
        switch kind {
        case .night, .magicZoom, .pixelHDR, .pixelStable, .pixelBokeh: return true
        case .timelapse: return false
        }
    }
    private var lastPTS: CMTime?
    /// Cada cuadro ya procesado (vista previa del Zoom mágico). Cola de video.
    var onOutput: ((CVPixelBuffer, CMTime) -> Void)?
    /// Franjas de cine del Zoom mágico (2.39:1 dentro de 16:9), como Xiaomi.
    var cinemaBand: Float = Float((16.0 / 9.0) / 2.39)
    /// Zoom mágico: orientación esperada de los cuadros (la rotación de la conexión cambia
    /// en vivo; los primeros cuadros pueden venir todavía con la anterior).
    var expectPortrait: Bool?

    private let kind: Kind
    private let metal: MetalContext
    private var tuning: Tuning
    /// Solo visor (Video nocturno antes de grabar): procesa y muestra, no graba.
    var previewOnly = false
    private var previewPool: CVPixelBufferPool?
    private var previewSize = (0, 0)
    private let hevc: Bool
    private let bitrate: Int
    private let stereo: Bool
    private var recorder: FrameRecorder?
    private var cache: CVMetalTextureCache?
    private var history: [MTLTexture] = []
    private var frameIndex = 0
    private var written = 0
    private let lock = NSLock()
    private var stopping = false

    init(kind: Kind, metal: MetalContext, tuning: Tuning, hevc: Bool, bitrate: Int = 0, stereo: Bool = false) {
        self.kind = kind
        self.metal = metal
        self.tuning = tuning
        self.hevc = hevc
        self.bitrate = bitrate
        self.stereo = stereo
        CVMetalTextureCacheCreate(nil, nil, metal.device, nil, &cache)
    }

    /// Se llama en la cola de frames de la cámara.
    func handle(_ sample: CMSampleBuffer) {
        lock.lock(); defer { lock.unlock() }
        guard !stopping, let pb = CMSampleBufferGetImageBuffer(sample) else { return }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        if previewOnly {
            // El visor del Video nocturno muestra el resultado real (antes se veía la cámara
            // cruda y no se notaba ninguna diferencia hasta ver el archivo).
            guard case .night = kind, CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_32BGRA else { return }
            frameIndex += 1
            if let out = processNight(pb, width: w, height: h, pool: makePreviewPool(w, h)) {
                onOutput?(out, CMSampleBufferGetPresentationTimeStamp(sample))
            }
            return
        }
        var outW = w, outH = h
        if case .magicZoom = kind, max(w, h) > 2000 { outW = w / 2; outH = h / 2 }   // 4K → 1080p
        if recorder == nil, let p = expectPortrait, (h > w) != p { return }
        if recorder == nil {
            var isHLG = false
            if case .pixelHDR = kind { isHLG = true }
            recorder = try? FrameRecorder(width: outW, height: outH, hevc: hevc, withAudio: withAudio,
                                          bitrate: bitrate, stereo: stereo, hlg: isHLG)
        }
        guard let recorder else { return }
        frameIndex += 1
        switch kind {
        case .timelapse(let speed):
            guard (frameIndex - 1) % max(speed, 1) == 0 else { return }
            recorder.append(pb, at: CMTime(value: CMTimeValue(written), timescale: 30))
            written += 1
        case .magicZoom(let tracker, let flip):
            let t = CMSampleBufferGetPresentationTimeStamp(sample)
            let dt = lastPTS.map { CGFloat(CMTimeGetSeconds(CMTimeSubtract(t, $0))) } ?? 1.0 / 60
            lastPTS = t
            guard recorder.begin(at: t) else { return }
            let cut = tracker.nextCut(for: pb, dt: dt)
            if let out = renderDolly(pb, cut: cut, flip: flip, width: outW, height: outH,
                                     pool: recorder.adaptor.pixelBufferPool) {
                recorder.append(out, at: t)
                onOutput?(out, t)
                written += 1
            }
        case .pixelHDR:
            let t = CMSampleBufferGetPresentationTimeStamp(sample)
            guard recorder.begin(at: t) else { return }
            if let out = processPixelHDR(pb, width: w, height: h, pool: recorder.adaptor.pixelBufferPool) {
                recorder.append(out, at: t)
                written += 1
            }
        case .pixelStable(let eis):
            let t = CMSampleBufferGetPresentationTimeStamp(sample)
            guard recorder.begin(at: t), let copy = copyFrame(pb) else { return }
            pending.append((copy, t))
            // Anticipación de Pixel: el cuadro sale cuando ya llegaron los N siguientes.
            while pending.count > PixelEIS.lookahead { emitStable(eis, recorder: recorder) }
        case .pixelBokeh(let live):
            let t = CMSampleBufferGetPresentationTimeStamp(sample)
            guard recorder.begin(at: t) else { return }
            if let out = live.render(pb, pool: recorder.adaptor.pixelBufferPool) {
                recorder.append(out, at: t)
                onOutput?(out, t)
                written += 1
            }
        case .night:
            let t = CMSampleBufferGetPresentationTimeStamp(sample)
            guard recorder.begin(at: t) else { return }
            if let out = processNight(pb, width: w, height: h, pool: recorder.adaptor.pixelBufferPool) {
                recorder.append(out, at: t)
                onOutput?(out, t)
                written += 1
            }
        }
    }

    func handleAudio(_ sample: CMSampleBuffer) {
        lock.lock(); defer { lock.unlock() }
        if withAudio, !stopping { recorder?.appendAudio(sample) }
    }

    var framesWritten: Int { lock.lock(); defer { lock.unlock() }; return written }

    /// Brillo del Video nocturno cambiado en vivo.
    func update(tuning t: Tuning) {
        lock.lock(); tuning = t; lock.unlock()
    }

    private func makePreviewPool(_ w: Int, _ h: Int) -> CVPixelBufferPool? {
        if previewPool == nil || previewSize != (w, h) {
            let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                        kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
                                        kCVPixelBufferMetalCompatibilityKey as String: true,
                                        kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]]
            previewPool = nil
            CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey as String: 4] as CFDictionary,
                                    attrs as CFDictionary, &previewPool)
            previewSize = (w, h)
        }
        return previewPool
    }

    func stop(_ completion: @escaping (URL?) -> Void) {
        lock.lock()
        stopping = true
        let r = recorder
        if case .pixelStable(let eis) = kind, let r {
            while !pending.isEmpty { emitStable(eis, recorder: r) }
            eis.stop()
        }
        lock.unlock()
        guard let r else { completion(nil); return }
        r.finish(completion)
    }

    /// Zoom mágico: YUV 4:2:0 de la cámara → recorte con zoom continuo → BGRA de salida.
    private func renderDolly(_ pb: CVPixelBuffer, cut: DollyCut, flip: Bool, width: Int, height: Int,
                             pool: CVPixelBufferPool?) -> CVPixelBuffer? {
        guard let pool, let cache, CVPixelBufferGetPlaneCount(pb) >= 2 else { return nil }
        let yw = CVPixelBufferGetWidthOfPlane(pb, 0), yh = CVPixelBufferGetHeightOfPlane(pb, 0)
        let cw = CVPixelBufferGetWidthOfPlane(pb, 1), ch = CVPixelBufferGetHeightOfPlane(pb, 1)
        var yTex: CVMetalTexture?, cTex: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .r8Unorm, yw, yh, 0, &yTex)
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .rg8Unorm, cw, ch, 1, &cTex)
        var outPB: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outPB)
        guard let luma = yTex.flatMap(CVMetalTextureGetTexture), let chroma = cTex.flatMap(CVMetalTextureGetTexture),
              let outPB, let dst = texture(outPB, w: width, h: height),
              let cb = metal.queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return nil }
        var p = DollyParams(zoom: Float(max(cut.zoom, 1)), flip: flip ? 1 : 0, band: cinemaBand,
                            center: SIMD2(Float(cut.center.x), Float(cut.center.y)))
        enc.setTexture(luma, index: 0)
        enc.setTexture(chroma, index: 1)
        enc.setTexture(dst, index: 2)
        enc.setBytes(&p, length: MemoryLayout<DollyParams>.stride, index: 0)
        metal.dispatch(enc, "dolly_yuv", width: width, height: height)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        return outPB
    }

    /// BV de la escena (APEX) del cuadro actual; lo da la cámara.
    var brightnessValue: (() -> Float)?
    /// Curvas de tono HLG de Pixel (pack local): 4 × 129.
    private lazy var pixelCurve: [Float]? = {
        guard let u = GCamPack.url(for: .pixelHlgTone), let d = try? Data(contentsOf: u),
              d.count == 4 * 129 * 4 else { return nil }
        return d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }()

    private func planeTexture(_ pb: CVPixelBuffer, plane: Int, format: MTLPixelFormat) -> MTLTexture? {
        guard let cache else { return nil }
        var cv: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, format,
                                                  CVPixelBufferGetWidthOfPlane(pb, plane),
                                                  CVPixelBufferGetHeightOfPlane(pb, plane), plane, &cv)
        return cv.flatMap(CVMetalTextureGetTexture)
    }

    /// Video HDR Pixel: Apple Log 10 bits → HLG con la curva de Pixel (shader pixel_hdr_video).
    private func processPixelHDR(_ pb: CVPixelBuffer, width w: Int, height h: Int,
                                 pool: CVPixelBufferPool?) -> CVPixelBuffer? {
        guard let pool, CVPixelBufferGetPlaneCount(pb) == 2,
              CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange else { return nil }
        var outPB: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outPB)
        guard let outPB,
              let sy = planeTexture(pb, plane: 0, format: .r16Unorm),
              let sc = planeTexture(pb, plane: 1, format: .rg16Unorm),
              let dy = planeTexture(outPB, plane: 0, format: .r16Unorm),
              let dc = planeTexture(outPB, plane: 1, format: .rg16Unorm) else { return nil }
        // Árbol de tuning de Pixel: nodos BV ≤ −1 y BV ≥ 5, interpolado en el medio.
        let bv = brightnessValue?() ?? 5
        var p = PixelHDRParams(bvMix: min(max((bv + 1) / 6, 0), 1), hasCurve: pixelCurve == nil ? 0 : 1)
        var lut = pixelCurve ?? [Float](repeating: 0, count: 4 * 129)
        guard let cb = metal.queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return nil }
        enc.setTexture(sy, index: 0)
        enc.setTexture(sc, index: 1)
        enc.setTexture(dy, index: 2)
        enc.setTexture(dc, index: 3)
        enc.setBytes(&p, length: MemoryLayout<PixelHDRParams>.stride, index: 0)
        enc.setBytes(&lut, length: lut.count * 4, index: 1)
        metal.dispatch(enc, "pixel_hdr_video", width: sc.width, height: sc.height)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        CVBufferPropagateAttachments(pb, outPB)
        CVBufferSetAttachment(outPB, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(outPB, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_2100_HLG, .shouldPropagate)
        CVBufferSetAttachment(outPB, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        return outPB
    }

    // MARK: - Estabilización de Pixel

    private var pending: [(pb: CVPixelBuffer, t: CMTime)] = []
    private var copyPool: CVPixelBufferPool?

    /// Copia del cuadro (la cámara solo presta unos pocos buffers y hay que guardar N+1).
    private func copyFrame(_ pb: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        if copyPool == nil {
            let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                        kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
                                        kCVPixelBufferMetalCompatibilityKey as String: true,
                                        kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
            CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey as String: PixelEIS.lookahead + 3] as CFDictionary,
                                    attrs as CFDictionary, &copyPool)
        }
        var out: CVPixelBuffer?
        guard let copyPool, CVPixelBufferPoolCreatePixelBuffer(nil, copyPool, &out) == kCVReturnSuccess, let out else { return nil }
        CVPixelBufferLockBaseAddress(pb, .readOnly); CVPixelBufferLockBaseAddress(out, [])
        defer { CVPixelBufferUnlockBaseAddress(out, []); CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let s = CVPixelBufferGetBaseAddress(pb), let d = CVPixelBufferGetBaseAddress(out) else { return nil }
        let sr = CVPixelBufferGetBytesPerRow(pb), dr = CVPixelBufferGetBytesPerRow(out)
        for y in 0..<h { memcpy(d + y * dr, s + y * sr, min(sr, dr)) }
        CVBufferPropagateAttachments(pb, out)
        return out
    }

    private func emitStable(_ eis: PixelEIS, recorder: FrameRecorder) {
        let (pb, t) = pending.removeFirst()
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let secs = CMTimeGetSeconds(t)
        guard let real = eis.orientation(at: secs) else { recorder.append(pb, at: t); written += 1; return }
        let future = pending.compactMap { eis.orientation(at: CMTimeGetSeconds($0.t)) }
        let virt = eis.filter(real: real, future: future, width: w, height: h)
        let G = eis.warp(virtual: virt, real: real, width: w, height: h)
        var g = simd_float3x3(SIMD3<Float>(G.columns.0), SIMD3<Float>(G.columns.1), SIMD3<Float>(G.columns.2))
        var outPB: CVPixelBuffer?
        if let pool = recorder.adaptor.pixelBufferPool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outPB) }
        guard let outPB, let src = texture(pb, w: w, h: h), let dst = texture(outPB, w: w, h: h),
              let cb = metal.queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return }
        enc.setTexture(src, index: 0)
        enc.setTexture(dst, index: 1)
        enc.setBytes(&g, length: MemoryLayout<simd_float3x3>.stride, index: 0)
        metal.dispatch(enc, "pixel_eis_warp", width: w, height: h)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        recorder.append(outPB, at: t)
        written += 1
    }

    // MARK: - Desenfoque de video de Pixel

    private func texture(_ pb: CVPixelBuffer, w: Int, h: Int) -> MTLTexture? {
        guard let cache else { return nil }
        var cv: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm, w, h, 0, &cv)
        return cv.flatMap(CVMetalTextureGetTexture)
    }

    // MARK: - Video nocturno de Pixel (LLV)

    /// ISO actual de la cámara (la "ganancia" del árbol de LLV).
    var isoValue: (() -> Float)?
    private var llvCur: [MTLTexture] = []
    private var llvOut: [[MTLTexture]] = []      // dos juegos (anterior / actual)
    private var llvFirst = true

    /// Defaults de LLV de Pixel 10 (lib_llv_node, FUN_00bcb6c8): 3 niveles.
    private static let llvNoiseVar: Float = 1024
    private static let llvNoiseMin: [Float] = [0.35, 0.15, 0.1]
    private static let llvNoiseDelta: [Float] = [0.65, 0.35, 0.4]
    private static let llvNoiseUV: Float = 0.25
    private static let llvMinCur: Float = 0.3, llvMinCurUV: Float = 0.2
    private static let llvBoost: Float = 1.15
    private static let llvBoostScale: [Float] = [1, 0.95, 0.875]

    private func processNight(_ pb: CVPixelBuffer, width w: Int, height h: Int,
                              pool: CVPixelBufferPool?) -> CVPixelBuffer? {
        guard let pool, let src = texture(pb, w: w, h: h) else { return nil }
        var outPB: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outPB)
        guard let outPB, let dst = texture(outPB, w: w, h: h) else { return nil }
        let sizes = [(w, h), ((w + 1) / 2, (h + 1) / 2), ((w + 3) / 4, (h + 3) / 4)]
        if llvCur.count != 3 || llvCur[0].width != w || llvCur[0].height != h {
            func make(_ s: (Int, Int)) -> MTLTexture? { try? metal.makeTexture(.rgba16Float, width: s.0, height: s.1) }
            llvCur = sizes.compactMap(make)
            llvOut = (0..<2).map { _ in sizes.compactMap(make) }
            guard llvCur.count == 3, llvOut.allSatisfy({ $0.count == 3 }) else { return nil }
            llvFirst = true
        }
        let prev = llvOut[frameIndex % 2], out = llvOut[(frameIndex + 1) % 2]
        // Ganancia normalizada 0…1 por ISO (100 → 0, 3200 → 1): noise_factor = min + delta·g.
        let iso = isoValue?() ?? 800
        let g = min(max(log2(iso / 100) / 5, 0), 1)
        func params(_ l: Int) -> LLVLevelParams {
            let f = Self.llvNoiseMin[l] + Self.llvNoiseDelta[l] * g
            let s2 = Self.llvNoiseVar * f / (1023 * 1023)
            return LLVLevelParams(sigma2: s2, sigma2uv: s2 * Self.llvNoiseUV, minCur: Self.llvMinCur,
                                  minCurUV: Self.llvMinCurUV, boost: Self.llvBoost * Self.llvBoostScale[l],
                                  first: llvFirst ? 1 : 0)
        }
        guard let cb = metal.queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return nil }
        enc.setTexture(src, index: 0); enc.setTexture(llvCur[0], index: 1)
        metal.dispatch(enc, "llv_to_ycc", width: w, height: h)
        for l in 1..<3 {
            enc.setTexture(llvCur[l - 1], index: 0); enc.setTexture(llvCur[l], index: 1)
            metal.dispatch(enc, "llv_down", width: sizes[l].0, height: sizes[l].1)
        }
        var p2 = params(2)
        enc.setTexture(llvCur[2], index: 0); enc.setTexture(prev[2], index: 1); enc.setTexture(out[2], index: 2)
        enc.setBytes(&p2, length: MemoryLayout<LLVLevelParams>.stride, index: 0)
        metal.dispatch(enc, "llv_base", width: sizes[2].0, height: sizes[2].1)
        for l in stride(from: 1, through: 0, by: -1) {
            var p = params(l)
            enc.setTexture(llvCur[l], index: 0); enc.setTexture(llvCur[l + 1], index: 1)
            enc.setTexture(prev[l], index: 2); enc.setTexture(prev[l + 1], index: 3)
            enc.setTexture(out[l + 1], index: 4); enc.setTexture(out[l], index: 5)
            enc.setBytes(&p, length: MemoryLayout<LLVLevelParams>.stride, index: 0)
            metal.dispatch(enc, "llv_level", width: sizes[l].0, height: sizes[l].1)
        }
        var op = LLVOutParams(gain: tuning.nightVideoGain)
        enc.setTexture(out[0], index: 0); enc.setTexture(dst, index: 1)
        enc.setBytes(&op, length: MemoryLayout<LLVOutParams>.stride, index: 0)
        metal.dispatch(enc, "llv_out", width: w, height: h)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        llvFirst = false
        return outPB
    }
}
