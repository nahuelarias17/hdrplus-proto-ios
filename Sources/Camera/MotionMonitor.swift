import CoreMotion
import Foundation

/// Detección de trípode como GCam (PhysicalStabilityThresholds.tripod_speed_rad_per_sec):
/// si la velocidad angular máxima del último segundo y medio queda bajo el umbral,
/// el teléfono está apoyado y el modo Noche pasa a Astro.
final class MotionMonitor: ObservableObject {
    @Published private(set) var onTripod = false
    @Published private(set) var speed: Double = 0

    var threshold: Double = 0.01
    private let manager = CMMotionManager()
    private let queue = OperationQueue()
    private var samples: [(t: TimeInterval, v: Double)] = []

    func start() {
        guard manager.isGyroAvailable, !manager.isGyroActive else { return }
        manager.gyroUpdateInterval = 1.0 / 30.0
        queue.maxConcurrentOperationCount = 1
        manager.startGyroUpdates(to: queue) { [weak self] data, _ in
            guard let self, let r = data?.rotationRate else { return }
            let v = (r.x * r.x + r.y * r.y + r.z * r.z).squareRoot()
            let now = data?.timestamp ?? 0
            self.samples.append((now, v))
            self.samples.removeAll { now - $0.t > 1.5 }
            let peak = self.samples.map(\.v).max() ?? v
            let steady = self.samples.count > 20 && peak < self.threshold
            DispatchQueue.main.async {
                self.speed = peak
                if self.onTripod != steady { self.onTripod = steady }
            }
        }
    }

    func stop() {
        manager.stopGyroUpdates()
    }
}
