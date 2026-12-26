import SwiftUI

/// v1 entry point. The host is a plain SwiftUI app: one window showing
/// the LAN address, the session PIN and live stats. No menu-bar-only
/// mode in v1 — a visible window makes the two permission prompts and
/// the PIN obvious, and makes it obvious the host is running.
@main
struct MacRemoteDesktopApp: App {
    @StateObject private var host = HostController()

    var body: some Scene {
        WindowGroup {
            ContentView(host: host)
                .frame(minWidth: 460, minHeight: 380)
        }
        .windowResizability(.contentSize)
    }
}
