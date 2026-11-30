import SwiftUI

@main
struct WorksetWatchApp: App {
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            WatchHomeView()
        }
        .onChange(of: phase) { _, now in
            // Whatever waited for a connection goes out when the app comes back to the front.
            guard now == .active else { return }
            SetReporter.flush()
            CaptureUploader.flush()
            OpsLog.flush()
        }
    }
}
