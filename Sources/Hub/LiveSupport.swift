import AppKit
import HubCore
import ServiceManagement
import UserNotifications

/// The parts of the app that are not the window: the real engine, the launchd agent,
/// notifications and relaunching after a self-update.
enum LiveSupport {
    static let agentLabel = "com.matejgerek.hub.updater"
    /// The label Hub 1.0.1 to 1.0.8 scheduled the agent under.
    private static let earlierAgentLabel = "com.matejgerek.hub.agent"

    @MainActor static func makeEngine() -> any HubEngine { LiveHubEngine(env: .live()) }

    /// True when this is the installed copy, not a development build run from a build folder.
    static var isInstalledCopy: Bool { Bundle.main.bundlePath.hasPrefix("/Applications/") }

    /// Makes sure launchd runs `Hub --agent` at login and every 6 hours.
    static func registerBackgroundAgent() {
        guard isInstalledCopy, let bundleID = Bundle.main.bundleIdentifier,
              let executable = Bundle.main.executableURL else { return }
        let env = HubEnvironment.live()
        let agent = LaunchAgent(
            label: agentLabel, program: executable, arguments: ["--agent"], interval: 6 * 60 * 60, bundleID: bundleID,
            directory: env.homeDir.appendingPathComponent("Library/LaunchAgents", isDirectory: true))
        // launchctl can take a moment, so keep it off the main thread.
        Task.detached(priority: .utility) {
            guard !agent.isInstalled else { return }
            // Loading the job again stops an agent that is running. Leave one that is in the
            // middle of an install alone; the next launch of the window tries again.
            guard let lock = FileLock.acquire(env.installLockURL, timeout: 0) else { return }
            defer { lock.unlock() }
            let log = HubLog(directory: env.logDir)
            removeEarlierAgent(replacedBy: agent, log: log)
            do {
                try agent.install()
                log.write("agent: loaded \(agent.plistURL.path)")
            } catch {
                log.write("agent: \(error.localizedDescription)")
            }
        }
    }

    /// Removes the agent as earlier versions scheduled it, under `earlierAgentLabel`.
    ///
    /// Hub 1.0.1 and 1.0.2 registered it through `SMAppService`, which only removes a
    /// registration while the property list it was made from is still in the bundle. Hub 1.0.7
    /// and 1.0.8 loaded it from ~/Library/LaunchAgents under the same label; macOS then files
    /// the job under the `SMAppService` item of that label and switches the item back on, so
    /// the job launchd refuses could return at the next login. The agent's own label keeps the
    /// two apart. Delete this and Resources/com.matejgerek.hub.agent.plist together once no
    /// Mac is left on those versions.
    private static func removeEarlierAgent(replacedBy agent: LaunchAgent, log: HubLog) {
        let service = SMAppService.agent(plistName: "\(earlierAgentLabel).plist")
        if service.status == .enabled || service.status == .requiresApproval {
            do {
                try service.unregister()
                log.write("agent: removed the SMAppService registration")
            } catch {
                log.write("agent: could not remove the SMAppService registration: \(error.localizedDescription)")
            }
        }
        var earlier = agent
        earlier.label = earlierAgentLabel
        do {
            if try earlier.uninstall() { log.write("agent: removed \(earlier.plistURL.path)") }
        } catch {
            log.write("agent: \(error.localizedDescription)")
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
