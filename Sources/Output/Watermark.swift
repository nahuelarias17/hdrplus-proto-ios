import CoreImage
import UIKit

/// Marca de agua de las fotos (AGC: pref_photo_watermark, pref_watermark_type,
/// pref_watermark_title, pref_watermark_logo, pref_watermark_bg).
enum WatermarkStyle: String, Codable, CaseIterable, Identifiable {
    case none = "Ninguna"
    case text = "Texto sobre la foto"
    case frame = "Marco blanco abajo"
    var id: String { rawValue }
}

/// Lo que se dibuja en un disparo.
struct WatermarkSpec {
    var style: WatermarkStyle
    var title: String
    var info: String
    var logo: UIImage?
}

enum Watermark {
    static var logoURL: URL { GCamPack.documents.appendingPathComponent("watermark_logo.png") }

    static func loadLogo() -> UIImage? { UIImage(contentsOfFile: logoURL.path) }

    /// Copia la imagen elegida como logo. Devuelve si quedó.
    static func importLogo(_ url: URL) -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let img = UIImage(contentsOfFile: url.path), let png = img.pngData() else { return false }
        return (try? png.write(to: logoURL, options: .atomic)) != nil
    }

    static func removeLogo() { try? FileManager.default.removeItem(at: logoURL) }

    static func apply(_ spec: WatermarkSpec, to img: CIImage) -> CIImage {
        let e = img.extent
        let w = e.width, h = e.height
        let short = min(w, h)
        switch spec.style {
        case .none:
            return img
        case .frame:
            // Barra blanca debajo de la foto (como los marcos de Leica/Xiaomi).
            let bar = (short * 0.09).rounded()
            guard let band = render(CGSize(width: w, height: bar), spec, framed: true) else { return img }
            let photo = img.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY + bar))
            return photo.composited(over: CIImage(cgImage: band))
        case .text:
            let bar = (short * 0.07).rounded()
            guard let band = render(CGSize(width: w, height: bar), spec, framed: false) else { return img }
            let overlay = CIImage(cgImage: band).transformed(by: CGAffineTransform(translationX: e.minX, y: e.minY))
            return overlay.composited(over: img)
        }
    }

    private static func render(_ size: CGSize, _ spec: WatermarkSpec, framed: Bool) -> CGImage? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = framed
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let h = size.height
            if framed {
                UIColor.white.setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
            }
            let pad = h * 0.4
            var x = pad
            if let logo = spec.logo, logo.size.height > 0 {
                let lh = h * 0.55
                let lw = lh * logo.size.width / logo.size.height
                logo.draw(in: CGRect(x: x, y: (h - lh) / 2, width: lw, height: lh))
                x += lw + pad * 0.6
            }
            var title: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: h * 0.32, weight: .semibold),
                .foregroundColor: framed ? UIColor.black : UIColor.white,
            ]
            var info: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedDigitSystemFont(ofSize: h * 0.22, weight: .regular),
                .foregroundColor: framed ? UIColor.darkGray : UIColor.white.withAlphaComponent(0.9),
            ]
            if !framed {
                let shadow = NSShadow()
                shadow.shadowColor = UIColor.black.withAlphaComponent(0.6)
                shadow.shadowBlurRadius = h * 0.06
                shadow.shadowOffset = .zero
                title[.shadow] = shadow
                info[.shadow] = shadow
            }
            if !spec.title.isEmpty {
                let t = NSAttributedString(string: spec.title, attributes: title)
                let s = t.size()
                t.draw(at: CGPoint(x: x, y: (h - s.height) / 2))
            }
            if !spec.info.isEmpty {
                let t = NSAttributedString(string: spec.info, attributes: info)
                let s = t.size()
                t.draw(at: CGPoint(x: size.width - pad - s.width, y: (h - s.height) / 2))
            }
        }
        return image.cgImage
    }
}
