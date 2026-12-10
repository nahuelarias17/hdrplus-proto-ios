import AVFoundation
import Vision

/// Botón TF de LMC (seguimiento de foco): sigue al sujeto tocado en los cuadros
/// del visor con Vision y devuelve dónde está, en coordenadas de dispositivo
/// (0…1, las de focusPointOfInterest).
final class FocusTracker {
    /// Los cuadros llegan girados a vertical (Retrato) en vez de como el sensor.
    var rotated = false
    /// Nueva posición del sujeto; nil = se perdió.
    var onMove: ((CGPoint?) -> Void)?

    private let lock = NSLock()
    private var request: VNTrackObjectRequest?
    private var handler = VNSequenceRequestHandler()
    private var frame = 0

    var isTracking: Bool {
        lock.lock(); defer { lock.unlock() }
        return request != nil
    }

    func start(devicePoint p: CGPoint) {
        // Vision usa origen abajo a la izquierda, en la orientación del cuadro.
        let c = rotated ? CGPoint(x: 1 - p.y, y: 1 - p.x) : CGPoint(x: p.x, y: 1 - p.y)
        let s: CGFloat = 0.14
        let box = CGRect(x: min(max(c.x - s / 2, 0), 1 - s), y: min(max(c.y - s / 2, 0), 1 - s), width: s, height: s)
        begin(box)
    }

    /// Sigue un sujeto ya recortado (cara, persona, mascota u objeto) con su
    /// recuadro real, en coordenadas de dispositivo.
    func start(deviceRect d: CGRect) {
        let v = rotated
            ? CGRect(x: 1 - d.maxY, y: 1 - d.maxX, width: d.height, height: d.width)
            : CGRect(x: d.minX, y: 1 - d.maxY, width: d.width, height: d.height)
        begin(v.intersection(CGRect(x: 0, y: 0, width: 1, height: 1)))
    }

    private func begin(_ box: CGRect) {
        guard !box.isNull, box.width > 0.01, box.height > 0.01 else { return }
        let r = VNTrackObjectRequest(detectedObjectObservation: VNDetectedObjectObservation(boundingBox: box))
        r.trackingLevel = .fast
        lock.lock()
        request = r
        handler = VNSequenceRequestHandler()
        lock.unlock()
    }

    func stop() {
        lock.lock(); request = nil; lock.unlock()
    }

    /// Se llama con cada cuadro del visor (cola de video).
    func process(_ sampleBuffer: CMSampleBuffer) {
        frame &+= 1
        guard frame % 2 == 0, let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lock.lock(); let r = request, h = handler; lock.unlock()
        guard let r else { return }
        do {
            try h.perform([r], on: pb)
        } catch {
            stop(); onMove?(nil); return
        }
        guard let o = r.results?.first as? VNDetectedObjectObservation, o.confidence > 0.3 else {
            stop(); onMove?(nil); return
        }
        r.inputObservation = o
        let b = o.boundingBox
        onMove?(rotated ? CGPoint(x: 1 - b.midY, y: 1 - b.midX) : CGPoint(x: b.midX, y: 1 - b.midY))
    }
}
