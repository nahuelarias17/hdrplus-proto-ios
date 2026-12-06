import CoreImage
import Metal
import UniformTypeIdentifiers

struct MergeParams {
    var width: UInt32
    var height: UInt32
    var tileSize: UInt32
    var gridW: UInt32
    var gridH: UInt32
    var frameWeight: Float
    var robustness: Float
    var shot: Float
    var read: Float
    var sigmaSpatial: Float
}

struct DenoiseParams {
    var shot: Float
    var read: Float
    var lumaStrength: Float
    var coarseStrength: Float
    var revert: Float
    var chromaMultiplier: Float
}

struct ToneParams {
    var gain: Float
    var whitePoint: Float
    var shadowLift: Float
    var saturation: Float
}

struct SharpenParams {
    var strength: Float
    var threshold: Float
}

struct PipelineReport {
    var frames = 0
    var baseIndex = 0
    var baseScores: [Float] = []
    var snrBase: Float = 0
    var snrMerged: Float = 0
    var kernelSigma: Float = 0
    var restoreGain: Float = 1
    var partialBurstEV: Float = 0
    var seconds: Double = 0

    var summary: String {
        String(format: "%d frames · base #%d · SNR %.1f → %.1f · σ %.2f · ganancia ×%.2f · %.1f s",
               frames, baseIndex, snrBase, snrMerged, kernelSigma, restoreGain, seconds)
    }
}

/// Núcleo HDR+: base más nítido → alinear cada frame contra el base →
/// merge robusto → denoise → tone mapping → sharpen → HEIC.
final class HDRPlusPipeline {
    let metal: MetalContext
    let decoder: RawDecoder
    var tuning: Tuning

    init(tuning: Tuning) throws {
        metal = try MetalContext()
        decoder = RawDecoder(metal: metal)
        self.tuning = tuning
    }

    func process(_ burst: CapturedBurst,
                 progress: @escaping (String) -> Void) throws -> (heic: Data, report: PipelineReport) {
        let start = Date()
        var report = PipelineReport()
        let frames = burst.frames
        guard !frames.isEmpty else { throw CameraError.noFrames }
        report.frames = frames.count

        // 1. Frame base.
        progress("Eligiendo frame base…")
        let sel = BaseFrameSelector.select(frames: frames, decoder: decoder,
                                           candidates: tuning.numBaseFrameCandidates)
        report.baseIndex = sel.index
        report.baseScores = sel.scores
        let base = frames[sel.index]

        // 2. Ruido y SNR (GCam EstimateSnr, MAPA 5.6).
        let g = max(base.analogGain, 1)
        let shot = tuning.noise.ks * g + tuning.noise.os
        let read = tuning.noise.kr2 * g * g + tuning.noise.kr
        report.snrBase = tuning.noise.snr(analogGain: g)

        // 3. Base decodificado + pirámide.
        progress("Decodificando base…")
        let refTex = try decoder.decode(base.dng)
        let width = refTex.width, height = refTex.height
        let aligner = try Aligner(metal: metal, tileSize: tuning.alignTileSize, radius: tuning.alignSearchRadius)
        guard let cbRef = metal.queue.makeCommandBuffer() else { throw PipelineError.allocation("command buffer") }
        let refPyr = try aligner.buildPyramid(from: refTex, commandBuffer: cbRef)
        let accum = try metal.makeBuffer(length: width * height * MemoryLayout<SIMD4<Float>>.stride,
                                         label: "acumulador")
        var mp = MergeParams(width: UInt32(width), height: UInt32(height),
                             tileSize: UInt32(tuning.alignTileSize), gridW: 1, gridH: 1,
                             frameWeight: 1, robustness: tuning.mergeRobustness,
                             shot: shot, read: read, sigmaSpatial: 0.5)
        if let enc = cbRef.makeComputeCommandEncoder() {
            enc.setTexture(refTex, index: 0)
            enc.setBuffer(accum, offset: 0, index: 0)
            enc.setBytes(&mp, length: MemoryLayout<MergeParams>.stride, index: 1)
            metal.dispatch(enc, "merge_init", width: width, height: height)
            enc.endEncoding()
        }
        cbRef.commit()
        cbRef.waitUntilCompleted()

        // σ del kernel espacial: tabla SpatialBayer indexada por SNR fusionada (MAPA 5.7).
        let snrMerged = sqrt(Float(frames.count)) * report.snrBase
        report.snrMerged = snrMerged
        report.kernelSigma = interpolate(tuning.mergeKernelSigmaBySNR, at: snrMerged)

        // 4. Alinear y acumular cada frame (de a uno, para no tener todos en memoria).
        var mergedCount = 1
        for (i, frame) in frames.enumerated() where i != sel.index {
            progress("Alineando y fusionando \(mergedCount + 1)/\(frames.count)…")
            try autoreleasepool {
                let altTex = try decoder.decode(frame.dng)
                guard altTex.width == width, altTex.height == height else { return }
                guard let cb = metal.queue.makeCommandBuffer() else { throw PipelineError.allocation("command buffer") }
                let altPyr = try aligner.buildPyramid(from: altTex, commandBuffer: cb)
                let aligned = try aligner.align(reference: refPyr, alternate: altPyr, commandBuffer: cb)

                // Peso por frame (GCam): min(50, (var_base / var_i)^exp). Con exposición
                // igual en toda la ráfaga da 1; queda por si se usan exposiciones distintas.
                let gi = max(frame.analogGain, 1)
                let varBase = tuning.noise.kr2 * g * g + tuning.noise.kr
                let varFrame = tuning.noise.kr2 * gi * gi + tuning.noise.kr
                let fw = min(tuning.maxFrameWeight, varBase / max(varFrame, 1e-12))

                var p = mp
                p.gridW = UInt32(aligned.gridW)
                p.gridH = UInt32(aligned.gridH)
                p.frameWeight = fw
                p.sigmaSpatial = report.kernelSigma
                guard let enc = cb.makeComputeCommandEncoder() else { throw PipelineError.allocation("encoder") }
                enc.setTexture(refTex, index: 0)
                enc.setTexture(altTex, index: 1)
                enc.setBuffer(accum, offset: 0, index: 0)
                enc.setBuffer(aligned.offsets, offset: 0, index: 1)
                enc.setBytes(&p, length: MemoryLayout<MergeParams>.stride, index: 2)
                metal.dispatch(enc, "merge_accumulate", width: width, height: height)
                enc.endEncoding()
                cb.commit()
                cb.waitUntilCompleted()
                mergedCount += 1
            }
        }

        // 5. Normalizar, denoise, tone mapping, sharpen.
        progress("Terminando (denoise, tono, nitidez)…")
        // Dos texturas que se van alternando, para no gastar ~100 MB por etapa a 12 MP.
        let merged = try metal.makeTexture(.rgba16Float, width: width, height: height)
        let denoised = try metal.makeTexture(.rgba16Float, width: width, height: height)
        let toned = merged
        let sharpened = denoised

        let nEff = Float(mergedCount)
        var dn = DenoiseParams(shot: shot / nEff,
                               read: read / nEff,
                               lumaStrength: interpolate(tuning.lumaDenoiseStrengthBySNR, at: snrMerged),
                               coarseStrength: interpolate(tuning.lumaCoarseStrengthBySNR, at: snrMerged),
                               revert: interpolate(tuning.lumaRevertFactorBySNR, at: snrMerged),
                               chromaMultiplier: tuning.chromaDenoiseMultiplier)

        // Si la ráfaga quedó corta y hay mucho ruido, GCam oscurece en vez de mostrar ruido (MAPA 5.4).
        report.partialBurstEV = partialBurstCompensationEV(snrOneFrame: report.snrBase,
                                                           expectedFrames: tuning.burstCount,
                                                           actualFrames: mergedCount,
                                                           target: tuning.targetMergedSNR)
        let restore = burst.plan.restoreGain * pow(2, report.partialBurstEV)
        report.restoreGain = restore
        var tone = ToneParams(gain: restore,
                              whitePoint: max(restore, 1.5),
                              shadowLift: 0.6,
                              saturation: 1.08)

        let sh = sharpenParams(snr: snrMerged)
        var sp = SharpenParams(strength: 1 + (sh.strength - 1) * tuning.sharpenGlobalScale,
                               threshold: sh.threshold)

        guard let cb = metal.queue.makeCommandBuffer(),
              let enc = cb.makeComputeCommandEncoder() else { throw PipelineError.allocation("command buffer") }
        enc.setBuffer(accum, offset: 0, index: 0)
        enc.setTexture(merged, index: 0)
        enc.setBytes(&mp, length: MemoryLayout<MergeParams>.stride, index: 1)
        metal.dispatch(enc, "merge_normalize", width: width, height: height)

        enc.setTexture(merged, index: 0)
        enc.setTexture(denoised, index: 1)
        enc.setBytes(&dn, length: MemoryLayout<DenoiseParams>.stride, index: 0)
        metal.dispatch(enc, "denoise", width: width, height: height)

        enc.setTexture(denoised, index: 0)
        enc.setTexture(toned, index: 1)
        enc.setBytes(&tone, length: MemoryLayout<ToneParams>.stride, index: 0)
        metal.dispatch(enc, "tonemap", width: width, height: height)

        enc.setTexture(toned, index: 0)
        enc.setTexture(sharpened, index: 1)
        enc.setBytes(&sp, length: MemoryLayout<SharpenParams>.stride, index: 0)
        metal.dispatch(enc, "sharpen", width: width, height: height)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()

        // 6. HEIC en sRGB. La textura ya tiene la curva sRGB aplicada; CIImage la toma
        // como sRGB y la ida y vuelta CI → Metal → CI conserva la orientación.
        progress("Codificando HEIC…")
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let out = CIImage(mtlTexture: sharpened, options: [.colorSpace: srgb]),
              let heic = decoder.ciContext.heifRepresentation(of: out, format: .RGBA8, colorSpace: srgb,
                                                              options: [:]) else {
            throw PipelineError.output
        }
        report.seconds = Date().timeIntervalSince(start)
        return (heic, report)
    }

    /// Fuerza y umbral de la banda fina del sharpen de GCam, interpolados por SNR.
    private func sharpenParams(snr: Float) -> (strength: Float, threshold: Float) {
        let strength = interpolate(tuning.sharpenBySNR.map { ($0.0, $0.1) }, at: snr)
        let threshold = interpolate(tuning.sharpenBySNR.map { ($0.0, $0.2) }, at: snr)
        return (strength, threshold)
    }
}
