import CoreImage
import Foundation

/// Segmentador de cielo de GCam (modelo embebido en 0x7D85290, arquitectura
/// "ladder"/rung con resnet_v2): entrada `images` 1×256×256×3 float, salida
/// `predictions` 1×256×256×1 (termina en LOGISTIC: probabilidad de cielo).
///
/// La normalización de entrada no está escrita en el modelo (arranca con un
/// BatchNorm aprendido), así que se prueban [0, 1] y [-1, 1] y se queda con la
/// que da la máscara más decidida (más lejos de 0.5). Se memoriza para las
/// tomas siguientes.
final class SkySegmenter {
    static let size = 256
    private let model: TFLiteModel
    private var signedInput: Bool?

    init?() {
        guard let url = GCamPack.url(for: .skySegmenter), let m = try? TFLiteModel(url: url) else { return nil }
        model = m
    }

    /// Probabilidad de cielo 256×256, fila 0 arriba.
    func segment(_ image: CIImage, bridge: ImageBridge) -> [Float]? {
        let n = Self.size
        guard let rgb = bridge.rgb(image, width: n, height: n) else { return nil }
        if let signed = signedInput {
            return try? model.run([signed ? rgb.map { $0 * 2 - 1 } : rgb])
        }
        guard let a = try? model.run([rgb]),
              let b = try? model.run([rgb.map { $0 * 2 - 1 }]) else { return nil }
        let useSigned = confidence(b) > confidence(a)
        signedInput = useSigned
        return useSigned ? b : a
    }

    private func confidence(_ p: [Float]) -> Float {
        guard !p.isEmpty else { return 0 }
        // Penaliza salidas fuera de [0, 1] (normalización equivocada que satura raro).
        let valid = p.allSatisfy { $0 >= -0.01 && $0 <= 1.01 }
        let c = p.reduce(Float(0)) { $0 + abs(min(max($1, 0), 1) - 0.5) } / Float(p.count)
        return valid ? c : c * 0.25
    }
}
