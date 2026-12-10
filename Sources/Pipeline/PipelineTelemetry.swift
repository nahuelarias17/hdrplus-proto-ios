import Darwin
import Foundation
import os

/// Tiempo y memoria por etapa del pipeline. Cada etapa deja una línea en ShotLog
/// (Archivos → iCam → logs), en la consola (Logger) y un intervalo de signpost
/// (Instruments → Points of Interest), con:
///   · milisegundos de la etapa,
///   · huella física del proceso antes → después (phys_footprint: lo que mira jetsam;
///     en iPhone incluye las texturas y buffers de Metal),
///   · memoria que le queda a la app antes de que la cierre el sistema (os_proc_available_memory).
/// Una instancia por disparo; se usa desde la cola de procesado (no es thread-safe).
final class PipelineTelemetry {
    static let logger = Logger(subsystem: "com.nahue.hdrplusproto", category: "pipeline")
    static let signposter = OSSignposter(subsystem: "com.nahue.hdrplusproto", category: .pointsOfInterest)

    private let start = DispatchTime.now()
    private let label: String
    private(set) var peak: UInt64 = 0
    private var minAvailable: UInt64 = .max
    private var f0: UInt64 = 0

    /// Cuánto creció la huella en el último disparo (pico − huella al empezar). El
    /// obturador lo usa para no arrancar otra toma si no hay memoria para las dos.
    private static let growthLock = NSLock()
    private static var growth: UInt64 = 0
    static var lastShotGrowth: UInt64 {
        growthLock.lock(); defer { growthLock.unlock() }
        return growth
    }

    init(label: String) {
        self.label = label
        sample()
        f0 = peak
        emit("▶︎ \(label) · huella \(Self.mb(peak)) · libre \(Self.mb(minAvailable))")
    }

    /// Huella física del proceso en bytes (TASK_VM_INFO.phys_footprint).
    static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? info.phys_footprint : 0
    }

    /// Bytes que la app todavía puede reservar antes de jetsam.
    static func available() -> UInt64 { UInt64(os_proc_available_memory()) }

    static func mb(_ b: UInt64) -> String {
        b == .max ? "—" : String(format: "%.0f MB", Double(b) / 1_048_576)
    }

    @discardableResult
    private func sample() -> (UInt64, UInt64) {
        let f = Self.footprint(), a = Self.available()
        peak = max(peak, f)
        minAvailable = min(minAvailable, a)
        return (f, a)
    }

    /// Etapa abierta con `begin`, se cierra con `end`.
    struct Span {
        fileprivate let name: StaticString
        fileprivate let detail: String
        fileprivate let t0: DispatchTime
        fileprivate let f0: UInt64
        fileprivate let state: OSSignpostIntervalState
    }

    func begin(_ name: StaticString, _ detail: String = "") -> Span {
        let (f0, _) = sample()
        let state = Self.signposter.beginInterval(name, id: Self.signposter.makeSignpostID())
        return Span(name: name, detail: detail, t0: DispatchTime.now(), f0: f0, state: state)
    }

    func end(_ s: Span) {
        Self.signposter.endInterval(s.name, s.state)
        let (f1, a1) = sample()
        let ms = Double(DispatchTime.now().uptimeNanoseconds - s.t0.uptimeNanoseconds) / 1e6
        let name = "\(s.name)", d = s.detail.isEmpty ? "" : " (\(s.detail))"
        emit("  " + name + d + String(format: " · %.0f ms", ms)
             + " · huella \(Self.mb(s.f0)) → \(Self.mb(f1)) · libre \(Self.mb(a1))")
    }

    /// Mide una etapa: tiempo, huella antes/después y memoria libre al terminar.
    @discardableResult
    func stage<T>(_ name: StaticString, _ detail: String = "", _ body: () throws -> T) rethrows -> T {
        let s = begin(name, detail)
        defer { end(s) }
        return try body()
    }

    /// Una nota suelta con la memoria del momento.
    func mark(_ text: String) {
        let (f, a) = sample()
        emit("  · \(text) · huella \(Self.mb(f)) · libre \(Self.mb(a))")
    }

    /// Resumen del disparo: tiempo total, pico de huella medido y mínimo libre.
    func finish(_ extra: String = "") {
        sample()
        Self.growthLock.lock(); Self.growth = peak > f0 ? peak - f0 : 0; Self.growthLock.unlock()
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        emit("■ \(label) · total " + String(format: "%.0f ms", ms)
             + " · pico medido \(Self.mb(peak)) · mínimo libre \(Self.mb(minAvailable))"
             + (extra.isEmpty ? "" : " · " + extra))
    }

    private func emit(_ line: String) {
        Self.logger.info("\(line, privacy: .public)")
        ShotLog.write("[mem] " + line)
    }
}
