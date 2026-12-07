import AVFoundation
import Vision

/// Recorte del Zoom mágico para un cuadro: zoom (≥ 1) y centro del recorte, en
/// coordenadas normalizadas de la imagen orientada (x a la derecha, y hacia abajo).
struct DollyCut {
    var zoom: CGFloat
    var center: CGPoint
}

/// Zoom mágico (dolly zoom), portado de `DollyZoomPipeline` de libDollyZoom.so
/// (cámara de Xiaomi). El flujo es el mismo, con las piezas de Android
/// cambiadas por las nativas de Apple:
///
/// - Xiaomi: `FaceDet::detectFace` → `getHumanUpperBoxByFaceBox` (caja de cuerpo
///   desde la cara). iOS: `VNDetectFaceRectanglesRequest` +
///   `VNDetectHumanRectanglesRequest` (torso), con la misma regla de respaldo.
/// - Xiaomi: puntos ORB sobre la persona + `findAffineTransform`, que da
///   (tx, ty, ángulo, escala) respecto del primer cuadro. iOS: `VNTrackObjectRequest`
///   (tracker acelerado) sobre la caja de la persona; escala = tamaño de
///   referencia / tamaño actual y traslación = corrimiento del centro.
/// - `smoothTransParams` (modo 1): EMA con α = 0.2 sobre los parámetros. Encima,
///   un resorte por cuadro para que el recorte corra a 60 fps aunque Vision mida
///   más lento.
/// - `update_cut_box`: el recorte arranca con un margen de 0.1 (zoom 1/0.9), así
///   hay lugar para correr el encuadre desde el primer cuadro.
/// - Estados `RUN_STATE` de MediaEffectCamera: WAITING, INITIALIZED, RUNNING,
///   NORMAL_END (zoom > 4: se corta la grabación), BAD_ALGO y MOVE_OUT_FRAME.
final class MagicZoomTracker {
    enum State: Equatable {
        case waiting        // buscando a la persona
        case initialized    // persona fijada, midiendo la referencia
        case running
        case normalEnd      // llegó al zoom máximo: se corta solo
        case badAlgo        // se perdió el seguimiento
        case moveOutFrame   // la persona sale del cuadro
    }

    /// Caja guía de Xiaomi en horizontal (L 0.4, R 0.6, T 0.17, B 0.87).
    static let referBox = CGRect(x: 0.4, y: 0.17, width: 0.2, height: 0.70)
    /// En vertical (Xiaomi rota el cuadro con SetRotation): la misma guía, más ancha.
    static let referBoxPortrait = CGRect(x: 0.3, y: 0.15, width: 0.4, height: 0.6)
    private let guideBox: CGRect
    /// `cut margin` (0x878 = 0.1 en el constructor de DollyZoomPipeline).
    static let cutMargin: CGFloat = 0.1
    /// smoothTransParams, modo 1.
    static let emaPrevious: CGFloat = 0.05

    private let visionQueue = DispatchQueue(label: "magiczoom.vision", qos: .userInitiated)
    private let lock = NSLock()
    private let orientation: CGImagePropertyOrientation
    private let maxZoom: CGFloat
    private let startZoom: CGFloat
    private let onZoom: (CGFloat) -> Void
    private let onStatus: (String) -> Void
    private let onState: (State) -> Void

    // Protegido por lock: lo escribe la cola de Vision y lo lee la de video.
    private var target: DollyCut
    private var busy = false
    private var state: State = .waiting

    // Solo en la cola de Vision.
    private let faces = VNDetectFaceRectanglesRequest()
    private let humans: VNDetectHumanRectanglesRequest = {
        let r = VNDetectHumanRectanglesRequest()
        r.upperBodyOnly = true
        return r
    }()
    private var sequence = VNSequenceRequestHandler()
    private var track: VNTrackObjectRequest?
    private var lastBox: CGRect?             // última caja buena (orientada, y hacia abajo)
    private var samples: [(size: CGFloat, center: CGPoint)] = []
    private var refSize: CGFloat = 0         // tamaño de la persona al fijar
    private var refCenter = CGPoint(x: 0.5, y: 0.5)
    private var refZoom: CGFloat = 1
    private var params: (scale: CGFloat, tx: CGFloat, ty: CGFloat)?
    // Escala por la cara (Xiaomi mide la cara): el recuadro del tracker cambia de tamaño
    // solo (cabeza que gira o mira abajo) y el zoom lo seguía: la cara crecía y se cortaba.
    private var lastFace: CGRect?
    private var refFace: CGFloat = 0
    private var recentScales: [CGFloat] = []
    private var lowConfidence = 0
    private var lastStatus = ""

    // Solo en la cola de video.
    private var cut: DollyCut
    private var velocity = (z: CGFloat(0), x: CGFloat(0), y: CGFloat(0))

    init(startZoom: CGFloat, maxZoom: CGFloat, upsideDown: Bool, portrait: Bool = false,
         onZoom: @escaping (CGFloat) -> Void,
         onStatus: @escaping (String) -> Void,
         onState: @escaping (State) -> Void = { _ in }) {
        self.startZoom = max(startZoom, 1 / (1 - Self.cutMargin))
        self.maxZoom = max(maxZoom, self.startZoom)
        orientation = upsideDown ? .down : .up
        guideBox = portrait ? Self.referBoxPortrait : Self.referBox
        cut = DollyCut(zoom: self.startZoom, center: CGPoint(x: 0.5, y: 0.5))
        target = cut
        self.onZoom = onZoom
        self.onStatus = onStatus
        self.onState = onState
    }

    var currentState: State { lock.lock(); defer { lock.unlock() }; return state }

    // MARK: - Cola de video

    /// Cada cuadro: lanza una medición si Vision está libre y devuelve el
    /// recorte suavizado para este cuadro.
    func nextCut(for pb: CVPixelBuffer, dt: CGFloat) -> DollyCut {
        lock.lock()
        let t = target
        let launch = !busy && state != .normalEnd
        if launch { busy = true }
        lock.unlock()
        if launch {
            visionQueue.async { [self] in
                measure(pb)
                lock.lock(); busy = false; lock.unlock()
            }
        }
        // Resorte críticamente amortiguado (~0.3 s), igual a 30 o 60 fps.
        let omega: CGFloat = 2 * .pi / 0.14
        let d = min(max(dt, 1.0 / 120), 0.1)
        func spring(_ x: inout CGFloat, _ v: inout CGFloat, _ goal: CGFloat) {
            v += (omega * omega * (goal - x) - 2 * omega * v) * d
            x += v * d
        }
        spring(&cut.zoom, &velocity.z, t.zoom)
        spring(&cut.center.x, &velocity.x, t.center.x)
        spring(&cut.center.y, &velocity.y, t.center.y)
        cut.zoom = min(max(cut.zoom, 1), maxZoom)
        cut.center = Self.clampCenter(cut.center, zoom: cut.zoom)
        onZoom(cut.zoom)
        return cut
    }

    /// El recorte (1/zoom del cuadro) no puede salirse de la imagen.
    static func clampCenter(_ c: CGPoint, zoom: CGFloat) -> CGPoint {
        let half = 0.5 / max(zoom, 1)
        return CGPoint(x: min(max(c.x, half), 1 - half), y: min(max(c.y, half), 1 - half))
    }

    // MARK: - Cola de Vision

    private func measure(_ pb: CVPixelBuffer) {
        if track == nil {
            seed(pb)
            return
        }
        guard let req = track else { return }
        do {
            try sequence.perform([req], on: pb, orientation: orientation)
        } catch {
            lost(pb)
            return
        }
        guard let obs = req.results?.first as? VNDetectedObjectObservation else { lost(pb); return }
        req.inputObservation = obs
        if obs.confidence < 0.3 {
            lowConfidence += 1
            if lowConfidence > 6 { lost(pb) }
            return
        }
        lowConfidence = 0
        let box = Self.flipY(obs.boundingBox)
        lastBox = box
        update(with: box, face: face(in: pb, near: lastFace?.center ?? CGPoint(x: box.midX, y: box.minY + box.height * 0.2)))
    }

    /// WAITING: busca la cara (preferida dentro de la caja guía) y su torso.
    private func seed(_ pb: CVPixelBuffer) {
        guard let box = detectPerson(pb, near: nil) else {
            status("Zoom mágico: poné a la persona en el centro del cuadro")
            return
        }
        startTracking(box)
        samples.removeAll()
        set(.initialized)
        status("Zoom mágico: persona fijada · quedate quieto un momento")
    }

    /// Cara más cercana a la anterior (orientada, y hacia abajo).
    private func face(in pb: CVPixelBuffer, near: CGPoint) -> CGRect? {
        let handler = VNImageRequestHandler(cvPixelBuffer: pb, orientation: orientation, options: [:])
        try? handler.perform([faces])
        let boxes = (faces.results ?? []).map { Self.flipY($0.boundingBox) }
        guard let f = boxes.min(by: { dist($0.center, near) < dist($1.center, near) }), dist(f.center, near) < 0.2 else { return nil }
        return f
    }

    /// Cara + torso → caja a seguir (orientada, y hacia abajo).
    private func detectPerson(_ pb: CVPixelBuffer, near: CGPoint?) -> CGRect? {
        let handler = VNImageRequestHandler(cvPixelBuffer: pb, orientation: orientation, options: [:])
        try? handler.perform([faces, humans])
        let faceBoxes = (faces.results ?? []).map { Self.flipY($0.boundingBox) }
        let bodyBoxes = (humans.results ?? []).map { Self.flipY($0.boundingBox) }
        let face: CGRect?
        if let near {
            face = faceBoxes.min { dist($0.center, near) < dist($1.center, near) }
        } else {
            let guide = guideBox.insetBy(dx: -0.1, dy: -0.05)
            let inGuide = faceBoxes.filter { guide.contains($0.center) }
            face = (inGuide.isEmpty ? faceBoxes : inGuide).max { $0.area < $1.area }
        }
        if let face {
            // El torso que contiene la cara; si no hay, la caja desde la cara
            // como getHumanUpperBoxByFaceBox (ancho ~2.6 caras, alto ~3.2 caras).
            if let body = bodyBoxes.filter({ $0.contains(face.center) }).max(by: { $0.area < $1.area }) {
                return body.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            }
            let w = face.width * 2.6, h = face.height * 3.2
            let r = CGRect(x: face.midX - w / 2, y: face.minY - face.height * 0.3, width: w, height: h)
            return r.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        // Sin cara (de espaldas o lejos): el torso más cercano al centro / a la última posición.
        let anchor = near ?? CGPoint(x: guideBox.midX, y: guideBox.midY)
        return bodyBoxes.min { dist($0.center, anchor) < dist($1.center, anchor) }
    }

    private func startTracking(_ box: CGRect) {
        let obs = VNDetectedObjectObservation(boundingBox: Self.flipY(box))
        let req = VNTrackObjectRequest(detectedObjectObservation: obs)
        req.trackingLevel = .accurate
        sequence = VNSequenceRequestHandler()
        track = req
        lastBox = box
        lowConfidence = 0
    }

    /// Se perdió el tracker: re-detecta cerca de la última posición y sigue con
    /// la misma referencia (corregida por el cambio de caja), sin saltos.
    private func lost(_ pb: CVPixelBuffer) {
        guard let last = lastBox else { track = nil; set(.waiting); return }
        if let box = detectPerson(pb, near: last.center), dist(box.center, last.center) < 0.25 {
            if refSize > 0 { refSize *= Self.size(box) / max(Self.size(last), 1e-4) }
            startTracking(box)
            return
        }
        lowConfidence += 1
        if lowConfidence > 45 {     // ~1.5 s sin encontrarla
            set(.badAlgo)
            status("Zoom mágico: perdí a la persona · volvé a encuadrarla")
            track = nil
            lowConfidence = 0
        }
    }

    /// Escala y traslación respecto de la referencia → caja de recorte
    /// (update_cut_box + getFinalResultCutBox).
    private func update(with box: CGRect, face: CGRect?) {
        let size = Self.size(box)
        let center = box.center
        if let face { lastFace = face }
        if refSize == 0 {
            if let face { refFace = refFace == 0 ? Self.size(face) : (refFace * CGFloat(samples.count) + Self.size(face)) / CGFloat(samples.count + 1) }
            samples.append((size, center))
            guard samples.count >= 5 else { return }
            let sizes = samples.map { $0.size }.sorted()
            refSize = sizes[sizes.count / 2]
            let n = CGFloat(samples.count)
            refCenter = CGPoint(x: samples.reduce(0) { $0 + $1.center.x } / n,
                                y: samples.reduce(0) { $0 + $1.center.y } / n)
            lock.lock(); refZoom = target.zoom; lock.unlock()
            set(.running)
            status("Zoom mágico: grabando · caminá despacio hacia atrás")
            return
        }

        // La persona sale del cuadro (MOVE_OUT_FRAME).
        if box.minX < 0.01 || box.maxX > 0.99 {
            set(.moveOutFrame)
            status("Zoom mágico: la persona se sale del cuadro")
            return
        }

        // Parámetros del cuadro (escala y traslación) + EMA de smoothTransParams.
        // Escala: la de la cara si se ve (y hay referencia), si no la del tracker; mediana de 5.
        let measured = (face != nil && refFace > 0) ? Self.size(face!) / refFace : size / refSize
        recentScales.append(measured)
        if recentScales.count > 5 { recentScales.removeFirst() }
        let scale = recentScales.sorted()[recentScales.count / 2]
        var p = (scale: scale, tx: center.x - refCenter.x, ty: center.y - refCenter.y)
        if let prev = params {
            let a = Self.emaPrevious
            p = (a * prev.scale + (1 - a) * p.scale, a * prev.tx + (1 - a) * p.tx, a * prev.ty + (1 - a) * p.ty)
        }
        params = p

        // La persona tiene que verse siempre igual: zoom = z0 / escala y el
        // centro del recorte se corre con ella para dejarla en el mismo lugar.
        let raw = refZoom / max(p.scale, 1e-3)
        let zoom = min(max(raw, 1), maxZoom)
        let person = CGPoint(x: refCenter.x + p.tx, y: refCenter.y + p.ty)
        let offset = CGPoint(x: (refCenter.x - 0.5) * refZoom / zoom, y: (refCenter.y - 0.5) * refZoom / zoom)
        let c = Self.clampCenter(CGPoint(x: person.x - offset.x, y: person.y - offset.y), zoom: zoom)

        lock.lock()
        target = DollyCut(zoom: zoom, center: c)
        lock.unlock()

        if raw >= maxZoom {
            set(.normalEnd)
            status("Zoom mágico: listo · llegaste a \(Int(maxZoom))×")
        } else if raw < 1 {
            set(.running)
            status("Zoom mágico: zoom mínimo · alejate en vez de acercarte")
        } else {
            set(.running)
            status(String(format: "Zoom mágico: %.1f×", zoom))
        }
    }

    private func set(_ s: State) {
        lock.lock()
        let changed = state != s
        state = s
        lock.unlock()
        if changed { onState(s) }
    }

    private func status(_ s: String) {
        guard s != lastStatus else { return }
        lastStatus = s
        onStatus(s)
    }

    // MARK: - Geometría

    /// Vision usa origen abajo a la izquierda; acá todo va con y hacia abajo.
    static func flipY(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height)
    }

    /// Tamaño de la persona: media geométrica de ancho y alto (estable si el
    /// tracker cambia un poco la proporción de la caja).
    static func size(_ r: CGRect) -> CGFloat { (r.width * r.height).squareRoot() }
}

private func dist(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

private extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
    var area: CGFloat { width * height }
}
