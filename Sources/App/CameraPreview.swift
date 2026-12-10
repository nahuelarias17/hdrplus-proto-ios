import AVFoundation
import AVKit
import SwiftUI

/// Vista previa con los gestos de GCam: toque = enfoque y exposición en ese punto,
/// pellizco = zoom, botones de volumen = disparador (iOS 17.2+).
struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    var onTap: (_ devicePoint: CGPoint, _ viewPoint: CGPoint) -> Void = { _, _ in }
    var onLongPress: (_ devicePoint: CGPoint, _ viewPoint: CGPoint) -> Void = { _, _ in }
    var onPinch: (_ scale: CGFloat, _ ended: Bool) -> Void = { _, _ in }
    var onHardwareShutter: () -> Void = {}
    var volumeShutter = true
    /// Capa del visor, para pasar recuadros de dispositivo a pantalla.
    var onLayer: (AVCaptureVideoPreviewLayer) -> Void = { _ in }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        var hardwareInteraction: UIInteraction?
    }

    final class Coordinator: NSObject {
        var parent: CameraPreview
        init(_ p: CameraPreview) { parent = p }

        @objc func tap(_ g: UITapGestureRecognizer) {
            guard let v = g.view as? PreviewView else { return }
            let p = g.location(in: v)
            parent.onTap(v.previewLayer.captureDevicePointConverted(fromLayerPoint: p), p)
        }

        @objc func longPress(_ g: UILongPressGestureRecognizer) {
            guard g.state == .began, let v = g.view as? PreviewView else { return }
            let p = g.location(in: v)
            parent.onLongPress(v.previewLayer.captureDevicePointConverted(fromLayerPoint: p), p)
        }

        @objc func pinch(_ g: UIPinchGestureRecognizer) {
            parent.onPinch(g.scale, g.state == .ended || g.state == .cancelled)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspect
        view.backgroundColor = .black
        onLayer(view.previewLayer)
        view.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap)))
        view.addGestureRecognizer(UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.longPress)))
        view.addGestureRecognizer(UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pinch)))
        if #available(iOS 17.2, *) {
            let coordinator = context.coordinator
            let interaction = AVCaptureEventInteraction { event in
                if event.phase == .ended, coordinator.parent.volumeShutter { coordinator.parent.onHardwareShutter() }
            }
            view.addInteraction(interaction)
            view.hardwareInteraction = interaction
        }
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        context.coordinator.parent = self
    }
}
