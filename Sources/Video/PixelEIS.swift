import CoreMotion
import CoreVideo
import Foundation
import simd

/// Estabilización de video de Pixel 10 (libgoog_catpipe, lib_eis), portada desde el HAL:
/// - gyro_nonlinear_lookahead_filter.cc (FUN_00d691f8): la cámara virtual se queda quieta y
///   solo sigue a la real cuanto haga falta para que el recorte no se salga del cuadro, mirando
///   N cuadros hacia adelante. Peso de seguimiento w = max(p_actual, media_i min(1,(p_i/0.2)²)),
///   con memoria que cae de a 0,05 desde 0,95; después slerp(virtual, real, w).
/// - eis_common_utils.cc (FUN_00e1c860): "protrusión" = cuánto se salen las esquinas del recorte,
///   llevadas a la cámara real, en coordenadas normalizadas del cuadro.
/// - Defaults de motion_filtering_params.cc (FUN_00e20808): 7 cuadros de anticipación,
///   umbral 0,2, exponente 2, memoria 0,95, paso 0,05 (MAPA §5.21.6).
/// El giroscopio se integra en el marco del equipo; los cuadros llegan en vertical
/// (videoRotationAngle 90): ejes de cámara = (x, −y, −z) del equipo.
final class PixelEIS {
    static let lookahead = 7
    static let protrusionThreshold: Float = 0.2
    static let protrusionExponent: Float = 2
    static let decayReset: Float = 0.95
    static let decayStep: Float = 0.05
    /// Margen de recorte (zoom de salida). Pixel graba con ~10 % de margen por lado.
    let cropZoom: Double = 1.2

    /// Zoom óptico/digital actual de la cámara (para la focal en píxeles).
    var zoomFactor: () -> Double = { 1 }
    /// Campo visual horizontal del formato activo (grados, lado largo del sensor).
    var fieldOfView: Double = 70

    private let motion = CMMotionManager()
    private let motionQueue = OperationQueue()
    private let lock = NSLock()
    private var gyro: [(t: Double, q: simd_quatd)] = []
    private var lastGyroT: Double?
    private var attitude = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)

    // Estado del filtro
    private var virtualQ: simd_quatd?
    private var history: [Float] = []
    private var decay: Float = 0

    func start() {
        guard motion.isDeviceMotionAvailable else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 200
        motionQueue.maxConcurrentOperationCount = 1
        motion.startDeviceMotionUpdates(to: motionQueue) { [weak self] m, _ in
            guard let self, let m else { return }
            self.integrate(t: m.timestamp, w: m.rotationRate)
        }
    }

    func stop() { motion.stopDeviceMotionUpdates() }

    /// dR/dt = R·[ω]×  →  q ← q ⊗ exp(ω·dt/2) (velocidad angular en el marco del equipo).
    private func integrate(t: Double, w: CMRotationRate) {
        lock.lock(); defer { lock.unlock() }
        if let lt = lastGyroT {
            let dt = min(max(t - lt, 0), 0.05)
            let v = SIMD3(w.x, w.y, w.z) * dt
            let a = simd_length(v)
            if a > 1e-12 { attitude = simd_normalize(attitude * simd_quatd(angle: a, axis: v / a)) }
        }
        lastGyroT = t
        gyro.append((t, attitude))
        if gyro.count > 2000 { gyro.removeFirst(gyro.count - 1500) }
    }

    /// Orientación del equipo en el instante t (interpolada entre muestras del giroscopio).
    func orientation(at t: Double) -> simd_quatd? {
        lock.lock(); defer { lock.unlock() }
        guard let last = gyro.last, let first = gyro.first else { return nil }
        if t >= last.t { return last.q }
        if t <= first.t { return first.q }
        var lo = 0, hi = gyro.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if gyro[mid].t <= t { lo = mid } else { hi = mid }
        }
        let a = gyro[lo], b = gyro[hi]
        let u = (t - a.t) / max(b.t - a.t, 1e-9)
        return simd_slerp(a.q, b.q, u)
    }

    /// Último instante con giroscopio disponible.
    var latestGyroTime: Double { lock.lock(); defer { lock.unlock() }; return lastGyroT ?? 0 }

    // MARK: - Geometría

    /// Cámara (vertical) ← equipo: (x, −y, −z).
    private static let C = simd_double3x3(diagonal: SIMD3(1, -1, -1))

    /// Homografía píxel de salida → píxel de entrada para un cuadro w×h.
    func warp(virtual v: simd_quatd, real r: simd_quatd, width w: Int, height h: Int) -> simd_double3x3 {
        let f = (Double(max(w, h)) / 2) / tan(fieldOfView * .pi / 360) * zoomFactor()
        let cx = Double(w) / 2, cy = Double(h) / 2
        let K = simd_double3x3(rows: [SIMD3(f, 0, cx), SIMD3(0, f, cy), SIMD3(0, 0, 1)])
        let Ki = K.inverse
        // Rayo en la cámara virtual → mundo → cámara real.
        let M = Self.C * simd_double3x3(r.inverse * v) * Self.C
        // Recorte centrado: píxel de salida → píxel virtual.
        let s = 1 / cropZoom
        let crop = simd_double3x3(rows: [SIMD3(s, 0, cx * (1 - s)), SIMD3(0, s, cy * (1 - s)), SIMD3(0, 0, 1)])
        return K * M * Ki * crop
    }

    /// Protrusión (eis_common_utils): máximo, sobre las 4 esquinas, de cuánto se salen del cuadro
    /// en coordenadas normalizadas (negativo = adentro).
    func protrusion(virtual v: simd_quatd, real r: simd_quatd, width w: Int, height h: Int) -> Float {
        let H = warp(virtual: v, real: r, width: w, height: h)
        let W = Double(w), Hh = Double(h)
        var p = -1e6
        for c in [SIMD3(0, 0, 1.0), SIMD3(W, 0, 1), SIMD3(0, Hh, 1), SIMD3(W, Hh, 1)] {
            let q = H * c
            guard q.z > 1e-6 else { return 1 }
            let x = q.x / q.z / W, y = q.y / q.z / Hh
            p = max(p, -x, x - 1, -y, y - 1)
        }
        return Float(p)
    }

    // MARK: - Filtro con anticipación

    /// Cámara virtual del cuadro actual. `future` = orientaciones reales de los cuadros siguientes.
    func filter(real r: simd_quatd, future: [simd_quatd], width w: Int, height h: Int) -> simd_quatd {
        guard var v = virtualQ else { virtualQ = r; return r }
        if simd_dot(v.vector, r.vector) < 0 { v = simd_quatd(vector: -v.vector) }
        let pCur = protrusion(virtual: v, real: r, width: w, height: h)
        var mean: Float = 0
        if !future.isEmpty {
            for q in future {
                let p = max(protrusion(virtual: v, real: q, width: w, height: h), 0)
                mean += min(powf(p / Self.protrusionThreshold, Self.protrusionExponent), 1)
            }
            mean /= Float(future.count)
        }
        // cos(param·π/2) con param = 0 en grabación normal.
        var weight = min(max(pCur, mean), 1)
        if let last = history.last {
            if last <= weight {
                decay = Self.decayReset
            } else {
                decay = max(decay - Self.decayStep, 0)
                weight = decay * last + (1 - decay) * weight
            }
        }
        history.append(weight)
        if history.count > 64 { history.removeFirst() }
        var out = simd_slerp(v, r, Double(max(weight, 0)))
        // Eliminación de protrusión: lo mínimo hacia la real para que no se vea el borde.
        if protrusion(virtual: out, real: r, width: w, height: h) > 0 {
            var lo = 0.0, hi = 1.0
            for _ in 0..<12 {
                let mid = (lo + hi) / 2
                if protrusion(virtual: simd_slerp(out, r, mid), real: r, width: w, height: h) > 0 { lo = mid } else { hi = mid }
            }
            out = simd_slerp(out, r, hi)
        }
        virtualQ = out
        return out
    }

    func reset() {
        virtualQ = nil
        history.removeAll()
        decay = 0
    }
}
