import AVKit
import SwiftUI

/// Grilla que se adapta al texto: cada botón ocupa lo que mide y, si no entra en el
/// renglón, pasa al siguiente (el panel "•••" encimaba los botones de texto largo).
struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, widest: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0, x + s.width > maxW {
                y += rowH + spacing
                x = 0
                rowH = 0
            }
            x += s.width + spacing
            rowH = max(rowH, s.height)
            widest = max(widest, x - spacing)
        }
        let w = proposal.width.map { min($0, max(widest, 0)) } ?? widest
        return CGSize(width: max(w, 0), height: y + rowH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > bounds.minX, x + s.width > bounds.maxX {
                y += rowH + spacing
                x = bounds.minX
                rowH = 0
            }
            v.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(s))
            x += s.width + spacing
            rowH = max(rowH, s.height)
        }
    }
}

/// "Cómo se usa" de los modos especiales, como el clip de ejemplo que muestra MIUI al
/// entrar a Clon, Congelar tiempo o Vlog. Si la app trae un video de ejemplo
/// (`tutorial_<modo>.mp4` en el paquete) se muestra arriba; si no, los pasos.
enum ModeTutorial: String, Identifiable {
    case clone, timeFreeze, vlog, longExposure, magicZoom, parallelWorld, nightVideo

    var id: String { rawValue }

    static func forMode(_ m: CaptureMode) -> ModeTutorial? {
        switch m {
        case .clone: return .clone
        case .timeFreeze: return .timeFreeze
        case .vlog: return .vlog
        case .ambilight: return .longExposure
        case .magicZoom: return .magicZoom
        case .parallelWorld: return .parallelWorld
        case .nightVideo: return .nightVideo
        default: return nil
        }
    }

    private static func key(_ t: ModeTutorial) -> String { "tutorial.seen." + t.rawValue }
    static func seen(_ t: ModeTutorial) -> Bool { UserDefaults.standard.bool(forKey: key(t)) }
    static func markSeen(_ t: ModeTutorial) { UserDefaults.standard.set(true, forKey: key(t)) }

    var title: String {
        switch self {
        case .clone: return "Clon"
        case .timeFreeze: return "Congelar tiempo"
        case .vlog: return "Vlog"
        case .longExposure: return "Larga exposición"
        case .magicZoom: return "Zoom mágico"
        case .parallelWorld: return "Mundo paralelo"
        case .nightVideo: return "Video nocturno"
        }
    }

    var summary: String {
        switch self {
        case .clone: return "La misma persona aparece varias veces en una foto (o repetida en un video)."
        case .timeFreeze: return "Mientras grabás, una copia de la persona queda quieta donde estaba y la persona real sigue moviéndose."
        case .vlog: return "Grabás clips cortos y la cámara los une en un solo video, con música y cortes al ritmo."
        case .longExposure: return "Lo que se mueve deja estela (agua sedosa, luces de autos, estrellas) y lo quieto queda nítido."
        case .magicZoom: return "Efecto vértigo de cine: la persona queda del mismo tamaño y el fondo se acerca o se aleja."
        case .parallelWorld: return "La escena se refleja como en un espejo, arriba/abajo o izquierda/derecha."
        case .nightVideo: return "Video con poca luz más claro y sin ruido: junta la luz de varios cuadros seguidos."
        }
    }

    /// Pasos: ícono y texto.
    var steps: [(String, String)] {
        switch self {
        case .clone:
            return [("iphone.gen3", "Apoyá el teléfono o sostenelo muy quieto: el fondo no se tiene que mover."),
                    ("person.fill", "La persona se para en el primer lugar. Tocá el obturador blanco: ese es el clon 1."),
                    ("figure.walk", "La persona se mueve a otro lugar (sin taparse con el anterior) y tocás otra vez."),
                    ("square.and.arrow.down", "Con 2 o 3 tocá «Guardar». Con 4 se guarda sola."),
                    ("video", "Arriba podés pasar a «Video»: la persona aparece repetida con 1 y 2 s de retraso.")]
        case .timeFreeze:
            return [("iphone.gen3", "Apoyá el teléfono o sostenelo quieto."),
                    ("record.circle", "Tocá el obturador rojo para empezar a grabar."),
                    ("snowflake", "Cuando la persona está en una pose, tocá el copo de nieve amarillo: queda una copia quieta ahí."),
                    ("figure.walk", "La persona sigue caminando; podés congelarla hasta 4 veces."),
                    ("rectangle.on.rectangle", "Opción «Fondo»: al revés, se congela el fondo y solo se mueve la persona.")]
        case .vlog:
            return [("music.note", "Opcional: arriba en «Música» elegí una canción de tus archivos."),
                    ("record.circle", "Cada toque del obturador graba un clip (hasta 10 s)."),
                    ("film.stack", "Grabá varios clips de distintas cosas."),
                    ("scissors", "Tocá «Unir»: con música, cada corte cae en el golpe de la canción; sin música, se unen con fundidos.")]
        case .longExposure:
            return [("iphone.gen3", "Usá trípode o apoyá el teléfono: lo quieto tiene que quedar quieto."),
                    ("list.bullet", "Arriba elegí la escena: agua sedosa, estelas de luz, tráfico, estrellas…"),
                    ("hand.tap", "Tocá el obturador para empezar; vas viendo cómo se forma la estela."),
                    ("checkmark.circle", "Tocá otra vez para terminar y guardar la foto.")]
        case .magicZoom:
            return [("person.fill", "Encuadrá a una persona en el centro, cerca."),
                    ("record.circle", "Empezá a grabar y caminá despacio hacia atrás, sin dejar de apuntarle."),
                    ("arrow.up.left.and.arrow.down.right", "La cámara hace zoom sola para que la persona quede igual y el fondo cambia.")]
        case .parallelWorld:
            return [("rectangle.split.1x2", "Arriba elegí si el reflejo es vertical u horizontal."),
                    ("record.circle", "Grabá: la escena queda espejada, ideal con calles y edificios.")]
        case .nightVideo:
            return [("moon.fill", "En Video, el botón luna con «A» lo prende solo cuando hay poca luz; tocándolo lo dejás siempre prendido o apagado."),
                    ("eye", "El visor ya muestra cómo va a quedar (más claro y con menos ruido)."),
                    ("sun.max", "Arriba elegís cuánto aclarar (×1 a ×4)."),
                    ("hand.raised", "Movete despacio: si movés rápido, lo que se mueve queda un poco borroso.")]
        }
    }

    var exampleVideo: URL? { Bundle.main.url(forResource: "tutorial_" + rawValue, withExtension: "mp4") }
}

struct ModeTutorialView: View {
    let tutorial: ModeTutorial
    let done: () -> Void
    @State private var player: AVQueuePlayer?
    @State private var looper: AVPlayerLooper?

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let player {
                        VideoPlayer(player: player)
                            .frame(height: 260)
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                    }
                    Text(tutorial.summary).font(.body)
                    ForEach(Array(tutorial.steps.enumerated()), id: \.offset) { item in
                        let i = item.offset, step = item.element
                        HStack(alignment: .top, spacing: 14) {
                            ZStack {
                                Circle().fill(Color.yellow).frame(width: 36, height: 36)
                                Image(systemName: step.0).foregroundColor(.black)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Paso \(i + 1)").font(.caption.bold()).foregroundColor(.secondary)
                                Text(step.1).font(.callout)
                            }
                        }
                    }
                }
                .padding()
            }
            .navigationTitle(tutorial.title)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Entendido", action: done) }
            }
        }
        .onAppear {
            guard let url = tutorial.exampleVideo else { return }
            let q = AVQueuePlayer()
            q.isMuted = true
            looper = AVPlayerLooper(player: q, templateItem: AVPlayerItem(url: url))
            player = q
            q.play()
        }
        .onDisappear { player?.pause() }
    }
}
