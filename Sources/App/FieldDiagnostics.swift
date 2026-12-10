import Foundation
import MetricKit

/// Diagnóstico de campo con MetricKit: iOS entrega (al día siguiente, o al relanzar
/// después de un cierre) cuántas veces el sistema cerró la app por límite de memoria,
/// el pico de memoria y los crashes con su causa. Va a ShotLog con el prefijo
/// `[metrickit]` y el JSON completo queda en Documents/logs/metrickit (Archivos → iCam).
/// Es la evidencia de jetsam que no se ve con el depurador: esos cierres no lo disparan.
final class FieldDiagnostics: NSObject, MXMetricManagerSubscriber {
    static let shared = FieldDiagnostics()

    private var started = false

    func start() {
        guard !started else { return }
        started = true
        MXMetricManager.shared.add(self)
    }

    func didReceive(_ payloads: [MXMetricPayload]) {
        for p in payloads {
            var parts: [String] = []
            if let exits = p.applicationExitMetrics {
                let fg = exits.foregroundExitData, bg = exits.backgroundExitData
                parts.append("cierres por memoria: primer plano \(fg.cumulativeMemoryResourceLimitExitCount), "
                             + "segundo plano \(bg.cumulativeMemoryResourceLimitExitCount) "
                             + "(presión \(bg.cumulativeMemoryPressureExitCount))")
                parts.append("anormales: primer plano \(fg.cumulativeAbnormalExitCount), "
                             + "segundo plano \(bg.cumulativeAbnormalExitCount)")
            }
            if let mem = p.memoryMetrics {
                parts.append("pico de memoria \(Self.mb(mem.peakMemoryUsage))")
            }
            ShotLog.write("[metrickit] \(Self.range(p.timeStampBegin, p.timeStampEnd)) · " + parts.joined(separator: " · "))
            save(p.jsonRepresentation(), prefix: "metricas")
        }
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for p in payloads {
            for c in p.crashDiagnostics ?? [] {
                let tipo = c.exceptionType.map { "excepción \($0)" } ?? ""
                let senal = c.signal.map { "señal \($0)" } ?? ""
                let causa = c.terminationReason ?? ""
                ShotLog.write("[metrickit] crash · " + [tipo, senal, causa].filter { !$0.isEmpty }.joined(separator: " · "))
            }
            if let n = p.cpuExceptionDiagnostics?.count, n > 0 { ShotLog.write("[metrickit] \(n) excepción(es) de CPU") }
            if let n = p.hangDiagnostics?.count, n > 0 { ShotLog.write("[metrickit] \(n) bloqueo(s) de la interfaz") }
            save(p.jsonRepresentation(), prefix: "diagnostico")
        }
    }

    private func save(_ json: Data, prefix: String) {
        let dir = ShotLog.folder.appendingPathComponent("metrickit")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = Int(Date().timeIntervalSince1970)
        try? json.write(to: dir.appendingPathComponent("\(prefix)_\(stamp)_\(UUID().uuidString.prefix(6)).json"))
    }

    private static func mb(_ m: Measurement<UnitInformationStorage>) -> String {
        String(format: "%.0f MB", m.converted(to: .megabytes).value)
    }

    private static func range(_ a: Date, _ b: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "dd/MM HH:mm"
        return "\(f.string(from: a))–\(f.string(from: b))"
    }
}
