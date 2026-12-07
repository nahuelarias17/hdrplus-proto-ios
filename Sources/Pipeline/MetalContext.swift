import Metal

enum PipelineError: LocalizedError {
    case noMetal
    case missingKernel(String)
    case allocation(String)
    case rawDecode
    case output

    var errorDescription: String? {
        switch self {
        case .noMetal: return "Metal no está disponible."
        case .missingKernel(let n): return "Falta el kernel Metal \(n)."
        case .allocation(let what): return "No se pudo reservar memoria para \(what)."
        case .rawDecode: return "No se pudo decodificar el DNG."
        case .output: return "No se pudo generar la imagen final."
        }
    }
}

/// Dispositivo, cola y pipelines de cómputo compilados una sola vez.
final class MetalContext {
    let device: MTLDevice
    let queue: MTLCommandQueue
    private var pipelines: [String: MTLComputePipelineState] = [:]
    private let library: MTLLibrary
    private let pipelineLock = NSLock()

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary() else { throw PipelineError.noMetal }
        self.device = device
        self.queue = queue
        self.library = library
        let names = ["luma_half", "downsample_box", "align_tiles",
                     "merge_init", "merge_accumulate", "merge_normalize",
                     "denoise", "tonemap", "sharpen",
                     "hot_pixels", "fusion_down0", "pyr_down", "fusion_level", "fusion_apply",
                     "mgc_down0", "mgc_down", "mgc_top", "mgc_level", "mgc_final", "mgc_final_lin",
                     "mf_hist", "mf_tone", "mf_blur", "mf_down", "mf_ca", "mf_final",
                     "md_yuv", "md_blf0", "md_down", "md_blf", "md_n1", "md_final",
                     "sr_quads", "sr_maps", "sr_refine", "sr_robust", "sr_dilate", "sr_accum", "sr_normalize", "sr_pairs", "sr_place",
                     "portrait_finish", "sky_finish", "look", "rn8p_match", "zoom_crop", "dolly_yuv", "night_video", "stitch_store", "stitch_render",
                     "pixel_hdr_video", "pixel_eis_warp", "pixel_bokeh_gather",
                     "llv_to_ycc", "llv_down", "llv_base", "llv_level", "llv_out"]
        for name in names {
            guard let fn = library.makeFunction(name: name) else { throw PipelineError.missingKernel(name) }
            pipelines[name] = try device.makeComputePipelineState(function: fn)
        }
    }

    /// Kernels de la lista de init ya validados; el resto (modos de video nuevos) se crea al primer uso.
    func pipeline(_ name: String) -> MTLComputePipelineState {
        pipelineLock.lock(); defer { pipelineLock.unlock() }
        if let p = pipelines[name] { return p }
        guard let fn = library.makeFunction(name: name),
              let p = try? device.makeComputePipelineState(function: fn) else {
            fatalError("Kernel de Metal inexistente: (name)")
        }
        pipelines[name] = p
        return p
    }

    func makeTexture(_ format: MTLPixelFormat, width: Int, height: Int) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width,
                                                            height: height, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private
        guard let tex = device.makeTexture(descriptor: desc) else {
            throw PipelineError.allocation("textura \(width)x\(height)")
        }
        return tex
    }

    func makeBuffer(length: Int, label: String) throws -> MTLBuffer {
        guard let buf = device.makeBuffer(length: max(length, 16), options: .storageModePrivate) else {
            throw PipelineError.allocation(label)
        }
        buf.label = label
        return buf
    }

    func makeSharedBuffer(length: Int, label: String) throws -> MTLBuffer {
        guard let buf = device.makeBuffer(length: max(length, 16), options: .storageModeShared) else {
            throw PipelineError.allocation(label)
        }
        buf.label = label
        return buf
    }

    /// Lanza un kernel 2D con un hilo por elemento de `width` x `height`.
    func dispatch(_ encoder: MTLComputeCommandEncoder, _ name: String, width: Int, height: Int) {
        let ps = pipeline(name)
        encoder.setComputePipelineState(ps)
        let tw = ps.threadExecutionWidth
        let th = max(1, ps.maxTotalThreadsPerThreadgroup / tw)
        let tg = MTLSize(width: tw, height: min(th, 16), depth: 1)
        let groups = MTLSize(width: (width + tg.width - 1) / tg.width,
                             height: (height + tg.height - 1) / tg.height,
                             depth: 1)
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: tg)
    }
}
