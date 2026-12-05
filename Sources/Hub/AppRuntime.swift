import AppKit
import HubCore

/// What the window needs from the process around it.
@MainActor
final class AppRuntime {
    static let shared = AppRuntime()

    let engine: any HubEngine = LiveSupport.makeEngine()

    /// Called once when the main window first appears.
    func windowDidAppear() {
        LiveSupport.registerBackgroundAgent()
        LiveSupport.requestNotificationPermission()
    }

    /// Called after Hub replaced its own bundle: starts the new Hub and quits this one.
    func relaunchAfterSelfUpdate() {
        LiveSupport.relaunch()
    }
}
