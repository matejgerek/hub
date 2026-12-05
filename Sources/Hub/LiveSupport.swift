import AppKit
import HubCore
import ServiceManagement
import UserNotifications

/// The parts of the app that are not the window: the real engine, the launchd agent,
/// notifications and relaunching after a self-update.
enum LiveSupport {
    static let agentPlist = "com.matejgerek.hub.agent.plist"

    @MainActor static func makeEngine() -> any HubEngine { LiveHubEngine(env: .live()) }

    /// True when this is the installed copy, not a development build run from a build folder.
    static var isInstalledCopy: Bool { Bundle.main.bundlePath.hasPrefix("/Applications/") }

    /// Registers the bundled LaunchAgent that runs `Hub --agent` at login and every 6 hours.
    static func registerBackgroundAgent() {
        guard isInstalledCopy else { return }
        let log = HubLog(directory: HubEnvironment.live().logDir)
        let service = SMAppService.agent(plistName: agentPlist)
        guard service.status != .enabled else { return }
        do {
            try service.register()
            log.write("agent: registered with launchd")
        } catch {
            log.write("agent: could not register with launchd: \(error.localizedDescription)")
        }
    }

    static func requestNotificationPermission() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in
            Task { await reportOwnStatus() }
        }
    }

    /// Writes Hub's own status report: whether it may post notifications.
    static func reportOwnStatus() async {
        guard isInstalledCopy, let id = Bundle.main.bundleIdentifier else { return }
        let state: PermissionState
        switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
        case .notDetermined: state = .undetermined
        case .denied: state = .denied
        default: state = .granted
        }
        let store = StatusReportStore(directory: HubEnvironment.live().statusDir)
        try? store.write(StatusReport(id: id, permissions: ["notifications": state]))
    }

    /// Starts the Hub now on disk and quits this process.
    @MainActor static func relaunch() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        // The path is passed as an argument, never spliced into the script.
        process.arguments = ["-c", "sleep 0.8; exec /usr/bin/open -n \"$0\"", Bundle.main.bundlePath]
        try? process.run()
        NSApp.terminate(nil)
    }

    static func notify(title: String, body: String) async {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }
}

/// `Hub --agent`: one headless pass, started by launchd. Checks, installs what is newer,
/// posts one notification per updated app, exits.
enum AgentMode {
    static func run() -> Never {
        Task {
            let engine = LiveHubEngine(env: .live())
            let report = await engine.runAgentPass()
            for outcome in report.updated {
                await LiveSupport.notify(title: "\(outcome.name) updated", body: "\(outcome.name) updated to \(outcome.version)")
            }
            // A flaky network should not nag: speak up only at the third failure in a row.
            for failure in report.failed where failure.count == 3 {
                await LiveSupport.notify(title: "\(failure.name) could not update", body: failure.message)
            }
            engine.logger.flush()
            exit(0)
        }
        dispatchMain()
    }
}
