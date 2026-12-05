import Foundation

/// A per-user LaunchAgent: a property list in ~/Library/LaunchAgents that launchd loads at
/// login and that names the program by its path.
///
/// Hub schedules its background agent this way rather than through `SMAppService`. For an app
/// signed without a team ID, `SMAppService` pins the job to the code hash of the binary that
/// was on disk when it registered, and launchd then refuses every later build ("Launch
/// Constraint Violation"). Registering again does not replace the pinned hash. A job loaded
/// from ~/Library/LaunchAgents carries no such constraint, so it keeps starting whatever
/// build sits at the path, including one the agent itself just installed.
///
/// The label must not be one the app's bundle also holds a property list for in
/// Contents/Library/LaunchAgents: macOS files both under one background item.
public struct LaunchAgent: Sendable {
    public var label: String
    public var program: URL
    public var arguments: [String]
    /// Seconds between runs. The job also runs once when it is loaded.
    public var interval: Int
    /// The app the job belongs to, so System Settings lists it under that app's name.
    public var bundleID: String
    /// ~/Library/LaunchAgents.
    public var directory: URL
    /// launchd's name for the user's login session, `gui/<uid>`.
    public var domain: String
    /// Runs `launchctl` with the given arguments and returns its exit status.
    public var launchctl: @Sendable ([String]) -> Int32

    public init(label: String, program: URL, arguments: [String], interval: Int, bundleID: String, directory: URL,
                domain: String = "gui/\(getuid())",
                launchctl: @escaping @Sendable ([String]) -> Int32 = LaunchAgent.runLaunchctl) {
        self.label = label; self.program = program; self.arguments = arguments; self.interval = interval
        self.bundleID = bundleID; self.directory = directory; self.domain = domain; self.launchctl = launchctl
    }

    @Sendable public static func runLaunchctl(_ arguments: [String]) -> Int32 {
        Shell.run("/bin/launchctl", arguments).status
    }

    public var plistURL: URL { directory.appendingPathComponent("\(label).plist") }

    var propertyList: [String: Any] {
        [
            "Label": label,
            "ProgramArguments": [program.path] + arguments,
            "RunAtLoad": true,
            "StartInterval": interval,
            "ProcessType": "Background",
            "AssociatedBundleIdentifiers": [bundleID],
        ]
    }

    /// True when launchd has the job loaded and the file on disk says what this value says.
    public var isInstalled: Bool {
        guard let onDisk = NSDictionary(contentsOf: plistURL) else { return false }
        return onDisk.isEqual(to: propertyList) && isLoaded
    }

    /// Writes the property list and loads it, replacing a job already loaded under the label.
    /// A running job is stopped, and the new one starts straight away.
    public func install() throws {
        try unload()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: propertyList, format: .xml, options: 0)
            try data.write(to: plistURL, options: .atomic)
        } catch {
            throw HubError.fileOperation("Could not write \(plistURL.path): \(error.localizedDescription)")
        }
        let status = launchctl(["bootstrap", domain, plistURL.path])
        guard status == 0 else {
            throw HubError.fileOperation("launchctl could not load \(plistURL.lastPathComponent) (exit \(status)).")
        }
    }

    /// Unloads the job and deletes the property list. Returns false when there was neither.
    @discardableResult
    public func uninstall() throws -> Bool {
        let wasLoaded = isLoaded
        try unload()
        guard FileManager.default.fileExists(atPath: plistURL.path) else { return wasLoaded }
        do {
            try FileManager.default.removeItem(at: plistURL)
        } catch {
            throw HubError.fileOperation("Could not remove \(plistURL.path): \(error.localizedDescription)")
        }
        return true
    }

    private var isLoaded: Bool { launchctl(["print", "\(domain)/\(label)"]) == 0 }

    /// launchd removes a running job only once its process has gone, and refuses to load the
    /// label again until then.
    private func unload() throws {
        guard isLoaded else { return }
        _ = launchctl(["bootout", "\(domain)/\(label)"])
        let deadline = Date().addingTimeInterval(10)
        while isLoaded {
            guard Date() < deadline else {
                throw HubError.fileOperation("launchd did not let go of \(label).")
            }
            usleep(100_000)
        }
    }
}
