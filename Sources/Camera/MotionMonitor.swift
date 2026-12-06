import CoreMotion
import Foundation

/// Movimiento del teléfono:
/// - trípode como GCam (PhysicalStabilityThresholds.tripod_speed_rad_per_sec): si la
///   velocidad angular máxima del último segundo y medio queda bajo el umbral, el
///   teléfono está apoyado y Noche pasa a Astro;
/// - inclinación para el nivel (guía de horizonte).
final class MotionMonitor: ObservableObject {
    @Published private(set) var onTripod = false
    @Published private(set) var speed: Double = 0
    /// Giro respecto de la horizontal, en radianes (0 = derecho en vertical).
    @Published private(set) var roll: Double = 0

    var threshold: Double = 0.02
    private let manager = CMMotionManager()
    private let queue = OperationQueue()
    private var samples: [(t: TimeInterval, v: Double)] = []

    func start() {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.deviceMotionUpdateInterval = 1.0 / 30.0
        queue.maxConcurrentOperationCount = 1
        manager.startDeviceMotionUpdates(to: queue) { [weak self] data, _ in
            guard let self, let data else { return }
            let r = data.rotationRate
            let v = (r.x * r.x + r.y * r.y + r.z * r.z).squareRoot()
            let now = data.timestamp
            self.samples.append((now, v))
            self.samples.removeAll { now - $0.t > 1.5 }
            let peak = self.samples.map(\.v).max() ?? v
            let steady = self.samples.count > 20 && peak < self.threshold
            let g = data.gravity
            let roll = atan2(g.x, -g.y)
            DispatchQueue.main.async {
                self.speed = peak
                self.roll = roll
                if self.onTripod != steady { self.onTripod = steady }
            }
        }
    }

    func stop() {
        manager.stopDeviceMotionUpdates()
    }
}
