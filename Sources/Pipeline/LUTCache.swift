import CoreGraphics
import CoreImage
import Foundation
import ImageIO

/// LUTs de las configs (AGC las nombra en el XML: "Minty.png"). Acepta:
/// - PNG en cuadrícula (512×512 = 8×8 cuadros de 64, o cualquier N³ cuadrado),
/// - PNG en tira (N²×N, p. ej. 1024×32),
/// - archivos .cube (Adobe / Resolve).
/// En el PNG el azul elige el cuadro, el rojo avanza en x y el verde en y.
final class LUTCache {
    static let shared = LUTCache()
    private var cache: [String: (size: Int, data: Data)] = [:]
    private let lock = NSLock()

    /// Suelta las LUT decodificadas (se vuelven a leer del disco al usarlas).
    /// Lo llama `MemoryPressure` ante un aviso de memoria o al ir a segundo plano.
    func clear() {
        lock.lock(); cache.removeAll(); lock.unlock()
    }

    func filter(named name: String) -> CIFilter? {
        lock.lock(); defer { lock.unlock() }
        if cache[name] == nil, let url = GCamXMLStore.lutURL(name) {
            cache[name] = url.pathExtension.lowercased() == "cube" ? loadCube(url) : loadPNG(url)
        }
        guard let lut = cache[name] else { return nil }
        let f = CIFilter(name: "CIColorCubeWithColorSpace")
        f?.setValue(lut.size, forKey: "inputCubeDimension")
        f?.setValue(lut.data, forKey: "inputCubeData")
        f?.setValue(CGColorSpace(name: CGColorSpace.sRGB), forKey: "inputColorSpace")
        return f
    }

    private func loadPNG(_ url: URL) -> (Int, Data)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let w = img.width, h = img.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))

        let n: Int, tilesPerRow: Int
        if w == h {
            n = Int((pow(Double(w * h), 1.0 / 3.0)).rounded())
            guard n > 1, n * n * n == w * h, w % n == 0 else { return nil }
            tilesPerRow = w / n
        } else if w == h * h {
            n = h
            tilesPerRow = h
        } else {
            return nil
        }
        var cube = [Float](repeating: 0, count: n * n * n * 4)
        for b in 0..<n {
            let tx = (b % tilesPerRow) * n, ty = (b / tilesPerRow) * n
            for g in 0..<n {
                for r in 0..<n {
                    let p = ((ty + g) * w + tx + r) * 4
                    let i = ((b * n + g) * n + r) * 4
                    cube[i] = Float(px[p]) / 255
                    cube[i + 1] = Float(px[p + 1]) / 255
                    cube[i + 2] = Float(px[p + 2]) / 255
                    cube[i + 3] = 1
                }
            }
        }
        return (n, cube.withUnsafeBufferPointer { Data(buffer: $0) })
    }

    private func loadCube(_ url: URL) -> (Int, Data)? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var n = 0
        var cube: [Float] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("LUT_3D_SIZE") { n = Int(t.split(separator: " ").last ?? "") ?? 0; continue }
            let parts = t.split(separator: " ").compactMap { Float($0) }
            if parts.count == 3, !t.hasPrefix("DOMAIN") { cube += [parts[0], parts[1], parts[2], 1] }
        }
        guard n > 1, cube.count == n * n * n * 4 else { return nil }
        return (n, cube.withUnsafeBufferPointer { Data(buffer: $0) })
    }
}
