import AppKit
import Foundation

/// Where Hub reads and writes, and how it touches the rest of the system.
/// Everything is injectable so the engine can be tested inside a temporary folder.
public struct HubEnvironment: Sendable {
    public static let defaultRegistryURL =
        URL(string: "https://raw.githubusercontent.com/matejgerek/hub-registry/main/registry.json")!

    /// Where apps are installed: /Applications.
    public var applicationsDir: URL
    /// Other places an existing copy may sit (e.g. ~/Applications). Hub adopts from there, never installs there.
    public var otherApplicationsDirs: [URL]
    public var homeDir: URL
    /// state.json and the lock file.
    public var supportDir: URL
    /// HTTP cache, downloads and staging.
    public var cacheDir: URL
    public var logDir: URL
    /// Used when state.json names no registries.
    public var defaultRegistries: [URL]
    /// Hub's own bundle id, so it can recognise its own entry.
    public var ownBundleID: String?
    public var arch: String
    public var osVersion: Version
    public var system: any SystemActions

    public init(applicationsDir: URL, otherApplicationsDirs: [URL], homeDir: URL, supportDir: URL, cacheDir: URL,
                logDir: URL, defaultRegistries: [URL], ownBundleID: String?, arch: String, osVersion: Version,
                system: any SystemActions) {
        self.applicationsDir = applicationsDir; self.otherApplicationsDirs = otherApplicationsDirs
        self.homeDir = homeDir; self.supportDir = supportDir; self.cacheDir = cacheDir; self.logDir = logDir
        self.defaultRegistries = defaultRegistries; self.ownBundleID = ownBundleID; self.arch = arch
        self.osVersion = osVersion; self.system = system
    }

    /// Where apps report their own status, one `<id>.json` each.
    public var statusDir: URL { supportDir.appendingPathComponent("status", isDirectory: true) }

    public static func live() -> HubEnvironment {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let library = home.appendingPathComponent("Library")
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return HubEnvironment(
            applicationsDir: URL(fileURLWithPath: "/Applications", isDirectory: true),
            otherApplicationsDirs: [home.appendingPathComponent("Applications", isDirectory: true)],
            homeDir: home,
            supportDir: library.appendingPathComponent("Application Support/Hub", isDirectory: true),
            cacheDir: library.appendingPathComponent("Caches/Hub", isDirectory: true),
            logDir: library.appendingPathComponent("Logs/Hub", isDirectory: true),
            defaultRegistries: [defaultRegistryURL],
            ownBundleID: Bundle.main.bundleIdentifier,
            arch: currentArch,
            osVersion: Version("\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)")!,
            system: LiveSystem())
    }

    public static var currentArch: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }
}

/// Side effects outside Hub's own folders.
public protocol SystemActions: Sendable {
    /// Ask every running instance of the app to quit, wait up to `timeout`, then force it.
    /// Returns whether it was running.
    func quit(bundleID: String, timeout: TimeInterval) async -> Bool
    func launch(_ app: URL) async
    /// `tccutil reset All <bundleID>`: forget the app's privacy grants.
    func resetPrivacy(bundleID: String)
    func trash(_ url: URL) throws
    /// Ask every running app to write its status report again.
    func requestStatusReports()
}

public struct LiveSystem: SystemActions {
    public init() {}

    public func quit(bundleID: String, timeout: TimeInterval) async -> Bool {
        let own = ProcessInfo.processInfo.processIdentifier
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != own && $0.processIdentifier > 0 }
        guard !apps.isEmpty else { return false }
        let pids = apps.map(\.processIdentifier)
        apps.forEach { _ = $0.terminate() }
        if await Self.waitForExit(pids, timeout: timeout) { return true }
        apps.forEach { _ = $0.forceTerminate() }
        if await Self.waitForExit(pids, timeout: 2) { return true }
        pids.forEach { _ = kill($0, SIGKILL) }
        _ = await Self.waitForExit(pids, timeout: 1)
        return true
    }

    private static func waitForExit(_ pids: [pid_t], timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            // kill(pid, 0) fails with ESRCH once the process is gone.
            if pids.allSatisfy({ kill($0, 0) != 0 && errno == ESRCH }) { return true }
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    public func launch(_ app: URL) async {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        do {
            _ = try await NSWorkspace.shared.openApplication(at: app, configuration: config)
        } catch {
            _ = Shell.run("/usr/bin/open", [app.path])
        }
    }

    public func resetPrivacy(bundleID: String) {
        _ = Shell.run("/usr/bin/tccutil", ["reset", "All", bundleID])
    }

    public func trash(_ url: URL) throws {
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    public func requestStatusReports() {
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name(StatusReport.requestNotification), object: nil, userInfo: nil, deliverImmediately: true)
    }
}

enum Shell {
    /// Runs a tool and returns its exit status and combined output. Arguments are passed as an
    /// array, never through a shell.
    @discardableResult
    static func run(_ tool: String, _ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return (-1, error.localizedDescription) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

/// Appends timestamped lines to ~/Library/Logs/Hub/hub.log.
public final class HubLog: @unchecked Sendable {
    private let url: URL
    private let queue = DispatchQueue(label: "hub.log")
    private let formatter = ISO8601DateFormatter()

    public init(directory: URL) {
        url = directory.appendingPathComponent("hub.log")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    public func write(_ message: String) {
        queue.async { [url, formatter] in
            let line = "\(formatter.string(from: Date())) \(message)\n"
            let fm = FileManager.default
            if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 1_000_000 {
                let old = url.deletingLastPathComponent().appendingPathComponent("hub.old.log")
                try? fm.removeItem(at: old)
                try? fm.moveItem(at: url, to: old)
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(line.utf8))
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }

    /// Blocks until queued lines are on disk. For the agent, right before it exits.
    public func flush() { queue.sync {} }
}
