import QuartzCore
import CoreGraphics

/// Zoom suave de video, port de Pixel Camera 11.3 (Java: mji / tgu / knd, flags `camera.video_smooth_zoom_*`).
///
/// 1. Filtro One-Euro sobre el zoom pedido por el gesto (pellizco/arrastre):
///    a_d = 2π·dt·d_cut / (2π·dt·d_cut + 1);  v = a_d·(z − z_prev)/dt + (1 − a_d)·v_prev
///    cut = min_cut + beta·|v|;  a = 2π·dt·cut / (2π·dt·cut + 1);  z = a·z + (1 − a)·z_prev
///    con beta 0.3, min_cutoff 1.0, derivative_cutoff 1.0 (adbq). Al soltar el gesto se reinicia (knd.q()).
/// 2. El valor filtrado es el destino de un resorte (AndroidX SpringAnimation, clases eiq/eir):
///    rigidez 200, amortiguación 1.0 (crítico): con x0 = pos − destino,
///    k = v0 + ω·x0;  x = (x0 + k·t)·e^(−ωt);  v = −ω·x + k·e^(−ωt),  ω = √200.
///    Si el destino cambia con la animación en marcha, el cuadro se parte en dos mitades (eiq.i).
final class VideoZoomSmoother {
    private let beta = 0.3, minCutoff = 1.0, dCutoff = 1.0
    private var lastInputTime: CFTimeInterval?
    private var filtered = 1.0
    private var speed = 0.0

    // Rigidez 200 de Pixel → 450: misma curva sin rebote, ~1,5× más rápida (pedido del usuario).
    private let omega = (450.0).squareRoot()
    /// Fin de la animación: cambio mínimo visible (escala de AndroidX: 1/500) y su velocidad ×62.5.
    private let minChange = 1.0 / 500.0
    private var pos = 1.0, vel = 0.0, target = 1.0
    private var pendingTarget: Double?
    private var link: CADisplayLink?
    private var lastFrame: CFTimeInterval = 0

    var apply: ((CGFloat) -> Void)?

    /// Salto sin animación (cambio de modo, botones de zoom).
    func reset(to z: CGFloat) {
        stop()
        pos = Double(z); target = pos; vel = 0
        filtered = pos; speed = 0; lastInputTime = nil; pendingTarget = nil
    }

    /// Zoom pedido por el gesto.
    func input(_ z: CGFloat, ended: Bool, from current: CGFloat) {
        if link == nil && lastInputTime == nil {
            // Gesto nuevo con la animación quieta: arranca desde el zoom actual.
            pos = Double(current); target = pos; vel = 0; filtered = pos; speed = 0
        }
        let now = CACurrentMediaTime()
        var f = Double(z)
        if let t = lastInputTime {
            let dt = now - t
            if dt <= 0 {
                f = filtered
            } else {
                let w = 2 * Double.pi * dt
                let ad = (w * dCutoff) / (w * dCutoff + 1)
                speed = ((f - filtered) / dt) * ad + speed * (1 - ad)
                let cut = (abs(speed) * beta + minCutoff) * w
                let a = cut / (cut + 1)
                f = f * a + filtered * (1 - a)
            }
        }
        lastInputTime = now
        filtered = f
        if ended { lastInputTime = nil; speed = 0 }
        setTarget(f)
    }

    private func setTarget(_ t: Double) {
        if link != nil { pendingTarget = t; return }
        target = t
        start()
    }

    private func start() {
        guard link == nil else { return }
        let l = CADisplayLink(target: self, selector: #selector(tick(_:)))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 60)
        l.add(to: .main, forMode: .common)
        link = l
        lastFrame = CACurrentMediaTime()
    }

    private func stop() {
        link?.invalidate()
        link = nil
    }

    /// Paso del resorte crítico (eir.b con amortiguación 1).
    private func step(_ dt: Double) {
        let x0 = pos - target
        let k = vel + omega * x0
        let e = exp(-omega * dt)
        let x = (x0 + k * dt) * e
        vel = -omega * x + k * e
        pos = x + target
    }

    @objc private func tick(_ l: CADisplayLink) {
        let now = l.timestamp
        let dt = min(max(now - lastFrame, 0), 0.1)
        lastFrame = now
        if let p = pendingTarget {
            step(dt / 2)
            target = p
            pendingTarget = nil
            step(dt / 2)
        } else {
            step(dt)
        }
        if abs(vel) < minChange * 62.5 && abs(pos - target) < minChange {
            pos = target; vel = 0
            apply?(CGFloat(pos))
            stop()
            return
        }
        apply?(CGFloat(pos))
    }
}
