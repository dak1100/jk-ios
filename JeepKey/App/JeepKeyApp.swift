import SwiftUI

@main
struct JeepKeyApp: App {
    @StateObject private var pod = PodLink.shared

    var body: some Scene {
        WindowGroup {
            MonitorView()
                .environmentObject(pod)
        }
    }
}
