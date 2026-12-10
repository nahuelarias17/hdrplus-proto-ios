import CoreImage
import ImageIO
import Metal
import MetalPerformanceShaders
import UIKit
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

struct SharpenParams {
    var strength: Float
    var threshold: Float
}

struct HotPixelParams {
    var scale: Float
    var offset: Float
}

struct LookParams {
    var satShadows: Float
    var satHighlights: Float
    var vibrance: Float
    var clarity: Float
    var gains = SIMD4<Float>(1, 1, 1, 0)
    var hueSatA = SIMD4<Float>(1, 1, 1, 1)
    var hueSatB = SIMD4<Float>(1, 1, 1, 1)
    var hueShiftA = SIMD4<Float>(0, 0, 0, 0)
    var hueShiftB = SIMD4<Float>(0, 0, 0, 0)
    var extra = SIMD4<Float>(0, 0, 0, 0)
}

struct ZoomParams { var zoom: Float }

struct PipelineReport {
    var kind: ShotKind = .normal
    var frames = 0
    var baseIndex = 0
    var snrBase: Float = 0
    var snrMerged: Float = 0
    var kernelSigma: Float = 0
    var restoreGain: Float = 1
    var partialBurstEV: Float = 0
    var faces = -1
    var extra = ""
    var seconds: Double = 0
    /// Retrato editable: la foto sin desenfocar, con profundidad y matte adentro.
    var original: Data?

    var summary: String {
        var s = String(format: "%@ · %d frames · base #%d · SNR %.1f → %.1f · ganancia ×%.2f · %.1f s",
                       kind.rawValue, frames, baseIndex, snrBase, snrMerged, restoreGain, seconds)
        if faces >= 0 { s += " · \(faces) cara(s)" }
        if !extra.isEmpty { s += " · " + extra }
        return s
    }
}

/// Opciones de salida: recorte de Macro, relación de aspecto y espejado de la frontal.
struct OutputOptions {
    var cropZoom: Float = 1
    /// El pipeline RAW ya recortó en Metal (antes del retrato); acá no se repite.
    var cropDoneInPipeline = false
    /// Ancho/alto deseado (0 = el del sensor).
    var aspect: Float = 0
    var mirror = false
    /// Metadatos de la toma (EXIF/TIFF) que se escriben en el HEIC.
    var metadata: [String: Any] = [:]
    /// Retrato: guardar también la versión nítida con la disparidad real y el matte,
    /// para cambiar el desenfoque o el foco después en Fotos / Google Fotos.
    var editableOriginal = false
    var disparity: CIImage?

    func apply(to image: CIImage) -> CIImage {
        var out = image
        if cropZoom > 1.01 && !cropDoneInPipeline {
            // Macro: recorte central y vuelta al tamaño completo con Lanczos.
            let e = out.extent
            let cw = e.width / CGFloat(cropZoom), ch = e.height / CGFloat(cropZoom)
            let crop = out.cropped(to: CGRect(x: e.midX - cw / 2, y: e.midY - ch / 2, width: cw, height: ch))
            let moved = crop.transformed(by: CGAffineTransform(translationX: -crop.extent.minX, y: -crop.extent.minY))
            out = moved.applyingFilter("CILanczosScaleTransform",
                                       parameters: [kCIInputScaleKey: cropZoom, kCIInputAspectRatioKey: 1])
        }
        if aspect > 0 {
            let e = out.extent
            let current = e.width / e.height
            var r = e
            if current > CGFloat(aspect) {
                r.size.width = e.height * CGFloat(aspect)
                r.origin.x = e.midX - r.width / 2
            } else {
                r.size.height = e.width / CGFloat(aspect)
                r.origin.y = e.midY - r.height / 2
            }
            out = out.cropped(to: r.integral)
            out = out.transformed(by: CGAffineTransform(translationX: -out.extent.minX, y: -out.extent.minY))
        }
        if mirror { out = out.oriented(.upMirrored) }
        return out
    }
}

/// Recursos compartidos (Metal, decodificador, etapas de terminado). Cada disparo
/// crea una `BurstSession` que fusiona los frames a medida que llegan, así una
/// toma astro de cientos de frames no necesita tenerlos todos en memoria.
final class HDRPlusPipeline {
    let metal: MetalContext
    let decoder: RawDecoder
    let toneMapper: LocalToneMapper
    let mgcLtm: MGCLtm
    let portrait: PortraitProcessor
    let sky: SkyProcessor
    var tuning: Tuning
    /// Curva base 2 de MGC (pack local), leída una vez.
    lazy var mgcCurve2: [Int32]? = MGCTone.loadCurve2()
    /// Curva raw de MGC y su inversa (pack local), leídas una vez.
    lazy var mgcRaw: MGCRawSat? = MGCRawSat.load()
    /// Acabado final de FinishRawHalide (necesita `mgc_dither.bin` en el pack).
    lazy var mgcFinish: MGCFinish? = MGCFinish(metal: metal)
    lazy var mgcDenoise = MGCDenoise(metal: metal)

    init(tuning: Tuning) throws {
        metal = try MetalContext()
        decoder = RawDecoder(metal: metal)
        toneMapper = LocalToneMapper(metal: metal)
        mgcLtm = MGCLtm(metal: metal)
        portrait = PortraitProcessor(metal: metal, ciContext: decoder.ciContext)
        sky = SkyProcessor(metal: metal, ciContext: decoder.ciContext)
        self.tuning = tuning
        // Presión de memoria: ante el aviso del sistema o al ir a segundo plano se sueltan
        // las cachés que se pueden rehacer (Core Image y LUTs). Así iOS no cierra la app
        // en segundo plano y vuelve con más margen para la próxima ráfaga.
        let nc = NotificationCenter.default
        for name in [UIApplication.didReceiveMemoryWarningNotification, UIApplication.didEnterBackgroundNotification] {
            pressureTokens.append(nc.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                self?.releaseCaches(reason: note.name == UIApplication.didReceiveMemoryWarningNotification
                                    ? "aviso de memoria" : "segundo plano")
            })
        }
    }

    deinit { for t in pressureTokens { NotificationCenter.default.removeObserver(t) } }

    private var pressureTokens: [NSObjectProtocol] = []

    /// Suelta lo que se puede volver a armar. No toca las texturas de un disparo en curso
    /// (las tiene la BurstSession, que las libera sola al terminar).
    func releaseCaches(reason: String) {
        let before = PipelineTelemetry.footprint()
        decoder.ciContext.clearCaches()
        LUTCache.shared.clear()
        let after = PipelineTelemetry.footprint()
        ShotLog.write("[mem] \(reason): cachés liberadas · huella \(PipelineTelemetry.mb(before)) → "
                      + "\(PipelineTelemetry.mb(after)) · libre \(PipelineTelemetry.mb(PipelineTelemetry.available()))")
    }

    func makeSession(plan: ExposurePlan, portraitMode: Bool, depth: CIImage? = nil, matte: CIImage? = nil, output: OutputOptions = OutputOptions(),
                     progress: @escaping (String) -> Void) -> BurstSession {
        BurstSession(pipeline: self, tuning: tuning, plan: plan, portraitMode: portraitMode, depth: depth, matte: matte,
                     output: output, progress: progress)
    }
}

/// Un disparo. Todos los métodos se llaman en serie desde la misma cola.
final class BurstSession {
    private let p: HDRPlusPipeline
    private let tuning: Tuning
    private let plan: ExposurePlan
    private let portraitMode: Bool

    /// Recorte central 1/zoom (profundidad y matte cuando la superresolución ya amplió).
    static func centerCrop(_ im: CIImage?, _ zoom: Float) -> CIImage? {
        guard let im, zoom > 1.01 else { return im }
        let e = im.extent, w = e.width / CGFloat(zoom), h = e.height / CGFloat(zoom)
        return im.cropped(to: CGRect(x: e.midX - w / 2, y: e.midY - h / 2, width: w, height: h))
    }

    /// Diagnóstico: mediana y p25 de la luma (0…255, sRGB) de una textura. `linear`:
    /// la textura es lineal (blanco = 1) y se multiplica por `gain` antes de codificar.
    static func lumaStats(_ tex: MTLTexture, gain: Float, linear: Bool, context: CIContext) -> String {
        guard let img = CIImage(mtlTexture: tex, options: [.colorSpace: NSNull()]) else { return "?" }
        let w = 64, h = 48
        let small = img.transformed(by: CGAffineTransform(scaleX: CGFloat(w) / img.extent.width,
                                                          y: CGFloat(h) / img.extent.height))
        var px = [Float](repeating: 0, count: w * h * 4)
        context.render(small, toBitmap: &px, rowBytes: w * 16, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                       format: .RGBAf, colorSpace: nil)
        var ys = [Float]()
        ys.reserveCapacity(w * h)
        for i in 0..<(w * h) {
            var y = 0.2126 * px[i * 4] + 0.7152 * px[i * 4 + 1] + 0.0722 * px[i * 4 + 2]
            if linear {
                let l = min(max(y * gain, 0), 1)
                y = l <= 0.0031308 ? l * 12.92 : 1.055 * pow(l, 1 / 2.4) - 0.055
            }
            ys.append(min(max(y, 0), 1) * 255)
        }
        ys.sort()
        return String(format: "luma mediana %.0f p25 %.0f", ys[ys.count / 2], ys[ys.count / 4])
    }
    /// Luma lineal (blanco = 1) de la textura en una grilla de 64×48, orientada como la
    /// ve `MGCLtm.detectFaces` (fila 0 = arriba), para medir la mediana y las caras.
    static func lumaGrid(_ tex: MTLTexture, context: CIContext) -> (w: Int, h: Int, y: [Float])? {
        guard let base = CIImage(mtlTexture: tex, options: [.colorSpace: NSNull()]) else { return nil }
        let img = base.oriented(.downMirrored)
        let w = 64, h = 48
        let small = img.transformed(by: CGAffineTransform(scaleX: CGFloat(w) / img.extent.width,
                                                          y: CGFloat(h) / img.extent.height))
        let sx = small.extent.origin.x, sy = small.extent.origin.y
        var px = [Float](repeating: 0, count: w * h * 4)
        context.render(small, toBitmap: &px, rowBytes: w * 16, bounds: CGRect(x: sx, y: sy, width: CGFloat(w), height: CGFloat(h)),
                       format: .RGBAf, colorSpace: nil)
        var y = [Float](repeating: 0, count: w * h)
        for i in 0..<(w * h) {
            let r: Float = px[i * 4], g: Float = px[i * 4 + 1], b: Float = px[i * 4 + 2]
            let l: Float = 0.2126 * r + 0.7152 * g + 0.0722 * b
            y[i] = max(l, 0)
        }
        return (w, h, y)
    }

    /// Subida de sombras medida en el RAW (tipo normal): ganancia k para la cara (o la
    /// mediana sin cara) hasta un objetivo, con tope por ruido. `pivot` es la luma lineal
    /// (exposición de la captura) hasta donde se aplica k entera; arriba se apaga en
    /// `range` pasos, así el cielo y las ventanas no cambian.
    static func planShadowLift(grid: (w: Int, h: Int, y: [Float]), faces: [MGCLtm.Face], hdr: Float,
                               iso: Float, width: Int, height: Int) -> (k: Float, pivot: Float, range: Float, note: String) {
        let sorted = grid.y.sorted()
        let med = sorted[sorted.count / 2]
        var faceL: Float = 0
        if !faces.isEmpty {
            let mx = Float(max(width, height))
            var vals = [Float]()
            for f in faces {
                let hx = max(f.size * mx / Float(width) * 0.3, 0.5 / Float(grid.w))
                let hy = max(f.size * mx / Float(height) * 0.3, 0.5 / Float(grid.h))
                let x0 = max(Int((f.x - hx) * Float(grid.w)), 0), x1 = min(Int((f.x + hx) * Float(grid.w)), grid.w - 1)
                let y0 = max(Int((f.y - hy) * Float(grid.h)), 0), y1 = min(Int((f.y + hy) * Float(grid.h)), grid.h - 1)
                guard x0 <= x1, y0 <= y1 else { continue }
                for yy in y0...y1 { for xx in x0...x1 { vals.append(grid.y[yy * grid.w + xx]) } }
            }
            if !vals.isEmpty { vals.sort(); faceL = vals[vals.count / 2] }
        }
        func srgb(_ l: Float) -> Float {
            let v = min(max(l, 0), 1)
            return (v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055) * 255
        }
        let useFace = faceL > 0
        let level = (useFace ? faceL : med) * hdr
        let target: Float = useFace ? 0.20 : 0.12
        let kMax = min(max(4000 / max(iso * hdr, 1), 1), 8)
        let k = min(max(target / max(level, 1e-5), 1), kMax)
        let range = max(2, 1.6 * log2(k))
        let note = (useFace ? "cara" : "mediana")
            + String(format: " %.0f (mediana %.0f) → objetivo %.0f · k ×%.2f (tope ×%.1f por ruido)",
                     srgb(level), srgb(med * hdr), srgb(target), k, kMax)
        return (k, (useFace ? faceL : med), range, note)
    }
    private let depth: CIImage?
    private let matte: CIImage?
    private var output: OutputOptions
    private let progress: (String) -> Void
    private let start = Date()
    private var report = PipelineReport()

    private var pending: [CapturedFrame] = []
    private var received = 0
    private let candidates: Int

    // Estado una vez elegido el base.
    private var refTex: MTLTexture?
    private var refPyr: LumaPyramid?
    private var aligner: Aligner?
    private var accum: MTLBuffer?
    private var mp: MergeParams?
    private var baseGain: Float = 1
    /// 48MP (ProRAW): Apple elige su propia exposición y no la del plan; se corrige
    /// la ganancia con la exposición real de la toma (antes salía 1-2 EV más oscura).
    private var tetCorrection: Float = 1
    /// RAW guardado más oscuro de lo que mide el AE (gran angular con poca luz): Apple lo marca
    /// con BaselineExposure alto (+2,8…+3,7 EV) y su visor ya lleva esa ganancia. En la principal
    /// la marca va de 0 a ~1 EV y no se toca: solo se suma lo que pasa de 1,2 EV.
    private var baselineCorrection: Float = 1
    private var mergedCount = 0
    /// Zoom por superresolución sobre el Bayer (reemplaza al merge RGB y al recorte).
    private var sr: SuperRes?

    private var cleansHotPixels: Bool { plan.kind == .night || plan.kind == .astro }

    /// Vista previa de lo fusionado hasta ahora (Astro y Noche), como el visor de GCam que
    /// se va "revelando" mientras captura. Se llama en la cola de procesado.
    var onPreview: ((CGImage) -> Void)?
    private var previewTex: MTLTexture?

    /// Texturas por frame (decodificado, hot pixels, pirámide) que se reusan en la ráfaga.
    private let pool: TexturePool
    /// Tiempo y memoria por etapa (ShotLog "[mem]", consola y signposts).
    private let telemetry: PipelineTelemetry
    private static let rw: MTLTextureUsage = [.shaderRead, .shaderWrite]
    /// Base y salida del terminado: permiten ver la misma memoria como rgba16Uint
    /// (salida lineal del LTM de MGC) sin reservar otra imagen completa.
    private static let rwView: MTLTextureUsage = [.shaderRead, .shaderWrite, .pixelFormatView]

    init(pipeline: HDRPlusPipeline, tuning: Tuning, plan: ExposurePlan, portraitMode: Bool,
         depth: CIImage?, matte: CIImage?, output: OutputOptions, progress: @escaping (String) -> Void) {
        pool = TexturePool(metal: pipeline.metal)
        telemetry = PipelineTelemetry(label: "\(plan.kind.rawValue) · \(plan.frameCount) frames")
        self.depth = depth
        self.matte = matte
        self.output = output
        p = pipeline
        self.tuning = tuning
        self.plan = plan
        self.portraitMode = portraitMode
        self.progress = progress
        report.kind = plan.kind
        // En trípode (astro) todos los frames son igual de nítidos: el primero es el base.
        candidates = plan.kind == .astro ? 1 : max(1, min(tuning.numBaseFrameCandidates, plan.frameCount))
    }

    func add(_ frame: CapturedFrame) throws {
        received += 1
        if refTex == nil {
            pending.append(frame)
            if pending.count >= candidates { try chooseBaseAndFlush() }
        } else {
            try merge(frame)
        }
    }

    private func chooseBaseAndFlush() throws {
        progress("Eligiendo frame base…")
        let sel = telemetry.stage("elegir base", "\(pending.count) candidatos") {
            BaseFrameSelector.select(frames: pending, decoder: p.decoder, candidates: pending.count)
        }
        report.baseIndex = sel.index
        let base = pending[sel.index]
        try setBase(base)
        var others = pending.enumerated().filter { $0.offset != sel.index }.map { $0.element }
        pending.removeAll()
        // Cada DNG candidato (~24 MB a 12 MP) se suelta apenas se fusiona.
        while !others.isEmpty { try merge(others.removeFirst()) }
    }

    /// Decodifica (y limpia hot pixels en Noche/Astro) encolando todo en `cb`, sin enviarlo.
    /// `scratch`: textura intermedia a devolver al pool cuando la GPU termine.
    private func decodeClean(_ frame: CapturedFrame, into cb: MTLCommandBuffer,
                             usage: MTLTextureUsage = BurstSession.rw) throws -> (tex: MTLTexture, scratch: MTLTexture?) {
        guard cleansHotPixels else {
            return (try p.decoder.decode(frame.dng, into: cb, pool: pool, usage: usage), nil)
        }
        let tex = try p.decoder.decode(frame.dng, into: cb, pool: pool)
        let out = try pool.take(.rgba16Float, width: tex.width, height: tex.height, usage: usage)
        var hp = HotPixelParams(scale: tuning.hotPixelScale, offset: tuning.hotPixelOffset)
        guard let enc = cb.makeComputeCommandEncoder() else { throw PipelineError.allocation("encoder") }
        enc.setTexture(tex, index: 0)
        enc.setTexture(out, index: 1)
        enc.setBytes(&hp, length: MemoryLayout<HotPixelParams>.stride, index: 0)
        p.metal.dispatch(enc, "hot_pixels", width: tex.width, height: tex.height)
        enc.endEncoding()
        return (out, tex)
    }

    /// Envía y espera; si la GPU falló (p. ej. sin memoria) queda en el log.
    private func commitAndWait(_ cb: MTLCommandBuffer, _ what: String) {
        cb.commit()
        cb.waitUntilCompleted()
        if cb.status == .error {
            ShotLog.write("ERROR GPU en \(what): \(cb.error?.localizedDescription ?? "?")")
        }
    }

    private func setBase(_ base: CapturedFrame) throws {
        let g = max(base.analogGain, 1)
        baseGain = g
        let shot = tuning.noise.ks * g + tuning.noise.os
        let read = tuning.noise.kr2 * g * g + tuning.noise.kr
        report.snrBase = tuning.noise.snr(analogGain: g)

        progress("Decodificando base…")
        let tex: MTLTexture = try telemetry.stage("decodificar base") {
            try autoreleasepool { () throws -> MTLTexture in
                guard let cb = p.metal.queue.makeCommandBuffer() else { throw PipelineError.allocation("command buffer") }
                let d = try decodeClean(base, into: cb, usage: Self.rwView)
                commitAndWait(cb, "decodificar base")
                pool.recycle(d.scratch)
                return d.tex
            }
        }
        autoreleasepool {
            if let f = p.decoder.makeFilter(base.dng) {
                ShotLog.write(String(format: "DNG base: baselineExposure %+.2f EV · exposure %+.2f", f.baselineExposure, f.exposure))
                let excess = min(max(Float(f.baselineExposure) - 1.2, 0), 3)
                if excess > 0.05, plan.kind != .highRes, tuning.compensateBaseline {
                    baselineCorrection = pow(2, excess)
                    ShotLog.write(String(format: "DNG base: RAW %.2f EV más oscuro que el visor · corrección ×%.2f (hdr total hasta ×16)",
                                         excess, baselineCorrection))
                }
            }
        }
        if plan.kind == .highRes {
            let planTET = plan.durationSeconds * Double(plan.iso)
            let realTET = base.exposureSeconds * Double(base.iso)
            if planTET > 0, realTET > 0 {
                tetCorrection = Float(min(max(planTET / realTET, 1), 8))
            }
            ShotLog.write(String(format: "48MP: plan %.4f s ISO %.0f · real %.4f s ISO %.0f · corrección ×%.2f",
                                 plan.durationSeconds, plan.iso, base.exposureSeconds, base.iso, tetCorrection))
        }
        // También en Retrato: SR deja la imagen ya ampliada al tamaño final (como el
        // zoom_crop que se saltea), así que la profundidad y el matte siguen calzando.
        if output.cropZoom >= SuperRes.minZoom, base.bayer != nil, plan.frameCount >= 2,
           plan.kind != .astro, plan.kind != .longExposure {
            progress("Preparando zoom por superresolución…")
            let (s, info) = SuperRes.start(metal: p.metal, base: base, reference: tex, decoder: p.decoder,
                                           zoom: output.cropZoom, analogGain: g, noise: tuning.noise,
                                           tile: tuning.alignTileSize, radius: tuning.alignSearchRadius)
            ShotLog.write(info)
            sr = s
        }
        let al = try Aligner(metal: p.metal, tileSize: tuning.alignTileSize, radius: tuning.alignSearchRadius)
        guard let cb = p.metal.queue.makeCommandBuffer() else { throw PipelineError.allocation("command buffer") }
        // Un solo frame (Alta resolución): ni pirámide ni acumulador, que a 48 MP son ~1 GB.
        // Con superresolución tampoco: los cuadros se suman sobre el Bayer.
        let single = plan.frameCount <= 1 || sr != nil
        if !single { refPyr = try al.buildPyramid(from: tex, commandBuffer: cb) }
        let acc: MTLBuffer? = single ? nil
            : try p.metal.makeBuffer(length: tex.width * tex.height * MemoryLayout<SIMD4<Float>>.stride,
                                     label: "acumulador")
        var params = MergeParams(width: UInt32(tex.width), height: UInt32(tex.height),
                                 tileSize: UInt32(tuning.alignTileSize), gridW: 1, gridH: 1,
                                 frameWeight: 1,
                                 // Larga exposición: se acepta todo el movimiento (eso es el efecto).
                                 robustness: plan.kind == .longExposure ? 1e6 : tuning.mergeRobustness,
                                 shot: shot, read: read, sigmaSpatial: 0.5)
        if let acc, let enc = cb.makeComputeCommandEncoder() {
            enc.setTexture(tex, index: 0)
            enc.setBuffer(acc, offset: 0, index: 0)
            enc.setBytes(&params, length: MemoryLayout<MergeParams>.stride, index: 1)
            p.metal.dispatch(enc, "merge_init", width: tex.width, height: tex.height)
            enc.endEncoding()
        }
        commitAndWait(cb, "pirámide base")
        telemetry.mark(acc.map { "base lista · acumulador \(PipelineTelemetry.mb(UInt64($0.length)))" }
                       ?? "base lista (sin acumulador)")

        // σ del kernel con la SNR esperada al final (SpatialBayer, MAPA 5.7).
        let snrMerged = sqrt(Float(plan.frameCount)) * report.snrBase
        report.kernelSigma = interpolate(tuning.mergeKernelSigmaBySNR, at: snrMerged)
        params.sigmaSpatial = report.kernelSigma
        refTex = tex
        aligner = al
        accum = acc
        mp = params
        mergedCount = 1
    }

    private func merge(_ frame: CapturedFrame) throws {
        if let sr {
            progress("Superresolución \(mergedCount + 1)/\(plan.frameCount)…")
            let gi = max(frame.analogGain, 1)
            let varBase = tuning.noise.kr2 * baseGain * baseGain + tuning.noise.kr
            let varFrame = tuning.noise.kr2 * gi * gi + tuning.noise.kr
            try sr.add(frame, frameWeight: min(tuning.maxFrameWeight, varBase / max(varFrame, 1e-12)))
            mergedCount = sr.frames
            return
        }
        guard let refTex, let refPyr, let aligner, let accum, let mp else { return }
        progress("Fusionando \(mergedCount + 1)/\(plan.frameCount)…")
        // Primeros frames y uno de cada 10 al log (astro puede tener cientos).
        let logThis = mergedCount < 4 || mergedCount % 10 == 0
        let which = "\(mergedCount + 1)/\(plan.frameCount)"
        func work() throws { try autoreleasepool {
            // Un solo command buffer por frame: decodificado + hot pixels + pirámide +
            // alineado + fusión, con una sola espera (antes eran tres).
            guard let cb = p.metal.queue.makeCommandBuffer() else { throw PipelineError.allocation("command buffer") }
            let d = try decodeClean(frame, into: cb)
            let altTex = d.tex
            guard altTex.width == refTex.width, altTex.height == refTex.height else {
                commitAndWait(cb, "frame descartado")
                pool.recycle([altTex]); pool.recycle(d.scratch)
                return
            }
            let altPyr = try aligner.buildPyramid(from: altTex, commandBuffer: cb, pool: pool)
            let aligned = try aligner.align(reference: refPyr, alternate: altPyr, commandBuffer: cb)

            // Peso por frame (GCam): min(50, var_base / var_i).
            let gi = max(frame.analogGain, 1)
            let varBase = tuning.noise.kr2 * baseGain * baseGain + tuning.noise.kr
            let varFrame = tuning.noise.kr2 * gi * gi + tuning.noise.kr
            var params = mp
            params.gridW = UInt32(aligned.gridW)
            params.gridH = UInt32(aligned.gridH)
            params.frameWeight = min(tuning.maxFrameWeight, varBase / max(varFrame, 1e-12))
            guard let enc = cb.makeComputeCommandEncoder() else { throw PipelineError.allocation("encoder") }
            enc.setTexture(refTex, index: 0)
            enc.setTexture(altTex, index: 1)
            enc.setBuffer(accum, offset: 0, index: 0)
            enc.setBuffer(aligned.offsets, offset: 0, index: 1)
            enc.setBytes(&params, length: MemoryLayout<MergeParams>.stride, index: 2)
            p.metal.dispatch(enc, "merge_accumulate", width: refTex.width, height: refTex.height)
            enc.endEncoding()
            commitAndWait(cb, "fusionar")
            // La GPU ya terminó: el frame decodificado y su pirámide vuelven al pool
            // (el DNG de este frame se suelta al salir de `add`).
            pool.recycle([altTex] + altPyr.levels)
            pool.recycle(d.scratch)
            mergedCount += 1
            // Astro: cada cuadro; Noche: cada 3 (son cortos).
            if onPreview != nil, plan.kind == .astro || (plan.kind == .night && mergedCount % 3 == 0) {
                makePreview()
            }
        } }
        if logThis {
            try telemetry.stage("fusionar", which, work)
        } else {
            try work()
        }
    }

    /// Acumulador normalizado → ganancia de la toma → sRGB a ~1080 px.
    private func makePreview() {
        guard let accum, var mp, let onPreview else { return }
        let w = Int(mp.width), h = Int(mp.height)
        if previewTex == nil { previewTex = try? p.metal.makeTexture(.rgba16Float, width: w, height: h) }
        guard let tex = previewTex, let cb = p.metal.queue.makeCommandBuffer(),
              let enc = cb.makeComputeCommandEncoder() else { return }
        enc.setBuffer(accum, offset: 0, index: 0)
        enc.setTexture(tex, index: 0)
        enc.setBytes(&mp, length: MemoryLayout<MergeParams>.stride, index: 1)
        p.metal.dispatch(enc, "merge_normalize", width: w, height: h)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        guard var img = CIImage(mtlTexture: tex, options: [.colorSpace: p.decoder.linearSpace]) else { return }
        let g = CGFloat(max(plan.restoreGain, 1))
        img = img.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: g, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: g, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: g, w: 0),
        ])
        let k = min(1080 / CGFloat(max(w, h)), 1)
        img = img.transformed(by: CGAffineTransform(scaleX: k, y: k))
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        if let cg = p.decoder.ciContext.createCGImage(img, from: img.extent, format: .RGBA8, colorSpace: srgb) {
            onPreview(cg)
        }
    }

    func finish() throws -> (heic: Data, report: PipelineReport) {
        if refTex == nil {
            guard !pending.isEmpty else { throw CameraError.noFrames }
            try chooseBaseAndFlush()
        }
        guard let width = refTex?.width, let height = refTex?.height, var mp else { throw CameraError.noFrames }
        // Opcional local: con superresolución se suelta apenas la SR la usó de referencia.
        var baseTex: MTLTexture? = refTex
        // Todo lo de la fusión que ya no se usa se suelta antes de reservar el terminado.
        self.refTex = nil
        refPyr = nil
        aligner = nil
        previewTex = nil
        pool.drain()
        report.frames = mergedCount
        let snrMerged = sqrt(Float(mergedCount)) * report.snrBase
        report.snrMerged = snrMerged
        telemetry.mark("fusión lista: \(mergedCount) frames")

        progress("Terminando (denoise, tono local, nitidez)…")
        // `a`: sin superresolución se reusa la textura del frame base, que después de
        // fusionar ya no se lee (el acumulador se normaliza sobre ella). Ahorra una
        // imagen rgba16 completa: 96 MB a 12 MP, 384 MB a 48 MP.
        let a: MTLTexture
        if sr == nil, let baseTex { a = baseTex }
        else { a = try p.metal.makeTexture(.rgba16Float, width: width, height: height, usage: Self.rwView) }

        let nEff = Float(mergedCount)
        var dn = DenoiseParams(shot: mp.shot / nEff,
                               read: mp.read / nEff,
                               lumaStrength: interpolate(tuning.lumaDenoiseStrengthBySNR, at: snrMerged) * tuning.lumaDenoiseScale,
                               coarseStrength: interpolate(tuning.lumaCoarseStrengthBySNR, at: snrMerged) * tuning.spatialDenoiseScale,
                               revert: interpolate(tuning.lumaRevertFactorBySNR, at: snrMerged),
                               chromaMultiplier: tuning.chromaDenoiseMultiplier)

        report.partialBurstEV = partialBurstCompensationEV(snrOneFrame: report.snrBase,
                                                           expectedFrames: plan.frameCount,
                                                           actualFrames: mergedCount,
                                                           target: tuning.targetMergedSNR)
        var restore = plan.restoreGain * tetCorrection * pow(2, report.partialBurstEV) * tuning.whitePointScale
        if baselineCorrection > 1 { restore = max(restore, min(restore * baselineCorrection, 16)) }
        report.restoreGain = restore

        let sh = sharpenParams(snr: snrMerged)
        var sp = SharpenParams(strength: 1 + (sh.strength - 1) * tuning.sharpenGlobalScale,
                               threshold: sh.threshold)

        // Superresolución: la imagen ya sale ampliada en `a` (sin recorte posterior).
        var srDone = false
        var srZoom: Float = 1
        if let sr, let ref = baseTex {
            progress("Superresolución: juntando y ajustando color…")
            do {
                ShotLog.write(try telemetry.stage("superresolución") { try sr.finish(reference: ref, destination: a) })
                srDone = true
                // La imagen ya está en `a`: el frame base y el acumulador de HDR+ (que
                // quedaba solo por si la SR fallaba) se sueltan antes del denoise.
                // A 12 MP: 96 + 192 MB.
                baseTex = nil
                self.accum = nil
                srZoom = output.cropZoom
                report.extra = [report.extra, String(format: "SR ×%.1f", output.cropZoom)]
                    .filter { !$0.isEmpty }.joined(separator: " · ")
                output.cropZoom = 1
            } catch {
                ShotLog.write("SR falló: \(error.localizedDescription)")
            }
            self.sr = nil
        }

        // `b` se reserva recién acá (no hace falta durante la SR, que es el pico de ese
        // camino) y es opcional para poder soltarlo antes del acabado MGC (ver más abajo).
        var b: MTLTexture? = try p.metal.makeTexture(.rgba16Float, width: width, height: height)
        func needB() throws -> MTLTexture {
            if let b { return b }
            let t = try p.metal.makeTexture(.rgba16Float, width: width, height: height)
            b = t
            return t
        }

        // 1) Acumulador normalizado (o el frame base) y denoise: a → b, en un command buffer.
        let useMGCDenoise = tuning.mgcTone && p.mgcCurve2 != nil && p.mgcRaw != nil && p.mgcFinish != nil
        try telemetry.stage("normalizar + denoise", useMGCDenoise ? "MGC" : "bilateral") {
            guard let cb0 = p.metal.queue.makeCommandBuffer(),
                  let enc = cb0.makeComputeCommandEncoder() else { throw PipelineError.allocation("command buffer") }
            let bT = try needB()
            var dnSrc: MTLTexture = a
            if srDone {
                // La superresolución ya dejó la imagen en `a`.
            } else if let accum {
                enc.setBuffer(accum, offset: 0, index: 0)
                enc.setTexture(a, index: 0)
                enc.setBytes(&mp, length: MemoryLayout<MergeParams>.stride, index: 1)
                p.metal.dispatch(enc, "merge_normalize", width: width, height: height)
            } else {
                // ProRAW ya viene fusionado y con ruido bajo: denoise suave.
                dn.lumaStrength *= 0.5
                dn.chromaMultiplier *= 0.5
                dnSrc = baseTex ?? a
            }
            // Camino MGC completo: denoise de libgcam (etapas 1-2 de FinishRawHalide).
            if useMGCDenoise {
                enc.endEncoding()
                ShotLog.write(try p.mgcDenoise.apply(source: dnSrc, destination: bT, shot: dn.shot, read: dn.read,
                                                     snr: snrMerged, commandBuffer: cb0))
            } else {
                enc.setTexture(dnSrc, index: 0)
                enc.setTexture(bT, index: 1)
                enc.setBytes(&dn, length: MemoryLayout<DenoiseParams>.stride, index: 0)
                p.metal.dispatch(enc, "denoise", width: width, height: height)
                enc.endEncoding()
            }
            // El acumulador (16 B/píxel: 192 MB a 12 MP) ya está en `a`: el command buffer
            // lo retiene hasta terminar y después se libera, antes de reservar el tono.
            self.accum = nil
            commitAndWait(cb0, "denoise")
        }

        // 2) Tono local (exposure fusion): b (lineal) → a (sRGB).
        guard var cb = p.metal.queue.makeCommandBuffer() else { throw PipelineError.allocation("command buffer") }
        let toneSpan = telemetry.begin("tono + acabado")
        // Como HDR+: la exposición corta sintética llega hasta la que se capturó,
        // así lo que se subexpuso para proteger las luces se recupera entero.
        var style = tuning.toneStyle(for: plan.kind)
        if plan.kind != .astro { style.ev.0 = min(style.ev.0, -log2(max(restore, 1))) }
        // Tono real de MGC 6.1: tonos y pesos de BuildTonemapAndWeightCurves, con
        // hdr = ganancia de restauración (exposición objetivo / capturada).
        var mgcLUT: MTLBuffer?
        var mgcDone = false
        var mgcFinished = false
        var caras = 0
        if tuning.mgcTone, let t2 = p.mgcCurve2 {
            let hdr = max(restore, 1)
            if let raw = p.mgcRaw {
                // Caras como las pasa GCam a FinishRaw: se detectan sobre la imagen ya
                // fusionada (el denoise ya terminó arriba).
                let fused = try needB()
                ShotLog.write("ETAPA fusión lineal ×hdr: " + Self.lumaStats(fused, gain: hdr, linear: true, context: p.decoder.ciContext))
                let faces = MGCLtm.detectFaces(fused, gain: hdr, context: p.decoder.ciContext)
                caras = faces.count
                // Con caras, BuildTonemapAndWeightCurves recibe flag = true (vector de caras no vacío).
                // Sombras medidas en el RAW: el visor de Apple ya viene con su propio tono
                // y no sirve para saber cuánta luz trajo el RAW (contraluz: visor 39, RAW 10).
                if plan.kind == .normal && tuning.rawShadowLift,
                   let grid = Self.lumaGrid(fused, context: p.decoder.ciContext) {
                    let lift = Self.planShadowLift(grid: grid, faces: faces, hdr: hdr, iso: plan.iso,
                                                   width: width, height: height)
                    if lift.k > 1.05, let enc = cb.makeComputeCommandEncoder() {
                        var prm = SIMD4<Float>(log2(lift.k), log2(max(lift.pivot, 1e-6)), lift.range, 0)
                        enc.setTexture(fused, index: 0)
                        enc.setBytes(&prm, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
                        p.metal.dispatch(enc, "shadow_lift", width: width, height: height)
                        enc.endEncoding()
                        ShotLog.write("SOMBRAS RAW: " + lift.note)
                    } else {
                        ShotLog.write("SOMBRAS RAW: " + lift.note + " · sin cambio")
                    }
                }
                let curves = MGCTone.build(hdr: hdr, flag: !faces.isEmpty, t2: t2)
                // LTM completo de libgcam (RunHdrAndLcaRaw); sin caras el lcf vale 255.
                if let fin = p.mgcFinish {
                    // Como FinishRawHalide: LTM lineal → dehaze, curva raw, nitidez, CA, chroma_lut y dither.
                    // La salida lineal (rgba16Uint) va sobre la memoria de `a`, vista como entero:
                    // `a` no se lee en el LTM y el acabado la vuelve a escribir recién en mf_final,
                    // después de leer `lin` (mismo encoder, dispatch en serie).
                    let view = a.usage.contains(.pixelFormatView) ? a.makeTextureView(pixelFormat: .rgba16Uint) : nil
                    let lin = try view ?? p.metal.makeTexture(.rgba16Uint, width: width, height: height)
                    let info = try p.mgcLtm.apply(source: needB(), destination: lin, curves: curves, raw: raw,
                                                  faces: faces, linear: true, commandBuffer: cb)
                    ShotLog.write(String(format: "MGC LTM: hdr %.3f nexp %d ", hdr, curves.tones.count) + info
                                  + (view != nil ? " · lin sobre a" : ""))
                    // `b` ya no se usa: el command buffer del LTM lo retiene hasta terminar y
                    // `fin.apply` espera ese buffer antes de reservar sus intermedios.
                    b = nil
                    // normalized_max_exposure_ = exposición × ganancia de la toma (FinishRaw: param_2·param_3·param_4).
                    let nme = Float(plan.durationSeconds * 1000) * plan.analogGain
                    let r = try fin.apply(source: lin, destination: a, raw: raw, snr: snrMerged,
                                          normalizedMaxExposure: nme, commandBuffer: cb)
                    cb = r.0
                    mgcFinished = true
                    ShotLog.write(r.1)
                } else {
                    let info = try p.mgcLtm.apply(source: needB(), destination: a, curves: curves, raw: raw,
                                                  faces: faces, commandBuffer: cb)
                    ShotLog.write(String(format: "MGC LTM: hdr %.3f nexp %d ", hdr, curves.tones.count) + info)
                }
                mgcDone = true
                report.extra = [report.extra, "MGC LTM"].filter { !$0.isEmpty }.joined(separator: " · ")
            } else {
                let curves = MGCTone.build(hdr: hdr, t2: t2)
                mgcLUT = MGCTone.makeBuffer(curves, device: p.metal.device)
                ShotLog.write(String(format: "MGC tono: hdr %.3f nexp %d p2 0.70 flag 0 (falta mgc_raw_sat.bin)", hdr, curves.tones.count))
                report.extra = [report.extra, "MGC"].filter { !$0.isEmpty }.joined(separator: " · ")
            }
        }
        if !mgcDone {
            try p.toneMapper.apply(source: needB(), destination: a, gain: restore,
                                   style: style, mgc: mgcLUT, commandBuffer: cb)
        }

        // 3) Look de GCam + nitidez (a → b → a). Con el acabado MGC la foto ya sale con
        // su nitidez y color: no se reservan ni se calculan las texturas del look.
        if !mgcFinished {
            let bT = try needB()
            // Claridad + saturación por luminancia, con la luma desenfocada a 1/4 de
            // resolución como referencia de contraste local.
            let qw = max(width / 4, 1), qh = max(height / 4, 1)
            let q1 = try p.metal.makeTexture(.rgba16Float, width: qw, height: qh)
            let q2 = try p.metal.makeTexture(.rgba16Float, width: qw, height: qh)
            MPSImageBilinearScale(device: p.metal.device).encode(commandBuffer: cb, sourceTexture: a, destinationTexture: q1)
            MPSImageGaussianBlur(device: p.metal.device, sigma: Float(qw) * 0.012)
                .encode(commandBuffer: cb, sourceTexture: q1, destinationTexture: q2)
            var ls = tuning.lookStyle(for: plan.kind)
            if mgcDone {
                // El LTM de MGC ya da el contraste local (lcf); sin el acabado MGC, la claridad
                // propia encima lo duplicaba (fotos muy contrastadas). Saturación extra a la mitad.
                ls.clarity = 0
                ls.satShadows = 1 + (ls.satShadows - 1) * 0.5
                ls.satHighlights = 1 + (ls.satHighlights - 1) * 0.5
            }
            var lp = LookParams(satShadows: ls.satShadows, satHighlights: ls.satHighlights,
                                vibrance: ls.vibrance, clarity: ls.clarity)
            // Color de la config XML: balance, exposición, curva y color por tono.
            let g = tuning.channelGains * tuning.exposureGain
            lp.gains = SIMD4(g.x, g.y, g.z, tuning.toneCurve != nil ? 1 : 0)
            let hs = tuning.hueSat, hh = tuning.hueShift
            lp.hueSatA = SIMD4(hs[0], hs[1], hs[2], hs[3])
            lp.hueSatB = SIMD4(hs[4], hs[5], 1, 1)
            lp.hueShiftA = SIMD4(hh[0], hh[1], hh[2], hh[3])
            lp.hueShiftB = SIMD4(hh[4], hh[5], 0, 0)
            lp.extra = SIMD4(min(max(tuning.vignette, 0), 0.8), min(max(tuning.vibranceBoost, -1), 1), 0, 0)
            var curve = tuning.toneCurve ?? (0...32).map { Float($0) / 32 }
            guard let enc2 = cb.makeComputeCommandEncoder() else { throw PipelineError.allocation("encoder") }
            enc2.setTexture(a, index: 0)
            enc2.setTexture(q2, index: 1)
            enc2.setTexture(bT, index: 2)
            enc2.setBytes(&lp, length: MemoryLayout<LookParams>.stride, index: 0)
            enc2.setBytes(&curve, length: MemoryLayout<Float>.stride * curve.count, index: 1)
            p.metal.dispatch(enc2, "look", width: width, height: height)
            // Nitidez (b → a).
            enc2.setTexture(bT, index: 0)
            enc2.setTexture(a, index: 1)
            enc2.setBytes(&sp, length: MemoryLayout<SharpenParams>.stride, index: 0)
            p.metal.dispatch(enc2, "sharpen", width: width, height: height)
            enc2.endEncoding()
        }
        // Color de día con ganancia alta (contraluz, exteriores): el acabado MGC con hdr ×7…16
        // satura mucho los colores ya fuertes (cielo, pileta, verdes). Como vibrance al revés:
        // solo se bajan los colores muy saturados, de a poco según el hdr; la piel y los colores
        // suaves no cambian. Noche y fotos con hdr ≤ 4,5 quedan idénticas.
        if mgcFinished && plan.kind == .normal && tuning.chromaTame {
            var k = min(max((restore - 4.5) / 5, 0), 1) * 0.5
            if k > 0.01, let enc = cb.makeComputeCommandEncoder() {
                enc.setTexture(a, index: 0)
                enc.setBytes(&k, length: MemoryLayout<Float>.stride, index: 0)
                p.metal.dispatch(enc, "chroma_tame", width: width, height: height)
                enc.endEncoding()
                ShotLog.write(String(format: "COLOR: hdr ×%.1f → colores fuertes −%.0f %%", restore, k * 100))
            }
        }
        // Zoom digital del RAW (a → b), antes del retrato para que coincida con la
        // profundidad y el matte, que salen de una toma procesada ya con zoom.
        var cur = a
        if output.cropDoneInPipeline && output.cropZoom > 1.01 {
            let bT = try needB()
            var zp = ZoomParams(zoom: output.cropZoom)
            guard let enc3 = cb.makeComputeCommandEncoder() else { throw PipelineError.allocation("encoder") }
            enc3.setTexture(a, index: 0)
            enc3.setTexture(bT, index: 1)
            enc3.setBytes(&zp, length: MemoryLayout<ZoomParams>.stride, index: 0)
            p.metal.dispatch(enc3, "zoom_crop", width: width, height: height)
            enc3.endEncoding()
            cur = bT
        }
        commitAndWait(cb, "tono + acabado")
        telemetry.end(toneSpan)

        // La otra textura de trabajo (retrato, cielo, RN8P). Tras el acabado MGC `b` ya
        // se soltó y se vuelve a reservar recién acá, si hace falta.
        let needsOther = portraitMode || plan.kind == .night || plan.kind == .astro || tuning.matchRN8P
        let other: MTLTexture? = try needsOther ? (cur === a ? needB() : a) : nil

        ShotLog.write("ETAPA tono + look: " + Self.lumaStats(cur, gain: 1, linear: false, context: p.decoder.ciContext))
        var final = cur
        var sharp: MTLTexture?
        if portraitMode, let other {
            progress("Retrato: segmentando y desenfocando…")
            // Con superresolución la imagen ya está ampliada: profundidad y matte (a 1×)
            // se recortan igual para que sigan calzando con la persona.
            let r = try p.portrait.process(source: cur, destination: other, tuning: tuning,
                                           depth: Self.centerCrop(depth, srZoom), matte: Self.centerCrop(matte, srZoom))
            ShotLog.write("ETAPA retrato: " + Self.lumaStats(other, gain: 1, linear: false, context: p.decoder.ciContext))
            report.faces = r.faces
            report.extra = (srDone ? String(format: "SR ×%.1f · ", srZoom) : "") + "\(r.subject)" + (r.appleMatte ? " · matte" : "") + (r.hardwareDepth ? " · prof. cámara" : "")
                + (r.refined ? " · refinada GCam" : "") + " · " + r.extra
            final = other
            if output.editableOriginal { sharp = cur }
        } else if plan.kind == .night || plan.kind == .astro, let other {
            progress("Cielo: segmentando y limpiando…")
            if let how = try p.sky.process(source: cur, destination: other, kind: plan.kind, tuning: tuning) {
                report.extra = "cielo \(how)"
                final = other
            }
        }

        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        if tuning.matchRN8P, let other, mgcLUT == nil, !mgcDone, plan.kind != .astro,
           let measured = CIImage(mtlTexture: final, options: [.colorSpace: srgb]),
           let stats = RN8PLook.measure(measured, context: p.decoder.ciContext) {
            progress("Look RN8P…")
            var rp = RN8PLook.params(stats)
            // Con la nítida guardada (está en cur), el retrato va a una textura nueva
            // y la nítida recibe el mismo look en other.
            let extra: MTLTexture? = sharp == nil ? nil : {
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: final.pixelFormat, width: final.width,
                                                                 height: final.height, mipmapped: false)
                d.usage = [.shaderRead, .shaderWrite]
                return p.metal.device.makeTexture(descriptor: d)
            }()
            let dst = extra ?? (final === cur ? other : cur)
            guard let cb3 = p.metal.queue.makeCommandBuffer(),
                  let enc3 = cb3.makeComputeCommandEncoder() else { throw PipelineError.allocation("command buffer") }
            enc3.setTexture(final, index: 0)
            enc3.setTexture(dst, index: 1)
            enc3.setBytes(&rp, length: MemoryLayout<RN8PParams>.stride, index: 0)
            p.metal.dispatch(enc3, "rn8p_match", width: width, height: height)
            if let s0 = sharp, extra != nil {
                enc3.setTexture(s0, index: 0)
                enc3.setTexture(other, index: 1)
                enc3.setBytes(&rp, length: MemoryLayout<RN8PParams>.stride, index: 0)
                p.metal.dispatch(enc3, "rn8p_match", width: width, height: height)
                sharp = other
            } else if extra == nil { sharp = nil }
            enc3.endEncoding()
            cb3.commit()
            cb3.waitUntilCompleted()
            final = dst
            report.extra = [report.extra, "RN8P"].filter { !$0.isEmpty }.joined(separator: " · ")
            ShotLog.write(RN8PLook.describe(stats, rp))
        }

        // Lo que no se va a codificar se suelta antes del HEIC (Core Image reserva ahí
        // su propio bitmap RGBA8 de la foto entera).
        if let bb = b, bb !== final, bb !== sharp { b = nil }

        progress("Codificando HEIC…")
        let heic = try telemetry.stage("codificar HEIC") {
            try autoreleasepool { try encode(final, srgb: srgb, note: true, caras: caras) }
        }
        if let sharp {
            progress("Retrato editable: guardando la original con profundidad…")
            report.original = telemetry.stage("codificar original") {
                autoreleasepool { try? encode(sharp, srgb: srgb, note: false, caras: caras, withDepth: true) }
            }
        }
        report.seconds = Date().timeIntervalSince(start)
        telemetry.finish(String(format: "%d frames · %dx%d", mergedCount, width, height))
        return (heic, report)
    }

    /// Terminado (recorte, AWB, upscale, LUT, marca de agua) y HEIC con metadatos.
    /// `withDepth`: agrega la disparidad y el matte como datos auxiliares (retrato editable).
    private func encode(_ tex: MTLTexture, srgb: CGColorSpace, note: Bool, caras: Int,
                        withDepth: Bool = false) throws -> Data {
        var report = self.report
        defer { if note { self.report = report } }
        guard var out = CIImage(mtlTexture: tex, options: [.colorSpace: srgb]) else { throw PipelineError.output }
        let baseSize = out.extent.size
        out = output.apply(to: out)
        // El balance de "mundo gris" tiñe la piel ante fondos de color y aplana el cielo en astro.
        if tuning.recomputeWB, !portraitMode, plan.kind != .astro, caras == 0, report.faces <= 0 {
            out = Self.rebalanceWhite(out, context: p.decoder.ciContext)
            report.extra = [report.extra, "AWB"].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        if tuning.upscale > 1.01 {
            // Tope de ~50 MP para no quedarse sin memoria al codificar.
            let px = Float(out.extent.width * out.extent.height)
            let k = min(tuning.upscale, (50_000_000 / max(px, 1)).squareRoot())
            if k > 1.01 {
                out = out.applyingFilter("CILanczosScaleTransform",
                                         parameters: [kCIInputScaleKey: k, kCIInputAspectRatioKey: 1])
                out = out.transformed(by: CGAffineTransform(translationX: -out.extent.minX, y: -out.extent.minY))
                report.extra = [report.extra, String(format: "upscale ×%.2f", k)].filter { !$0.isEmpty }
                    .joined(separator: " · ")
            }
        }
        if let lut = tuning.lutName, let cube = LUTCache.shared.filter(named: lut) {
            cube.setValue(out, forKey: kCIInputImageKey)
            if var o = cube.outputImage {
                let k = min(max(tuning.lutIntensity, 0), 1)
                if k < 0.999 {
                    // Intensidad: mezcla entre la foto y la LUT.
                    o = out.applyingFilter("CIDissolveTransition", parameters: [
                        kCIInputTargetImageKey: o, kCIInputTimeKey: k,
                    ]).cropped(to: out.extent)
                }
                out = o
                report.extra = [report.extra, "LUT \(lut)"].filter { !$0.isEmpty }.joined(separator: " · ")
            }
        }
        if let wm = tuning.watermark, wm.style != .none {
            out = Watermark.apply(wm, to: out)
            out = out.transformed(by: CGAffineTransform(translationX: -out.extent.minX, y: -out.extent.minY))
        }
        // Calidad del modo (pref_quality_hdr / pref_quality_ns / pref_qjpg de LMC).
        // "Automática" antes era la de iOS (muy comprimida: 36 MP en 4,7 MB); ahora es 0,95,
        // porque se prefiere más peso con más detalle.
        var heifOptions: [CIImageRepresentationOption: Any] = [:]
        heifOptions[CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)] =
            tuning.heicQuality > 0 ? Double(min(tuning.heicQuality, 100)) / 100 : 0.95
        if withDepth {
            // Misma geometría que la foto: llevar al tamaño de la foto, recortar igual y bajar.
            func aux(_ m: CIImage) -> CIImage {
                let e = m.extent
                var a = m.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
                    .transformed(by: CGAffineTransform(scaleX: baseSize.width / e.width, y: baseSize.height / e.height))
                a = output.apply(to: a)
                let k = min(768 / max(a.extent.width, a.extent.height), 1)
                a = a.transformed(by: CGAffineTransform(scaleX: k, y: k))
                return a.transformed(by: CGAffineTransform(translationX: -a.extent.minX, y: -a.extent.minY))
            }
            if let d = output.disparity { heifOptions[.disparityImage] = aux(d) }
            if let m = matte { heifOptions[.portraitEffectsMatteImage] = aux(m) }
        }
        var props = output.metadata
        props[kCGImagePropertyOrientation as String] = 1
        out = out.settingProperties(props)
        if tuning.heif10, let heic10 = try? p.decoder.ciContext.heif10Representation(of: out, colorSpace: srgb,
                                                                                    options: heifOptions) {
            return heic10
        }
        guard let heic = p.decoder.ciContext.heifRepresentation(of: out, format: .RGBA8, colorSpace: srgb,
                                                                options: heifOptions) else {
            throw PipelineError.output
        }
        return heic
    }

    /// AWB sobre la foto fusionada: mundo gris (promedio en lineal) mezclado
    /// al 60 % con el balance que ya tenía, con topes para no inventar dominantes.
    static func rebalanceWhite(_ img: CIImage, context: CIContext) -> CIImage {
        let avg = img.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: img.extent)])
        var px = [Float](repeating: 0, count: 4)
        context.render(avg, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBAf, colorSpace: nil)
        let r = max(px[0], 1e-4), g = max(px[1], 1e-4), b = max(px[2], 1e-4)
        let m = (r + g + b) / 3
        func gain(_ c: Float) -> CGFloat { CGFloat(min(max(1 + 0.6 * (m / c - 1), 0.85), 1.2)) }
        return img.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: gain(r), y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: gain(g), z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: gain(b), w: 0),
        ])
    }

    private func sharpenParams(snr: Float) -> (strength: Float, threshold: Float) {
        let strength = interpolate(tuning.sharpenBySNR.map { ($0.0, $0.1) }, at: snr)
        let threshold = interpolate(tuning.sharpenBySNR.map { ($0.0, $0.2) }, at: snr)
        return (strength, threshold)
    }
}
