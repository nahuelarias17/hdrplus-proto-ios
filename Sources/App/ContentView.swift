import Combine
import SwiftUI
import UIKit

@MainActor
final class AppModel: ObservableObject {
    @Published var busy = false
    @Published var message = ""
    @Published var lastImage: UIImage?
    @Published var report = ""
    @Published var tuning = Tuning()
    @Published var cameraStatus = ""
    @Published var cameraReady = false

    let camera = CameraController()
    private let processingQueue = DispatchQueue(label: "hdrplus.processing", qos: .userInitiated)
    private var pipeline: HDRPlusPipeline?
    private var subscriptions: Set<AnyCancellable> = []

    func start() {
        guard pipeline == nil else { return }
        camera.$status.receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.cameraStatus = $0 }
            .store(in: &subscriptions)
        camera.$isReady.receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.cameraReady = $0 }
            .store(in: &subscriptions)
        camera.start()
        do {
            pipeline = try HDRPlusPipeline(tuning: tuning)
        } catch {
            message = error.localizedDescription
        }
    }

    func shoot() {
        guard !busy, let pipeline else { return }
        busy = true
        message = "Capturando…"
        pipeline.tuning = tuning
        let tuning = self.tuning
        let queue = processingQueue

        camera.captureBurst(tuning: tuning, progress: { [weak self] done, total in
            Task { @MainActor in self?.message = "Capturando \(done)/\(total)…" }
        }, completion: { [weak self] result in
            switch result {
            case .failure(let error):
                Task { @MainActor in
                    self?.message = error.localizedDescription
                    self?.busy = false
                }
            case .success(let burst):
                queue.async {
                    self?.run(pipeline: pipeline, burst: burst)
                }
            }
        })
    }

    nonisolated private func run(pipeline: HDRPlusPipeline, burst: CapturedBurst) {
        do {
            let out = try pipeline.process(burst) { text in
                Task { @MainActor [weak self] in self?.message = text }
            }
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
}

struct ContentView: View {
    @StateObject private var model = AppModel()
    @State private var showSettings = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraPreview(session: model.camera.session)
                .ignoresSafeArea()

            VStack {
                HStack {
                    Text(model.cameraStatus)
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.8))
                    Spacer()
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "slider.horizontal.3").foregroundColor(.white)
                    }
                    .disabled(model.busy)
                }
                .padding()

                Spacer()

                if !model.message.isEmpty {
                    Text(model.message)
                        .font(.footnote)
                        .padding(8)
                        .background(Color.black.opacity(0.6))
                        .foregroundColor(.white)
                        .cornerRadius(8)
                }
                if !model.report.isEmpty {
                    Text(model.report)
                        .font(.caption2.monospaced())
                        .foregroundColor(.white.opacity(0.8))
                        .padding(.horizontal)
                }

                HStack {
                    if let img = model.lastImage {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 56, height: 56)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    } else {
                        Color.clear.frame(width: 56, height: 56)
                    }
                    Spacer()
                    Button(action: model.shoot) {
                        ZStack {
                            Circle().stroke(Color.white, lineWidth: 4).frame(width: 76, height: 76)
                            Circle().fill(model.busy ? Color.gray : Color.white).frame(width: 62, height: 62)
                            if model.busy { ProgressView() }
                        }
                    }
                    .disabled(model.busy || !model.cameraReady)
                    Spacer()
                    Color.clear.frame(width: 56, height: 56)
                }
                .padding(.horizontal, 30)
                .padding(.bottom, 30)
            }
        }
        .onAppear { model.start() }
        .sheet(isPresented: $showSettings) {
            SettingsView(tuning: $model.tuning)
        }
    }
}

struct SettingsView: View {
    @Binding var tuning: Tuning

    var body: some View {
        NavigationView {
            Form {
                Section("Ráfaga") {
                    Stepper("Frames: \(tuning.burstCount)", value: $tuning.burstCount, in: 2...15)
                    VStack(alignment: .leading) {
                        Text(String(format: "Subexposición: %.1f EV", tuning.underexposureEV))
                        Slider(value: $tuning.underexposureEV, in: 0...3, step: 0.5)
                    }
                    VStack(alignment: .leading) {
                        Text(String(format: "Exposición máx.: %.0f ms", tuning.maxHandheldExposureMs))
                        Slider(value: $tuning.maxHandheldExposureMs, in: 10...tuning.maxExposureMs)
                    }
                }
                Section("Merge") {
                    VStack(alignment: .leading) {
                        Text(String(format: "Robustez: %.1f", tuning.mergeRobustness))
                        Slider(value: $tuning.mergeRobustness, in: 0.5...20)
                    }
                }
                Section("Terminado") {
                    VStack(alignment: .leading) {
                        Text(String(format: "Denoise de croma ×%.1f", tuning.chromaDenoiseMultiplier))
                        Slider(value: $tuning.chromaDenoiseMultiplier, in: 0.5...4)
                    }
                    VStack(alignment: .leading) {
                        Text(String(format: "Nitidez ×%.2f", tuning.sharpenGlobalScale))
                        Slider(value: $tuning.sharpenGlobalScale, in: 0...1)
                    }
                }
            }
            .navigationTitle("Ajustes")
        }
    }
}
