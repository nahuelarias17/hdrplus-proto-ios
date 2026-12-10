import SwiftUI
import UIKit

@main
struct HDRPlusProtoApp: App {
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Cierres por memoria y crashes del uso real (MetricKit) → ShotLog.
        FieldDiagnostics.shared.start()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
                // Mientras la app está abierta la pantalla no se apaga sola (astro y
                // exposiciones largas duran minutos). iOS lo restablece al salir de la app.
                .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        }
        .onChange(of: scenePhase) { phase in
            UIApplication.shared.isIdleTimerDisabled = (phase == .active)
        }
    }
}
