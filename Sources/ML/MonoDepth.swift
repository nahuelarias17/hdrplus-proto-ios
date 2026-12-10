import CoreImage
import CoreML
import Vision

/// Profundidad estimada con una sola imagen, como el Retrato de Pixel cuando no hay
/// dual-pixel ni segunda cámara (ultra gran angular, 2× recortado, tele, frontal).
/// Usa Depth Anything V2 small de Apple (CoreML, `DepthAnythingV2SmallF16`): da la
/// disparidad relativa (más = más cerca), así el desenfoque crece con la distancia en vez
/// de ser uniforme detrás de la persona.
///
/// El modelo puede venir dentro de la app (lo baja el build) o en
/// Documents/models/DepthAnythingV2SmallF16.mlpackage; se compila una vez y queda en caché.
/// Sin modelo, el Retrato sigue como antes (segmentación AI + refinado de GCam).
final class MonoDepth {
    static let shared = MonoDepth()
    static let modelName = "DepthAnythingV2SmallF16"

    private let lock = NSLock()
    private var loaded: VNCoreMLModel?
    private var tried = false
    private let ci = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])

    static var documentsPackage: URL {
        GCamPack.documents.appendingPathComponent("models").appendingPathComponent(modelName + ".mlpackage")
    }

    private static var compiledCache: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent(modelName + ".mlmodelc")
    }

    /// Solo mira si el archivo del modelo está (sin cargarlo). Antes cargaba el modelo de
    /// ~50 MB en el hilo principal cada vez que se abría Config y la app se congelaba.
    var isAvailable: Bool {
        let fm = FileManager.default
        return Bundle.main.url(forResource: Self.modelName, withExtension: "mlmodelc") != nil
            || Bundle.main.url(forResource: Self.modelName, withExtension: "mlpackage") != nil
            || fm.fileExists(atPath: Self.compiledCache.path)
            || fm.fileExists(atPath: Self.documentsPackage.path)
    }

    private func model() -> VNCoreMLModel? {
        lock.lock(); defer { lock.unlock() }
        if let loaded { return loaded }
        if tried { return nil }
        tried = true
        let fm = FileManager.default
        var url: URL?
        if let u = Bundle.main.url(forResource: Self.modelName, withExtension: "mlmodelc") {
            url = u
        } else if fm.fileExists(atPath: Self.compiledCache.path) {
            url = Self.compiledCache
        } else {
            let sources = [Bundle.main.url(forResource: Self.modelName, withExtension: "mlpackage"),
                           fm.fileExists(atPath: Self.documentsPackage.path) ? Self.documentsPackage : nil].compactMap { $0 }
            for src in sources {
                guard let compiled = try? MLModel.compileModel(at: src) else { continue }
                try? fm.createDirectory(at: Self.compiledCache.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? fm.removeItem(at: Self.compiledCache)
                url = (try? fm.moveItem(at: compiled, to: Self.compiledCache)) != nil ? Self.compiledCache : compiled
                break
            }
        }
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .all
        guard let url, let ml = try? MLModel(contentsOf: url, configuration: cfg),
              let vn = try? VNCoreMLModel(for: ml) else {
            ShotLog.write("PROFUNDIDAD AI: sin modelo (\(Self.modelName))")
            return nil
        }
        loaded = vn
        return vn
    }

    /// Disparidad relativa normalizada a [0, 1] (1 = cerca), derecha como `image`.
    /// nil si no hay modelo o la salida no sirve.
    func disparity(for image: CIImage) -> CIImage? {
        guard let vn = model() else { return nil }
        let req = VNCoreMLRequest(model: vn)
        req.imageCropAndScaleOption = .scaleFill
        do {
            try VNImageRequestHandler(ciImage: image, options: [:]).perform([req])
        } catch {
            return nil
        }
        var values: [Float] = []
        var w = 0, h = 0
        if let pb = (req.results?.first as? VNPixelBufferObservation)?.pixelBuffer {
            w = CVPixelBufferGetWidth(pb); h = CVPixelBufferGetHeight(pb)
            values = [Float](repeating: 0, count: w * h)
            let img = CIImage(cvPixelBuffer: pb, options: [.colorSpace: NSNull()])
            values.withUnsafeMutableBytes { buf in
                ci.render(img, toBitmap: buf.baseAddress!, rowBytes: w * 4,
                          bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .Rf, colorSpace: nil)
            }
        } else if let arr = (req.results?.first as? VNCoreMLFeatureValueObservation)?.featureValue.multiArrayValue {
            let shape = arr.shape.map { $0.intValue }
            guard shape.count >= 2 else { return nil }
            h = shape[shape.count - 2]; w = shape[shape.count - 1]
            let n = w * h
            guard n > 0, arr.count >= n else { return nil }
            values = [Float](repeating: 0, count: n)
            switch arr.dataType {
            case .float32:
                let p = arr.dataPointer.assumingMemoryBound(to: Float.self)
                for i in 0..<n { values[i] = p[i] }
            case .double:
                let p = arr.dataPointer.assumingMemoryBound(to: Double.self)
                for i in 0..<n { values[i] = Float(p[i]) }
            default:
                for i in 0..<n { values[i] = arr[i].floatValue }
            }
        } else {
            return nil
        }
        guard w > 8, h > 8, let norm = Self.normalize(values) else { return nil }
        // Un CGImage en gris de 8 bits; en CoreImage la fila 0 de un CGImage es arriba,
        // igual que la salida del modelo.
        var bytes = norm.map { UInt8(max(0, min(255, ($0 * 255).rounded()))) }
        guard let ctx = CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let cg = ctx.makeImage() else { return nil }
        return CIImage(cgImage: cg, options: [.colorSpace: NSNull()])
    }

    // MARK: - Bajar el modelo desde la app (si no vino con el build)

    private static let remote = "https://huggingface.co/apple/coreml-depth-anything-v2-small/resolve/main/"
        + modelName + ".mlpackage/"
    private static let parts = ["Manifest.json", "Data/com.apple.CoreML/model.mlmodel",
                                "Data/com.apple.CoreML/weights/weight.bin"]

    /// Baja el modelo de Apple (~50 MB) a Documents/models y lo prepara.
    func download(progress: @escaping (String) -> Void, completion: @escaping (Bool) -> Void) {
        let dst = Self.documentsPackage
        let tmp = dst.deletingLastPathComponent().appendingPathComponent("descarga.mlpackage")
        try? FileManager.default.removeItem(at: tmp)
        func next(_ i: Int) {
            guard i < Self.parts.count else {
                try? FileManager.default.removeItem(at: dst)
                let ok = (try? FileManager.default.moveItem(at: tmp, to: dst)) != nil
                lock.lock(); tried = false; loaded = nil; lock.unlock()
                try? FileManager.default.removeItem(at: Self.compiledCache)
                completion(ok && isAvailable)
                return
            }
            guard let url = URL(string: Self.remote + Self.parts[i]) else { completion(false); return }
            progress("Bajando modelo de profundidad (\(i + 1)/\(Self.parts.count))…")
            URLSession.shared.downloadTask(with: url) { file, resp, _ in
                guard let file, (resp as? HTTPURLResponse)?.statusCode == 200 else { completion(false); return }
                let target = tmp.appendingPathComponent(Self.parts[i])
                try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? FileManager.default.removeItem(at: target)
                guard (try? FileManager.default.moveItem(at: file, to: target)) != nil else { completion(false); return }
                next(i + 1)
            }.resume()
        }
        next(0)
    }

    /// Percentiles 2–98 → [0, 1]; nil si la salida es plana o tiene valores raros.
    private static func normalize(_ v: [Float]) -> [Float]? {
        guard v.allSatisfy({ $0.isFinite }) else { return nil }
        let step = max(v.count / 4096, 1)
        let sample = stride(from: 0, to: v.count, by: step).map { v[$0] }.sorted()
        let lo = sample[Int(Float(sample.count - 1) * 0.02)], hi = sample[Int(Float(sample.count - 1) * 0.98)]
        guard hi - lo > 1e-5 else { return nil }
        return v.map { min(max(($0 - lo) / (hi - lo), 0), 1) }
    }
}
