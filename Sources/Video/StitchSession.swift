import CoreImage
import CoreMedia
import CoreMotion
import CoreVideo
import ImageIO
import Metal
import UniformTypeIdentifiers
import simd

struct StitchParams {
    var mode: UInt32
    var frameCount: UInt32
    var focal: Float
    var thetaMin: Float
    var right: SIMD3<Float>
    var up: SIMD3<Float>
    var fwd: SIMD3<Float>
}

struct FrameRotation {
    var r0: SIMD3<Float>
    var r1: SIMD3<Float>
    var r2: SIMD3<Float>
}

/// Panorama y Photo Sphere: guarda keyframes del video con la orientación del
/// teléfono (CoreMotion) y los proyecta en un cilindro o una esfera
/// (equirectangular), con mezcla suave en las zonas superpuestas.
///
/// Convención de CMAttitude.rotationMatrix: se detecta sola comparando con la
/// gravedad medida en el primer keyframe (filas o columnas = ejes del teléfono).
final class StitchSession {
    enum Kind { case panorama, sphere }

    let kind: Kind
    private let metal: MetalContext
    private let motion = CMMotionManager()
    private let fovLong: Double
    private let maxFrames: Int
    private let frameW: Int, frameH: Int
    private let frames: MTLTexture
    private var rotations: [FrameRotation] = []
    private var forwards: [SIMD3<Float>] = []
    private var transposed: Bool?
    private var cache: CVMetalTextureCache?
    private let lock = NSLock()

    var count: Int { lock.lock(); defer { lock.unlock() }; return rotations.count }
    var capacity: Int { maxFrames }

    init(kind: Kind, metal: MetalContext, fieldOfViewLong: Double) throws {
        self.kind = kind
        self.metal = metal
        fovLong = fieldOfViewLong
        maxFrames = kind == .panorama ? 40 : 72
        frameW = kind == .panorama ? 720 : 540
        frameH = kind == .panorama ? 1280 : 960
        let d = MTLTextureDescriptor()
        d.textureType = .type2DArray
        d.pixelFormat = .rgba8Unorm
        d.width = frameW
        d.height = frameH
        d.arrayLength = maxFrames
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        guard let t = metal.device.makeTexture(descriptor: d) else { throw PipelineError.allocation("keyframes") }
        frames = t
        CVMetalTextureCacheCreate(nil, nil, metal.device, nil, &cache)
        motion.deviceMotionUpdateInterval = 1.0 / 60.0
        motion.startDeviceMotionUpdates(using: .xArbitraryCorrectedZVertical)
    }

    deinit { motion.stopDeviceMotionUpdates() }

    /// Campo visual del lado corto (ancho del keyframe vertical).
    private var fovShort: Double {
        2 * atan(tan(fovLong / 2) * Double(frameW) / Double(frameH))
    }

    private var focal: Float { Float(Double(frameH) / 2 / tan(fovLong / 2)) }

    /// Se llama con cada frame de video; decide si es un keyframe nuevo.
    /// Devuelve true si lo guardó.
    @discardableResult
    func offer(_ sample: CMSampleBuffer) -> Bool {
        guard let dm = motion.deviceMotion, let pb = CMSampleBufferGetImageBuffer(sample) else { return false }
        let r = dm.rotationRate
        if (r.x * r.x + r.y * r.y + r.z * r.z).squareRoot() > 0.6 { return false } // muy rápido: sale movido
        let m = dm.attitude.rotationMatrix
        lock.lock(); defer { lock.unlock() }
        guard rotations.count < maxFrames else { return false }
        if transposed == nil {
            // gravedad (en ejes del teléfono) = R · (0,0,-1) si las filas son los ejes del teléfono.
            let g = dm.gravity
            let rowsGuess = SIMD3<Double>(-m.m13, -m.m23, -m.m33)
            let colsGuess = SIMD3<Double>(-m.m31, -m.m32, -m.m33)
            let gv = SIMD3<Double>(g.x, g.y, g.z)
            transposed = simd_length(colsGuess - gv) < simd_length(rowsGuess - gv)
        }
        let rot = rotation(m)
        let fwd = -rot.r2                       // eje óptico en la referencia
        let minSep: Float = kind == .panorama ? Float(fovShort * 0.35) : Float(fovShort * 0.55)
        for f in forwards where acos(min(max(simd_dot(f, fwd), -1), 1)) < minSep { return false }
        guard store(pb, slice: rotations.count) else { return false }
        rotations.append(rot)
        forwards.append(fwd)
        return true
    }

    private func rotation(_ m: CMRotationMatrix) -> FrameRotation {
        if transposed == true {
            return FrameRotation(r0: SIMD3(Float(m.m11), Float(m.m21), Float(m.m31)),
                                 r1: SIMD3(Float(m.m12), Float(m.m22), Float(m.m32)),
                                 r2: SIMD3(Float(m.m13), Float(m.m23), Float(m.m33)))
        }
        return FrameRotation(r0: SIMD3(Float(m.m11), Float(m.m12), Float(m.m13)),
                             r1: SIMD3(Float(m.m21), Float(m.m22), Float(m.m23)),
                             r2: SIMD3(Float(m.m31), Float(m.m32), Float(m.m33)))
    }

    private func store(_ pb: CVPixelBuffer, slice: Int) -> Bool {
        guard let cache else { return false }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        var cv: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm, w, h, 0, &cv)
        guard let src = cv.flatMap(CVMetalTextureGetTexture),
              let cb = metal.queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return false }
        var s = UInt32(slice)
        enc.setTexture(src, index: 0)
        enc.setTexture(frames, index: 1)
        enc.setBytes(&s, length: 4, index: 0)
        metal.dispatch(enc, "stitch_store", width: frameW, height: frameH)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        return true
    }

    /// Proyecta y mezcla todo. Devuelve JPEG (photo sphere, con metadatos GPano
    /// para que Google Fotos lo muestre en 360°) o HEIC (panorama).
    func render(ciContext: CIContext) throws -> (data: Data, isJPEG: Bool) {
        lock.lock()
        let rots = rotations, fwds = forwards
        lock.unlock()
        guard rots.count >= 2, let first = fwds.first else { throw CameraError.noFrames }
        let upRef = SIMD3<Float>(0, 0, 1)
        var fwd0 = first - simd_dot(first, upRef) * upRef
        if simd_length(fwd0) < 1e-3 { fwd0 = SIMD3(0, 1, 0) }
        fwd0 = simd_normalize(fwd0)
        let right = simd_normalize(simd_cross(fwd0, upRef))

        var p = StitchParams(mode: kind == .panorama ? 0 : 1, frameCount: UInt32(rots.count), focal: focal,
                             thetaMin: 0, right: right, up: upRef, fwd: fwd0)
        let outW: Int, outH: Int
        if kind == .panorama {
            let yaws: [Float] = fwds.map { atan2(simd_dot($0, right), simd_dot($0, fwd0)) }
            let halfFov: Float = Float(fovShort / 2)
            let lo: Float = (yaws.min() ?? 0) - halfFov
            let hi: Float = (yaws.max() ?? 0) + halfFov
            p.thetaMin = lo
            outW = min(Int((hi - lo) * focal), 16_000)
            outH = Int(Float(frameH) * 0.92)
        } else {
            outW = 4096
            outH = 2048
        }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: outW, height: outH,
                                                          mipmapped: false)
        td.usage = [.shaderWrite, .shaderRead]
        td.storageMode = .shared
        guard let dst = metal.device.makeTexture(descriptor: td) else { throw PipelineError.allocation("salida") }
        guard let rotBuf = metal.device.makeBuffer(bytes: rots, length: MemoryLayout<FrameRotation>.stride * rots.count),
              let cb = metal.queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else {
            throw PipelineError.allocation("stitch")
        }
        enc.setTexture(frames, index: 0)
        enc.setTexture(dst, index: 1)
        enc.setBytes(&p, length: MemoryLayout<StitchParams>.stride, index: 0)
        enc.setBuffer(rotBuf, offset: 0, index: 1)
        metal.dispatch(enc, "stitch_render", width: outW, height: outH)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()

        // Fila 0 de la textura = arriba de la imagen (así la escribe stitch_render).
        var bytes = [UInt8](repeating: 0, count: outW * outH * 4)
        dst.getBytes(&bytes, bytesPerRow: outW * 4, from: MTLRegionMake2D(0, 0, outW, outH), mipmapLevel: 0)
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let cg = CGImage(width: outW, height: outH, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: outW * 4,
                               space: srgb, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw PipelineError.output
        }
        let data = NSMutableData()
        let isJPEG = kind == .sphere
        let type = (isJPEG ? UTType.jpeg : UTType.heic).identifier as CFString
        guard let dest = CGImageDestinationCreateWithData(data, type, 1, nil) else { throw PipelineError.output }
        if isJPEG, let meta = Self.gpano(width: outW, height: outH) {
            CGImageDestinationAddImageAndMetadata(dest, cg, meta, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        } else {
            CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        }
        guard CGImageDestinationFinalize(dest) else { throw PipelineError.output }
        return (data as Data, isJPEG)
    }

    /// Metadatos XMP GPano (equirectangular, esfera completa).
    private static func gpano(width: Int, height: Int) -> CGImageMetadata? {
        let meta = CGImageMetadataCreateMutable()
        let ns = "http://ns.google.com/photos/1.0/panorama/" as CFString
        guard CGImageMetadataRegisterNamespaceForPrefix(meta, ns, "GPano" as CFString, nil) else { return nil }
        let values: [(String, Any)] = [
            ("ProjectionType", "equirectangular"), ("UsePanoramaViewer", "True"),
            ("FullPanoWidthPixels", width), ("FullPanoHeightPixels", height),
            ("CroppedAreaImageWidthPixels", width), ("CroppedAreaImageHeightPixels", height),
            ("CroppedAreaLeftPixels", 0), ("CroppedAreaTopPixels", 0),
        ]
        for (k, v) in values {
            CGImageMetadataSetValueWithPath(meta, nil, "GPano:\(k)" as CFString, "\(v)" as CFString)
        }
        return meta
    }
}
