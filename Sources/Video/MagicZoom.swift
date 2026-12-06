import AVFoundation
import Vision

/// Zoom mágico (dolly zoom / efecto vértigo, como el "Magic Zoom" de Xiaomi):
/// mientras caminás, la cámara ajusta el zoom para que la persona quede siempre
/// del mismo tamaño. Si te alejás, el zoom se cierra y el fondo "se viene"
/// encima; si te acercás (empezando con zoom), el fondo se abre.
///
/// Mide el tamaño de la persona en cada cuadro (Vision, cuerpo o torso) y corrige
/// el zoom: tamaño_medido ∝ tamaño_real · zoom, así que para mantener el tamaño
/// de referencia, zoom_nuevo = zoom · referencia / medido (suavizado).
final class MagicZoomTracker {
    private let request: VNDetectHumanRectanglesRequest = {
        let r = VNDetectHumanRectanglesRequest()
        if #available(iOS 15.0, *) { r.upperBodyOnly = true }
        return r
    }()
    private let faces = VNDetectFaceRectanglesRequest()
    private let setZoom: (CGFloat) -> Void
    private let onStatus: (String) -> Void
    private let minZoom: CGFloat
    private let maxZoom: CGFloat
    private var zoom: CGFloat
    private var reference: CGFloat?
    private var frame = 0
    private var lastSeen = 0
    private var lastCenter: CGPoint?

    /// Cada cuántos cuadros se mide (a 30 fps, 3 → 10 veces por segundo).
    private let every = 3
    /// Fracción de la corrección que se aplica por medición (suaviza el temblor).
    private let smoothing: CGFloat = 0.3

    init(startZoom: CGFloat, maxZoom: CGFloat,
         setZoom: @escaping (CGFloat) -> Void, onStatus: @escaping (String) -> Void) {
        zoom = max(startZoom, 1)
        minZoom = 1
        self.maxZoom = max(maxZoom, 1)
        self.setZoom = setZoom
        self.onStatus = onStatus
    }

    /// Se llama en la cola de video, con cada cuadro.
    func handle(_ sample: CMSampleBuffer) {
        frame += 1
        guard frame % every == 0, let pb = CMSampleBufferGetImageBuffer(sample) else { return }
        let w = CGFloat(CVPixelBufferGetWidth(pb)), h = CGFloat(CVPixelBufferGetHeight(pb))
        let handler = VNImageRequestHandler(cvPixelBuffer: pb, options: [:])
        try? handler.perform([request, faces])

        // Cuerpo; si no hay (muy cerca), la cara. Siempre la misma medida una vez fijada.
        var boxes = (request.results ?? []).map(\.boundingBox)
        var usingFace = false
        if boxes.isEmpty {
            boxes = (faces.results ?? []).map(\.boundingBox)
            usingFace = true
        }
        guard let box = pick(boxes) else {
            if frame - lastSeen > 45 { onStatus("Zoom mágico: no veo a la persona") }
            return
        }
        lastSeen = frame
        lastCenter = CGPoint(x: box.midX, y: box.midY)
        // Tamaño en píxeles del lado más largo (no depende de cómo venga rotado el buffer).
        let size = max(box.width * w, box.height * h) * (usingFace ? 3.2 : 1)

        guard let ref = reference else {
            reference = size
            onStatus("Zoom mágico: persona fijada · caminá despacio hacia atrás")
            return
        }
        let target = min(max(zoom * ref / max(size, 1), minZoom), maxZoom)
        let next = zoom + (target - zoom) * smoothing
        if abs(next - zoom) > 0.005 {
            zoom = next
            setZoom(zoom)
        }
        if zoom >= maxZoom - 0.01 {
            onStatus("Zoom mágico: llegaste al zoom máximo")
        } else if zoom <= minZoom + 0.01 && target <= minZoom {
            onStatus("Zoom mágico: zoom mínimo · para acercarte, empezá con 2× o más")
        }
    }

    /// La más grande, y si ya seguíamos a alguien, la más cercana a su posición.
    private func pick(_ boxes: [CGRect]) -> CGRect? {
        guard !boxes.isEmpty else { return nil }
        if let c = lastCenter {
            return boxes.min { d($0, c) < d($1, c) }
        }
        return boxes.max { $0.width * $0.height < $1.width * $1.height }
    }

    private func d(_ r: CGRect, _ c: CGPoint) -> CGFloat {
        hypot(r.midX - c.x, r.midY - c.y)
    }
}
