import AVFoundation
import SwiftUI

/// Vista previa del Zoom mágico con el resultado real (como transToPreview_YUV
/// de Xiaomi): muestra los mismos cuadros que se graban, ya recortados, en vez
/// de la cámara cruda escalada.
final class DollyPreviewSink {
    let layer = AVSampleBufferDisplayLayer()
    private var format: CMVideoFormatDescription?

    init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
    }

    /// Cola de video: encola el cuadro para mostrarlo ya.
    func show(_ pb: CVPixelBuffer, at time: CMTime) {
        if format == nil || !CMVideoFormatDescriptionMatchesImageBuffer(format!, imageBuffer: pb) {
            format = nil
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &format)
        }
        guard let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: format,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }
        if let att = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(att) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(att, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        // Después de segundo plano o de una interrupción la capa deja de decodificar y
        // queda en negro o en el último cuadro hasta que se la vacía.
        if layer.status == .failed || layer.requiresFlushToResumeDecoding { layer.flush() }
        layer.enqueue(sample)
    }

    func clear() {
        layer.flushAndRemoveImage()
    }
}

/// La interfaz es vertical y el video horizontal: se gira igual que la vista
/// previa de la cámara (90°) para que se vea derecho con el teléfono acostado.
/// Si el teléfono está girado al otro lado, el cuadro ya viene dado vuelta, así
/// que se gira -90°.
struct DollyPreviewView: UIViewRepresentable {
    let sink: DollyPreviewSink
    let flip: Bool
    /// true: el cuadro ya viene vertical (Retrato en vivo), sin girar.
    var upright = false

    final class HostView: UIView {
        var sink: DollyPreviewSink?
        var flip = false
        var upright = false
        override func layoutSubviews() {
            super.layoutSubviews()
            guard let l = sink?.layer else { return }
            if l.superlayer !== layer { layer.addSublayer(l) }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            l.position = CGPoint(x: bounds.midX, y: bounds.midY)
            if upright {
                // Hasta que llega el primer cuadro se ve la cámara de abajo.
                backgroundColor = .clear
                l.backgroundColor = nil
                l.bounds = CGRect(origin: .zero, size: bounds.size)
                l.setAffineTransform(.identity)
            } else {
                l.bounds = CGRect(x: 0, y: 0, width: bounds.height, height: bounds.width)
                l.setAffineTransform(CGAffineTransform(rotationAngle: flip ? -.pi / 2 : .pi / 2))
            }
            CATransaction.commit()
        }
    }

    func makeUIView(context: Context) -> HostView {
        let v = HostView()
        v.backgroundColor = .black
        v.isUserInteractionEnabled = false
        v.sink = sink
        v.flip = flip
        v.upright = upright
        return v
    }

    func updateUIView(_ v: HostView, context: Context) {
        v.sink = sink
        v.flip = flip
        v.upright = upright
        v.setNeedsLayout()
    }
}
