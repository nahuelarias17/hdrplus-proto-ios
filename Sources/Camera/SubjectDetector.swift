import AVFoundation
import Vision

/// Sujetos del visor con Vision (todo en el teléfono, sin modelos externos):
/// caras, personas y perros/gatos, unas 7–8 veces por segundo. Como la cámara del
/// Pixel, la cara principal manda el foco y la exposición cuando no se tocó nada,
/// y tocar un sujeto lo sigue con su recuadro real (FocusTracker).
///
/// Coordenadas de salida: las de dispositivo (0…1, las de focusPointOfInterest y
/// de `layerRectConverted(fromMetadataOutputRect:)`), igual que FocusTracker.
final class SubjectDetector {
    enum Kind: String {
        case face = "Cara", person = "Persona", dog = "Perro", cat = "Gato", object = "Objeto"
    }

    struct Subject: Identifiable, Equatable {
        let id: Int
        var kind: Kind
        /// Recuadro en coordenadas de dispositivo.
        var rect: CGRect
        /// Cuadros seguidos sin volver a verlo (se borra a los 3).
        var misses = 0
    }

    /// Los cuadros llegan girados a vertical (Retrato) en vez de como el sensor.
    var rotated = false
    /// Sujetos actuales (ya suavizados). Se llama en la cola propia del detector.
    var onUpdate: (([Subject]) -> Void)?
    /// Recuadro del objeto tocado (saliencia), para el seguimiento.
    var onRefined: ((CGRect) -> Void)?
    /// Cámara AI de MIUI: clasificar la escena (cada 2 análisis ≈ 270 ms, como el
    /// setASDPeriod(300) de MIUI) y entregar las etiquetas (identificador, confianza).
    var classifyScenes = false
    var onScene: (([(String, Float)]) -> Void)?
    private var analysis = 0
    private let classify = VNClassifyImageRequest()

    private let queue = DispatchQueue(label: "hdrplus.subjects", qos: .utility)
    private let lock = NSLock()
    private var busy = false
    private var frame = 0
    private var nextID = 1
    private var subjects: [Subject] = []
    private var pendingTap: CGPoint?

    private let faces = VNDetectFaceRectanglesRequest()
    private let humans: VNDetectHumanRectanglesRequest = {
        let r = VNDetectHumanRectanglesRequest()
        r.upperBodyOnly = false
        return r
    }()
    private let animals = VNRecognizeAnimalsRequest()
    private let objectness = VNGenerateObjectnessBasedSaliencyImageRequest()

    /// Pide el recuadro del objeto que hay en el punto tocado (coordenadas de
    /// dispositivo); llega por `onRefined` con el próximo cuadro si se encuentra.
    func refine(at devicePoint: CGPoint) {
        lock.lock(); pendingTap = devicePoint; lock.unlock()
    }

    func reset() {
        lock.lock(); subjects = []; pendingTap = nil; lock.unlock()
        onUpdate?([])
    }

    /// Se llama con cada cuadro del visor (cola de video). Si el análisis anterior
    /// sigue en curso, el cuadro se descarta: nunca frena al visor ni a la ráfaga.
    func process(_ sampleBuffer: CMSampleBuffer) {
        frame &+= 1
        guard frame % 4 == 0, let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lock.lock()
        if busy { lock.unlock(); return }
        busy = true
        let tap = pendingTap
        pendingTap = nil
        lock.unlock()
        queue.async { [self] in
            autoreleasepool { analyze(pb, tap: tap) }
            lock.lock(); busy = false; lock.unlock()
        }
    }

    private func analyze(_ pb: CVPixelBuffer, tap: CGPoint?) {
        let handler = VNImageRequestHandler(cvPixelBuffer: pb, orientation: .up, options: [:])
        var reqs: [VNRequest] = [faces, humans, animals]
        if tap != nil { reqs.append(objectness) }
        analysis &+= 1
        let doScene = classifyScenes && analysis % 2 == 0
        if doScene { reqs.append(classify) }
        try? handler.perform(reqs)

        var found: [(Kind, CGRect)] = []
        for f in (faces.results ?? []).prefix(6) where f.confidence > 0.5 {
            found.append((.face, toDevice(f.boundingBox)))
        }
        for a in (animals.results ?? []).prefix(4) {
            guard let l = a.labels.first, l.confidence > 0.5 else { continue }
            found.append((l.identifier == VNAnimalIdentifier.cat.rawValue ? .cat : .dog, toDevice(a.boundingBox)))
        }
        let faceRects = found.filter { $0.0 == .face }.map(\.1)
        for h in (humans.results ?? []).prefix(4) where h.confidence > 0.75 {
            let r = toDevice(h.boundingBox)
            // Una persona con la cara visible se marca solo por la cara (menos cajas).
            if faceRects.contains(where: { r.intersects($0) }) { continue }
            found.append((.person, r))
        }

        if let tap {
            if let r = saliencyBox(containing: tap) { onRefined?(r) }
        }

        if doScene {
            let labels = (classify.results ?? []).filter { $0.confidence > 0.1 }
                .sorted { $0.confidence > $1.confidence }.prefix(12).map { ($0.identifier, $0.confidence) }
            onScene?(Array(labels))
        }

        lock.lock()
        subjects = Self.match(old: subjects, found: found, nextID: &nextID)
        let out = subjects.filter { $0.misses == 0 }
        lock.unlock()
        onUpdate?(out)
    }

    /// Objeto (saliencia por "objetualidad" de Vision) que contiene el toque.
    private func saliencyBox(containing p: CGPoint) -> CGRect? {
        guard let obs = objectness.results?.first as? VNSaliencyImageObservation else { return nil }
        let boxes = (obs.salientObjects ?? []).map { toDevice($0.boundingBox) }
        return boxes.filter { $0.insetBy(dx: -0.03, dy: -0.03).contains(p) && $0.width * $0.height < 0.6 }
            .min { $0.width * $0.height < $1.width * $1.height }
    }

    /// Vision: origen abajo a la izquierda en la orientación del cuadro → dispositivo.
    private func toDevice(_ b: CGRect) -> CGRect {
        if rotated {
            // Mismo giro que FocusTracker: dispositivo (x, y) = (1 − vy, 1 − vx).
            return CGRect(x: 1 - b.maxY, y: 1 - b.maxX, width: b.height, height: b.width)
        }
        return CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)
    }

    /// Suavizado entre cuadros: cada detección se une con el sujeto anterior del
    /// mismo tipo que más se le superpone y el recuadro se mueve a mitad de camino
    /// (sin temblor ni parpadeo). Lo que no aparece aguanta 2 cuadros.
    private static func match(old: [Subject], found: [(Kind, CGRect)], nextID: inout Int) -> [Subject] {
        var pool = old
        var out: [Subject] = []
        for (k, r) in found {
            let best = pool.indices.filter { pool[$0].kind == k }
                .map { ($0, iou(pool[$0].rect, r)) }
                .max { $0.1 < $1.1 }
            if let best, best.1 > 0.2 {
                var s = pool.remove(at: best.0)
                s.rect = lerp(s.rect, r, 0.5)
                s.misses = 0
                out.append(s)
            } else {
                out.append(Subject(id: nextID, kind: k, rect: r))
                nextID &+= 1
            }
        }
        for var s in pool where s.misses < 2 {
            s.misses += 1
            out.append(s)
        }
        return out
    }

    private static func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let i = a.intersection(b)
        guard !i.isNull else { return 0 }
        let inter = i.width * i.height
        return inter / max(a.width * a.height + b.width * b.height - inter, 1e-6)
    }

    private static func lerp(_ a: CGRect, _ b: CGRect, _ t: CGFloat) -> CGRect {
        CGRect(x: a.minX + (b.minX - a.minX) * t, y: a.minY + (b.minY - a.minY) * t,
               width: a.width + (b.width - a.width) * t, height: a.height + (b.height - a.height) * t)
    }

    /// Sujeto principal para medir: la cara más grande; si no hay, el animal más
    /// grande; si no, la persona más grande (su centro).
    static func meteringPoint(_ s: [Subject]) -> CGPoint? {
        func biggest(_ k: [Kind]) -> Subject? {
            s.filter { k.contains($0.kind) }.max { $0.rect.width * $0.rect.height < $1.rect.width * $1.rect.height }
        }
        if let f = biggest([.face]), f.rect.width * f.rect.height > 0.002 { return CGPoint(x: f.rect.midX, y: f.rect.midY) }
        if let a = biggest([.dog, .cat]) { return CGPoint(x: a.rect.midX, y: a.rect.midY) }
        if let p = biggest([.person]), p.rect.width * p.rect.height > 0.02 {
            return CGPoint(x: p.rect.midX, y: p.rect.midY)
        }
        return nil
    }
}
