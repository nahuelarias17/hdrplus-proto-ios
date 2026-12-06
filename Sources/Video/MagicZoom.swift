import AVFoundation
import Vision

/// Zoom mágico (dolly zoom / efecto vértigo, como el "Magic Zoom" de Xiaomi):
/// mientras caminás, el encuadre se ajusta para que la persona quede siempre del
/// mismo tamaño. Si te alejás, el zoom se cierra y el fondo "se viene" encima;
/// si te acercás (empezando con zoom), el fondo se abre.
///
/// El zoom es digital y por cuadro: el sensor graba en 4K a 60 fps sin tocar
/// su zoom (moverlo en vivo da saltos y la estabilización re-encuadra, y el fondo
/// "parpadea"), y cada cuadro se recorta y reescala en la GPU con escala
/// continua. La cara se mide sobre el cuadro completo, así que no hay
/// realimentación: zoom = tamaño de referencia / tamaño actual.
final class MagicZoomTracker {
    private let faces = VNDetectFaceRectanglesRequest()
    private let visionQueue = DispatchQueue(label: "magiczoom.vision", qos: .userInitiated)
    private let lock = NSLock()
    private let onZoom: (CGFloat) -> Void
    private let onStatus: (String) -> Void
    private let maxZoom: CGFloat
    private let orientation: CGImagePropertyOrientation

    // Protegido por lock (lo escribe la cola de Vision, lo lee la de video).
    private var target: CGFloat
    private var busy = false

    // Solo en la cola de Vision.
    private var reference: CGFloat?      // tamaño de cara en pantalla a mantener
    private var history: [CGFloat] = []
    private var lastCenter: CGPoint?
    private var missing = 0
    private var lastStatus = ""

    // Solo en la cola de video.
    private var zoom: CGFloat
    private var velocity: CGFloat = 0

    init(startZoom: CGFloat, maxZoom: CGFloat, upsideDown: Bool,
         onZoom: @escaping (CGFloat) -> Void, onStatus: @escaping (String) -> Void) {
        zoom = max(startZoom, 1)
        target = zoom
        self.maxZoom = max(maxZoom, 1)
        orientation = upsideDown ? .down : .up
        self.onZoom = onZoom
        self.onStatus = onStatus
    }

    /// Cada cuadro (cola de video): lanza una medición si Vision está libre y
    /// devuelve el zoom suavizado para este cuadro.
    func nextZoom(for pb: CVPixelBuffer, dt: CGFloat) -> CGFloat {
        lock.lock()
        let t = target
        let launch = !busy
        if launch { busy = true }
        lock.unlock()
        if launch {
            visionQueue.async { [self] in
                measure(pb)
                lock.lock(); busy = false; lock.unlock()
            }
        }
        // Resorte críticamente amortiguado (~0.35 s): sigue al objetivo sin
        // saltos ni rebotes, igual a 30 o 60 fps.
        let omega: CGFloat = 2 * .pi / 0.35 * 0.5
        let d = min(max(dt, 1.0 / 120), 0.1)
        let accel = omega * omega * (t - zoom) - 2 * omega * velocity
        velocity += accel * d
        zoom = min(max(zoom + velocity * d, 1), maxZoom)
        onZoom(zoom)
        return zoom
    }

    private func measure(_ pb: CVPixelBuffer) {
        let w = CGFloat(CVPixelBufferGetWidth(pb)), h = CGFloat(CVPixelBufferGetHeight(pb))
        try? VNImageRequestHandler(cvPixelBuffer: pb, orientation: orientation, options: [:]).perform([faces])
        guard let box = pick((faces.results ?? []).map(\.boundingBox)) else {
            missing += 1
            if missing > 20 { status("Zoom mágico: no veo la cara · mantenela en cuadro") }
            return
        }
        missing = 0
        lastCenter = CGPoint(x: box.midX, y: box.midY)
        history.append(max(box.width * w, box.height * h))
        if history.count > 5 { history.removeFirst() }
        let size = history.sorted()[history.count / 2]

        lock.lock()
        let current = target
        lock.unlock()
        guard let ref = reference else {
            if history.count >= 3 {
                reference = size * current      // tamaño en pantalla al empezar
                status("Zoom mágico: cara fijada · caminá despacio hacia atrás")
            }
            return
        }
        let raw = ref / max(size, 1)
        let wanted = min(max(raw, 1), maxZoom)
        if abs(wanted - current) / current > 0.01 {
            lock.lock(); target = wanted; lock.unlock()
        }
        if wanted >= maxZoom - 0.01 {
            status("Zoom mágico: llegaste al zoom máximo")
        } else if raw < 1 {
            status("Zoom mágico: zoom mínimo · para acercarte, empezá con 2× o más")
        } else {
            status("Zoom mágico: grabando")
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
