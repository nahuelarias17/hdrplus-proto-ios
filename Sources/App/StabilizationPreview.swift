import SwiftUI

/// Animación de referencia de cada estabilización (GCam muestra un clip corto al
/// elegirla). Dibuja una escena simple: a la izquierda cómo se mueve la mano y a
/// la derecha cómo queda el video con esa estabilización.
struct StabilizationPreview: View {
    let mode: VideoStabilization

    var body: some View {
        TimelineView(.animation) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 12) {
                panel(title: "Sin estabilizar", shake: shake(t), smooth: 1)
                panel(title: mode.rawValue, shake: residual(t), smooth: crop)
            }
        }
        .frame(height: 120)
    }

    /// Recorte que usa cada modo (más estabilidad = más recorte).
    private var crop: CGFloat {
        switch mode {
        case .off: return 1
        case .standard: return 1.1
        case .cinematic: return 1.15
        case .active: return 1.3
        case .locked: return 2
        }
    }

    /// Movimiento de la mano: temblor rápido + paso al caminar + paneo lento.
    private func shake(_ t: Double) -> CGSize {
        CGSize(width: 10 * sin(t * 13) + 6 * sin(t * 3.1) + 18 * sin(t * 0.6),
               height: 8 * sin(t * 11 + 1) + 12 * abs(sin(t * 3.1)))
    }

    /// Lo que queda después de estabilizar.
    private func residual(_ t: Double) -> CGSize {
        switch mode {
        case .off: return shake(t)
        case .standard: return CGSize(width: 18 * sin(t * 0.6) + 3 * sin(t * 3.1), height: 3 * abs(sin(t * 3.1)))
        case .cinematic: return CGSize(width: 16 * sin(t * 0.6), height: 1.5 * sin(t * 0.8))
        case .active: return CGSize(width: 14 * sin(t * 0.6), height: 0)
        case .locked: return .zero
        }
    }

    private func panel(title: String, shake: CGSize, smooth zoom: CGFloat) -> some View {
        VStack(spacing: 4) {
            GeometryReader { geo in
                ZStack {
                    scene
                        .scaleEffect(zoom)
                        .offset(x: shake.width * zoom, y: shake.height * zoom)
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.4)))
            }
            Text(title).font(.caption2).foregroundColor(.secondary)
        }
    }

    private var scene: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.45, green: 0.7, blue: 0.95), Color(red: 0.85, green: 0.9, blue: 0.95)],
                           startPoint: .top, endPoint: .bottom)
            VStack {
                Spacer()
                HStack(alignment: .bottom, spacing: 6) {
                    ForEach(0..<6, id: \.self) { i in
                        Rectangle().fill(Color.gray.opacity(0.6 + Double(i % 3) * 0.1))
                            .frame(width: 18, height: CGFloat(30 + (i * 17) % 40))
                    }
                }
                Rectangle().fill(Color.green.opacity(0.6)).frame(height: 14)
            }
            Circle().fill(Color.orange).frame(width: 16, height: 16).offset(x: 0, y: 8)
        }
    }
}
