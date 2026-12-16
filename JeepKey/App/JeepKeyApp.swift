import SwiftUI

@main
struct JeepKeyApp: App {
    @StateObject private var pod = PodLink.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            MainView()
                .environmentObject(pod)
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active { pod.appBecameActive() }
        }
    }
}
