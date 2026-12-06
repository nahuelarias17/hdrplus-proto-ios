import Foundation

/// Registro de lo que hace la cámara (como el log de depuración de GCam): cada
/// toma con la exposición del visor y la de la captura, cuadros, ganancia,
/// modo, flash y config; los toques y los errores al guardar. Un archivo por
/// día en Documents/logs (se ve en Archivos → iCam → logs) y se comparte
/// desde Ajustes.
enum ShotLog {
    static var folder: URL { GCamPack.documents.appendingPathComponent("logs") }

    private static let queue = DispatchQueue(label: "icam.log")
    private static let day: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"; return f
    }()
    private static let time: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "HH:mm:ss.SSS"; return f
    }()

    static var todayURL: URL { folder.appendingPathComponent("icam_\(day.string(from: Date())).log") }

    static func write(_ line: String) {
        let now = Date()
        queue.async {
            let fm = FileManager.default
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = todayURL
            let text = "\(time.string(from: now))  \(line)\n"
            guard let data = text.data(using: .utf8) else { return }
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile(); h.write(data); try? h.close()
            } else {
                try? data.write(to: url)
            }
        }
    }

    /// Todos los logs juntos en un archivo para compartir.
    static func bundle() -> URL? {
        queue.sync {
            let fm = FileManager.default
            let files = ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "log" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            guard !files.isEmpty else { return nil }
            var all = Data()
            for f in files {
                all.append("===== \(f.lastPathComponent) =====\n".data(using: .utf8)!)
                if let d = try? Data(contentsOf: f) { all.append(d) }
            }
            let out = fm.temporaryDirectory.appendingPathComponent("icam_logs.txt")
            return (try? all.write(to: out)) != nil ? out : nil
        }
    }

    static func clear() {
        queue.async { try? FileManager.default.removeItem(at: folder) }
    }
}
