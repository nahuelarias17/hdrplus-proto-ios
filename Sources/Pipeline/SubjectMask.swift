import CoreVideo
import Foundation
import Vision

/// Qué sujeto recortar de la máscara de "levantar sujeto" de Vision
/// (VNGenerateForegroundInstanceMaskRequest), que separa varios objetos a la vez
/// (el perro, un pie, una zapatilla…). Antes se usaban todos juntos, así que el
/// desenfoque dejaba nítidas cosas sueltas o se aplicaba sin sujeto real. Como la
/// cámara del iPhone y MIUI: se recorta solo el animal detectado o lo que se tocó.
enum SubjectMask {
    /// Instancias que caen dentro de las cajas (Vision: 0…1, origen abajo a la
    /// izquierda) o bajo el punto tocado (0…1, origen arriba a la izquierda).
    /// Vacío = ninguna instancia coincide.
    @available(iOS 17.0, *)
    static func instances(_ obs: VNInstanceMaskObservation, boxes: [CGRect], point: CGPoint?) -> IndexSet {
        let pb = obs.instanceMask
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return [] }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let row = CVPixelBufferGetBytesPerRow(pb)
        let p = base.assumingMemoryBound(to: UInt8.self)
        func label(_ x: CGFloat, _ yTop: CGFloat) -> Int {
            let px = min(max(Int(x * CGFloat(w)), 0), w - 1)
            let py = min(max(Int(yTop * CGFloat(h)), 0), h - 1)
            return Int(p[py * row + px])
        }
        var out = IndexSet()
        if let point {
            // Punto tocado: la instancia que está ahí (o en un radio chico).
            for (dx, dy) in [(0.0, 0.0), (-0.03, 0.0), (0.03, 0.0), (0.0, -0.03), (0.0, 0.03)] {
                let l = label(point.x + dx, point.y + dy)
                if l > 0 { out.insert(l); break }
            }
        }
        for b in boxes {
            // La instancia que más ocupa la caja (grilla de 7×7 dentro de la caja).
            var votes: [Int: Int] = [:]
            for i in 0..<7 {
                for j in 0..<7 {
                    let x = b.minX + b.width * (CGFloat(i) + 0.5) / 7
                    let yTop = 1 - (b.minY + b.height * (CGFloat(j) + 0.5) / 7)
                    let l = label(x, yTop)
                    if l > 0 { votes[l, default: 0] += 1 }
                }
            }
            if let best = votes.max(by: { $0.value < $1.value }), best.value >= 6 { out.insert(best.key) }
        }
        return out.intersection(obs.allInstances)
    }

    /// Cajas de perros y gatos (VNRecognizeAnimalsRequest ya ejecutado).
    static func animalBoxes(_ r: VNRecognizeAnimalsRequest) -> [CGRect] {
        (r.results ?? []).filter { ($0.labels.first?.confidence ?? 0) > 0.5 }.map(\.boundingBox)
    }
}
