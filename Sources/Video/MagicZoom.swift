import AVFoundation
import Vision

/// Zoom mágico (dolly zoom / efecto vértigo, como el "Magic Zoom" de Xiaomi):
/// mientras caminás, la cámara ajusta el zoom para que la persona quede siempre
/// del mismo tamaño. Si te alejás, el zoom se cierra y el fondo "se viene"
/// encima; si te acercás (empezando con zoom), el fondo se abre.
///
/// Medición: la cara (no se corta con el borde aunque estés cerca, a diferencia
/// del cuerpo). Para no oscilar, el tamaño se pasa a "tamaño sin zoom" con el
/// zoom real que tenía el sensor en ese cuadro (no el pedido): así el lazo no
/// se realimenta con su propio retraso. Mediana de 7 mediciones, zona muerta del
/// 2 % y un acercamiento suave al objetivo en cada cuadro.
final class MagicZoomTracker {
    private let faces = VNDetectFaceRectanglesRequest()
    private let setZoom: (CGFloat) -> Void
    private let currentZoom: () -> CGFloat
    private let onStatus: (String) -> Void
    private let maxZoom: CGFloat
    private var zoom: CGFloat
    private var target: CGFloat
    private var reference: CGFloat?      // tamaño de la cara en pantalla a mantener (px)
    private var history: [CGFloat] = []  // tamaño "sin zoom" de las últimas mediciones
    private var frame = 0
    private var lastSeen = 0
    private var lastCenter: CGPoint?
    private var lastStatus = ""

    /// Cada cuántos cuadros se mide (a 30 fps, 2 → 15 veces por segundo).
    private let every = 2
    /// Fracción del camino al objetivo que se recorre por cuadro.
    private let follow: CGFloat = 0.12

    init(startZoom: CGFloat, maxZoom: CGFloat, currentZoom: @escaping () -> CGFloat,
         setZoom: @escaping (CGFloat) -> Void, onStatus: @escaping (String) -> Void) {
        zoom = max(startZoom, 1)
        target = zoom
        self.maxZoom = max(maxZoom, 1)
        self.currentZoom = currentZoom
        self.setZoom = setZoom
        self.onStatus = onStatus
    }

    /// Se llama en la cola de video, con cada cuadro.
    func handle(_ sample: CMSampleBuffer) {
        frame += 1
        if frame % every == 0, let pb = CMSampleBufferGetImageBuffer(sample) {
            measure(pb)
        }
        // Acercamiento suave al objetivo en cada cuadro (sin saltos).
        let next = zoom + (target - zoom) * follow
        if abs(next - zoom) > 0.002 {
            zoom = next
            setZoom(zoom)
        }
    }

    private func measure(_ pb: CVPixelBuffer) {
        let w = CGFloat(CVPixelBufferGetWidth(pb)), h = CGFloat(CVPixelBufferGetHeight(pb))
        try? VNImageRequestHandler(cvPixelBuffer: pb, options: [:]).perform([faces])
        guard let box = pick((faces.results ?? []).map(\.boundingBox)) else {
            if frame - lastSeen > 45 { status("Zoom mágico: no veo la cara · mantenela en cuadro") }
            return
        }
        lastSeen = frame
        lastCenter = CGPoint(x: box.midX, y: box.midY)
        let onScreen = max(box.width * w, box.height * h)
        let zf = max(currentZoom(), 1)
        history.append(onScreen / zf)
        if history.count > 7 { history.removeFirst() }
        let bare = history.sorted()[history.count / 2]

        guard let ref = reference else {
            // Se fija con la primera medición estable (3 iguales seguidas).
            if history.count >= 3 {
                reference = bare * zf
                zoom = zf
                target = zf
                status("Zoom mágico: cara fijada · caminá despacio hacia atrás")
            }
            return
        }
        let wanted = min(max(ref / max(bare, 1), 1), maxZoom)
        if abs(wanted - target) / target > 0.02 { target = wanted }
        if target >= maxZoom - 0.01 {
            status("Zoom mágico: llegaste al zoom máximo")
        } else if target <= 1.01 && ref / max(bare, 1) < 1 {
            status("Zoom mágico: zoom mínimo · para acercarte, empezá con 2× o más")
        } else {
            status(String(format: "Zoom mágico: %.1f×", target))
        }
    }

    private func status(_ s: String) {
        guard s != lastStatus else { return }
        lastStatus = s
        onStatus(s)
    }

    /// La cara más grande; si ya seguíamos una, la más cercana a su posición.
    private func pick(_ boxes: [CGRect]) -> CGRect? {
        guard !boxes.isEmpty else { return nil }
        if let c = lastCenter {
            return boxes.min { hypot($0.midX - c.x, $0.midY - c.y) < hypot($1.midX - c.x, $1.midY - c.y) }
        }
        return boxes.max { $0.width * $0.height < $1.width * $1.height }
    }
}
