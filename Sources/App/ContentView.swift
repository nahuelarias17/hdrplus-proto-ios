import Combine
import SwiftUI
import UIKit

/// Errores de una toma que llegan desde la cola de proceso.
final class ShotState: @unchecked Sendable {
    var error: Error?
}

@MainActor
final class AppModel: ObservableObject {
    @Published var busy = false
    @Published var message = ""
    @Published var lastImage: UIImage?
    @Published var report = ""
    @Published var tuning = Tuning() {
        didSet { motion.threshold = tuning.tripodSpeedRadPerSec }
    }
    @Published var cameraStatus = ""
    @Published var cameraReady = false
    @Published var isRecording = false
    @Published var onTripod = false
    @Published var recordSeconds = 0
    @Published var mode: CaptureMode = .photo {
        didSet { if mode != oldValue { modeChanged() } }
    }
    @Published var video = VideoSettings() {
        didSet { if video != oldValue, mode == .video { camera.setMode(.video, video: video) } }
    }

    let camera = CameraController()
    let motion = MotionMonitor()
    private let processingQueue = DispatchQueue(label: "hdrplus.processing", qos: .userInitiated)
    private var pipeline: HDRPlusPipeline?
    private var subscriptions: Set<AnyCancellable> = []
    private var recordTimer: Timer?

    /// Qué toma sale al disparar en el modo actual.
    var shotKind: ShotKind {
        mode == .night ? (onTripod ? .astro : .night) : .normal
    }

    func start() {
        guard pipeline == nil else { return }
        camera.$status.receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.cameraStatus = $0 }
            .store(in: &subscriptions)
        camera.$isReady.receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.cameraReady = $0 }
            .store(in: &subscriptions)
        camera.$isRecording.receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.recordingChanged($0) }
            .store(in: &subscriptions)
        motion.$onTripod.receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.onTripod = $0 }
            .store(in: &subscriptions)
        motion.threshold = tuning.tripodSpeedRadPerSec
        motion.start()
        camera.start(mode: mode, video: video)
        do {
            pipeline = try HDRPlusPipeline(tuning: tuning)
        } catch {
            message = error.localizedDescription
        }
    }

    private func modeChanged() {
        message = ""
        if mode == .video {
            let v = video
            CameraController.requestMicrophone { [weak self] in
                Task { @MainActor in self?.camera.setMode(.video, video: v) }
            }
        } else {
            camera.setMode(mode, video: video)
        }
    }

    func shutter() {
        if mode == .video { toggleRecording() } else { shoot() }
    }

    // MARK: - Foto / Noche / Astro / Retrato

    private func shoot() {
        guard !busy, let pipeline else { return }
        var t = tuning
        if mode == .portrait { t.burstCount = t.portraitFrameCount }
        let kind = shotKind
        guard let plan = camera.plan(tuning: t, kind: kind) else {
            message = CameraError.notReady.localizedDescription
            return
        }
        busy = true
        pipeline.tuning = t
        let queue = processingQueue
        let state = ShotState()
        let session = pipeline.makeSession(plan: plan, portraitMode: mode == .portrait) { text in
            Task { @MainActor [weak self] in self?.message = text }
        }
        let total = plan.frameCount
        let perFrame = plan.durationSeconds
        message = kind == .normal
            ? "Capturando…"
            : String(format: "%@: %d frames de %.2f s · no muevas el teléfono", kind.rawValue, total, perFrame)

        camera.captureBurst(plan: plan, onFrame: { [weak self] frame, n in
            queue.async {
                guard state.error == nil else { return }
                do { try session.add(frame) } catch { state.error = error }
            }
            let left = Double(total - n) * perFrame
            Task { @MainActor in
                self?.message = left >= 1
                    ? String(format: "Capturando %d/%d · quedan %.0f s", n, total, left)
                    : "Capturando \(n)/\(total)…"
            }
        }, completion: { [weak self] result in
            queue.async {
                if case .failure(let e) = result { state.error = e }
                if let e = state.error {
                    Task { @MainActor in
                        self?.message = e.localizedDescription
                        self?.busy = false
                    }
                    return
                }
                self?.finish(session)
            }
        })
    }

    nonisolated private func finish(_ session: BurstSession) {
        do {
            let out = try session.finish()
            let image = UIImage(data: out.heic)
            PhotoSaver.saveHEIC(out.heic) { saved in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.lastImage = image
                    self.report = out.report.summary
                    switch saved {
                    case .success: self.message = "Guardada en Fotos"
                    case .failure(let e): self.message = e.localizedDescription
                    }
                    self.busy = false
                }
            }
        } catch {
            Task { @MainActor [weak self] in
                self?.message = error.localizedDescription
                self?.busy = false
            }
        }
    }

    // MARK: - Video

    private func toggleRecording() {
        camera.toggleRecording { [weak self] result in
            switch result {
            case .failure(let e):
                Task { @MainActor in self?.message = e.localizedDescription }
            case .success(let url):
                PhotoSaver.saveVideo(url) { saved in
                    Task { @MainActor in
                        switch saved {
                        case .success: self?.message = "Video guardado en Fotos"
                        case .failure(let e): self?.message = e.localizedDescription
                        }
                    }
                }
            }
        }
    }

    private func recordingChanged(_ rec: Bool) {
        isRecording = rec
        recordTimer?.invalidate()
        recordSeconds = 0
        if rec {
            message = ""
            recordTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.recordSeconds += 1 }
            }
        }
    }
}

struct ContentView: View {
    @StateObject private var model = AppModel()
    @State private var showSettings = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraPreview(session: model.camera.session)
                .ignoresSafeArea()

            VStack(spacing: 10) {
                topBar
                Spacer()
                messages
                modePicker
                bottomBar
            }
        }
        .onAppear { model.start() }
        .sheet(isPresented: $showSettings) {
            SettingsView(tuning: $model.tuning, video: $model.video)
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            if model.mode == .video {
                if model.isRecording {
                    Label(String(format: "%02d:%02d", model.recordSeconds / 60, model.recordSeconds % 60),
                          systemImage: "record.circle")
                        .foregroundColor(.red)
                        .chip()
                } else {
                    Menu {
                        Picker("Estabilización", selection: $model.video.stabilization) {
                            ForEach(VideoStabilization.allCases) { Text($0.rawValue).tag($0) }
                        }
                    } label: {
                        Label(model.video.stabilization.rawValue, systemImage: "hand.raised")
                            .chip()
                    }
                    Menu {
                        Picker("Resolución", selection: $model.video.resolution) {
                            ForEach(VideoResolution.allCases) { Text($0.rawValue).tag($0) }
                        }
                        Picker("FPS", selection: $model.video.fps) {
                            Text("24").tag(24); Text("30").tag(30); Text("60").tag(60)
                        }
                    } label: {
                        Text("\(model.video.resolution.rawValue) · \(model.video.fps)").chip()
                    }
                }
            } else if model.mode == .night {
                Label(model.onTripod ? "Astro · \(model.tuning.astroDuration.label)" : "Noche a mano",
                      systemImage: model.onTripod ? "sparkles" : "moon.fill")
                    .chip(highlight: model.onTripod)
            }
            Spacer()
            Button { showSettings = true } label: {
                Image(systemName: "gearshape").foregroundColor(.white).font(.title3)
            }
            .disabled(model.busy || model.isRecording)
        }
        .padding(.horizontal)
        .padding(.top, 8)
    }

    @ViewBuilder private var messages: some View {
        if !model.message.isEmpty {
            Text(model.message)
                .font(.footnote)
                .padding(8)
                .background(Color.black.opacity(0.6))
                .foregroundColor(.white)
                .cornerRadius(8)
        }
        if !model.report.isEmpty && model.mode != .video {
            Text(model.report)
                .font(.caption2.monospaced())
                .foregroundColor(.white.opacity(0.75))
                .padding(.horizontal)
        }
        Text(model.cameraStatus)
            .font(.caption2)
            .foregroundColor(.white.opacity(0.6))
    }

    private var modePicker: some View {
        HStack(spacing: 22) {
            ForEach(CaptureMode.allCases) { m in
                Button { model.mode = m } label: {
                    Text(m.rawValue)
                        .font(.subheadline.weight(model.mode == m ? .semibold : .regular))
                        .foregroundColor(model.mode == m ? .black : .white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(model.mode == m ? Color.white : Color.clear)
                        .clipShape(Capsule())
                }
                .disabled(model.busy || model.isRecording)
            }
        }
    }

    private var bottomBar: some View {
        HStack {
            Group {
                if let img = model.lastImage {
                    Image(uiImage: img).resizable().scaledToFill()
                } else {
                    Color.white.opacity(0.1)
                }
            }
            .frame(width: 56, height: 56)
            .clipShape(Circle())
            Spacer()
            Button(action: model.shutter) { shutterIcon }
                .disabled(model.busy || !model.cameraReady)
            Spacer()
            Color.clear.frame(width: 56, height: 56)
        }
        .padding(.horizontal, 30)
        .padding(.bottom, 24)
    }

    private var shutterIcon: some View {
        ZStack {
            Circle().stroke(Color.white, lineWidth: 4).frame(width: 78, height: 78)
            switch model.mode {
            case .video:
                if model.isRecording {
                    RoundedRectangle(cornerRadius: 6).fill(Color.red).frame(width: 30, height: 30)
                } else {
                    Circle().fill(Color.red).frame(width: 62, height: 62)
                }
            case .night:
                Circle().fill(model.busy ? Color.gray : Color(white: 0.15)).frame(width: 64, height: 64)
                Image(systemName: model.onTripod ? "sparkles" : "moon.fill")
                    .foregroundColor(.yellow).font(.title2)
            default:
                Circle().fill(model.busy ? Color.gray : Color.white).frame(width: 64, height: 64)
                if model.mode == .portrait {
                    Image(systemName: "person.fill").foregroundColor(.black.opacity(0.5))
                }
            }
            if model.busy { ProgressView().tint(.white) }
        }
    }
}

private extension View {
    func chip(highlight: Bool = false) -> some View {
        self.font(.caption.weight(.medium))
            .foregroundColor(highlight ? .black : .white)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(highlight ? Color.yellow : Color.black.opacity(0.55))
            .clipShape(Capsule())
    }
}

struct SettingsView: View {
    @Binding var tuning: Tuning
    @Binding var video: VideoSettings

    var body: some View {
        NavigationView {
            Form {
                Section("Foto (HDR+)") {
                    Stepper("Frames: \(tuning.burstCount)", value: $tuning.burstCount, in: 2...15)
                    slider("Subexposición", value: $tuning.underexposureEV, range: 0...3, format: "%.1f EV")
                    slider("Intensidad HDR", value: $tuning.hdrStrength, range: 0...2, format: "×%.2f")
                    VStack(alignment: .leading) {
                        Text(String(format: "Exposición máx.: %.0f ms", tuning.maxHandheldExposureMs))
                        Slider(value: $tuning.maxHandheldExposureMs, in: 10...tuning.maxExposureMs)
                    }
                }
                Section("Noche") {
                    Stepper("Frames: \(tuning.nightFrameCount)", value: $tuning.nightFrameCount, in: 4...30)
                    VStack(alignment: .leading) {
                        Text(String(format: "Exposición por frame: %.0f ms", tuning.nightHandheldMaxMs))
                        Slider(value: $tuning.nightHandheldMaxMs, in: 66...500)
                    }
                }
                Section("Astro (en trípode)") {
                    Picker("Duración", selection: $tuning.astroDuration) {
                        ForEach(AstroDuration.allCases) { Text($0.label).tag($0) }
                    }
                    VStack(alignment: .leading) {
                        Text(String(format: "Umbral de trípode: %.3f rad/s", tuning.tripodSpeedRadPerSec))
                        Slider(value: $tuning.tripodSpeedRadPerSec, in: 0.005...0.08)
                    }
                    slider("Píxeles calientes (escala)", value: $tuning.hotPixelScale, range: 1.1...4, format: "%.2f")
                }
                Section("Retrato") {
                    slider("Desenfoque", value: $tuning.portraitBlur, range: 0...0.03, format: "%.3f")
                    slider("Realce de caras", value: $tuning.portraitBrighten, range: 0...0.6, format: "%.2f")
                }
                Section {
                    Picker("Estabilización", selection: $video.stabilization) {
                        ForEach(VideoStabilization.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Text(video.stabilization.detail).font(.caption).foregroundColor(.secondary)
                    Picker("Resolución", selection: $video.resolution) {
                        ForEach(VideoResolution.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Picker("FPS", selection: $video.fps) {
                        Text("24").tag(24); Text("30").tag(30); Text("60").tag(60)
                    }
                    Toggle("HEVC (H.265)", isOn: $video.hevc)
                } header: {
                    Text("Video")
                }
                Section("Terminado") {
                    slider("Robustez del merge", value: $tuning.mergeRobustness, range: 0.5...20, format: "%.1f")
                    slider("Denoise de croma", value: $tuning.chromaDenoiseMultiplier, range: 0.5...4, format: "×%.1f")
                    slider("Nitidez", value: $tuning.sharpenGlobalScale, range: 0...1, format: "×%.2f")
                }
            }
            .navigationTitle("Ajustes")
        }
    }

    private func slider(_ title: String, value: Binding<Float>, range: ClosedRange<Float>,
                        format: String) -> some View {
        VStack(alignment: .leading) {
            Text("\(title): \(String(format: format, value.wrappedValue))")
            Slider(value: value, in: range)
        }
    }
}
