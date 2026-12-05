import Foundation
import Testing
@testable import HubCore

/// Stands in for `launchctl` and keeps just enough launchd state to answer `print`.
final class FakeLaunchctl: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [[String]] = []
    private var _loaded = false
    private var _bootstrapStatus: Int32 = 0
    private var _lingerPrints = 0
    private var lingering = 0

    var calls: [[String]] { lock.withLock { _calls } }
    var loaded: Bool {
        get { lock.withLock { _loaded } }
        set { lock.withLock { _loaded = newValue } }
    }
    /// Exit status `bootstrap` returns; anything but 0 leaves the job unloaded.
    var bootstrapStatus: Int32 {
        get { lock.withLock { _bootstrapStatus } }
        set { lock.withLock { _bootstrapStatus = newValue } }
    }
    /// After `bootout`, `print` keeps reporting the job for this many calls, as launchd does
    /// while the process is still exiting.
    var lingerPrints: Int {
        get { lock.withLock { _lingerPrints } }
        set { lock.withLock { _lingerPrints = newValue } }
    }

    var verbs: [String] { calls.compactMap(\.first) }

    func run(_ arguments: [String]) -> Int32 {
        lock.withLock {
            _calls.append(arguments)
            switch arguments.first {
            case "print":
                guard _loaded else { return 113 }
                if lingering > 0 {
                    lingering -= 1
                    if lingering == 0 { _loaded = false }
                }
                return 0
            case "bootstrap":
                guard _bootstrapStatus == 0 else { return _bootstrapStatus }
                _loaded = true
                return 0
            case "bootout":
                if _lingerPrints > 0 { lingering = _lingerPrints } else { _loaded = false }
                return 0
            default:
                Issue.record("unexpected launchctl \(arguments)")
                return 1
            }
        }
    }
}

@Suite("LaunchAgent")
struct LaunchAgentTests {
    static let label = "com.hubtest.agent"
    static let domain = "gui/4242"

    private func withAgent<T>(_ body: (LaunchAgent, FakeLaunchctl, URL) throws -> T) throws -> T {
        let root = Temp.makeDir("launchagent")
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeLaunchctl()
        let agent = makeAgent(root: root, fake: fake)
        return try body(agent, fake, root)
    }

    private func makeAgent(root: URL, fake: FakeLaunchctl, interval: Int = 3600,
                           program: String = "/Applications/Hub.app/Contents/MacOS/Hub") -> LaunchAgent {
        LaunchAgent(label: Self.label, program: URL(fileURLWithPath: program), arguments: ["--agent", "--quiet"],
                    interval: interval, bundleID: "com.hubtest.hub",
                    // Not created yet: install must make it.
                    directory: root.appendingPathComponent("Library/LaunchAgents", isDirectory: true),
                    domain: Self.domain, launchctl: { fake.run($0) })
    }

    private var printArgs: [String] { ["print", "\(Self.domain)/\(Self.label)"] }

    @Test("install writes the expected property list and bootstraps it into the domain")
    func installWritesPlist() throws {
        try withAgent { agent, fake, _ in
            #expect(!fileExists(agent.directory))
            try agent.install()

            #expect(agent.plistURL.lastPathComponent == "\(Self.label).plist")
            let data = try Data(contentsOf: agent.plistURL)
            let plist = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            #expect(Set(plist.keys) == ["Label", "ProgramArguments", "RunAtLoad", "StartInterval", "ProcessType",
                                        "AssociatedBundleIdentifiers"])
            #expect(plist["Label"] as? String == Self.label)
            #expect(plist["ProgramArguments"] as? [String] == ["/Applications/Hub.app/Contents/MacOS/Hub", "--agent", "--quiet"])
            #expect(plist["RunAtLoad"] as? Bool == true)
            #expect(plist["StartInterval"] as? Int == 3600)
            #expect(plist["ProcessType"] as? String == "Background")
            #expect(plist["AssociatedBundleIdentifiers"] as? [String] == ["com.hubtest.hub"])

            #expect(fake.calls.last == ["bootstrap", Self.domain, agent.plistURL.path])
            #expect(fake.loaded)
        }
    }

    @Test("isInstalled needs both the matching file and a loaded job")
    func isInstalledStates() throws {
        try withAgent { agent, fake, root in
            #expect(!agent.isInstalled)

            try agent.install()
            #expect(agent.isInstalled)

            fake.loaded = false
            #expect(!agent.isInstalled)

            fake.loaded = true
            #expect(!makeAgent(root: root, fake: fake, interval: 60).isInstalled)
            #expect(!makeAgent(root: root, fake: fake, program: "/Users/someone/Applications/Hub.app/Contents/MacOS/Hub").isInstalled)
            #expect(agent.isInstalled)
        }
    }

    @Test("install on a loaded job boots it out and bootstraps only once launchd lets go")
    func installReplacesLoadedJob() throws {
        try withAgent { agent, fake, _ in
            fake.loaded = true
            try agent.install()
            #expect(fake.calls == [
                printArgs,
                ["bootout", "\(Self.domain)/\(Self.label)"],
                printArgs,
                ["bootstrap", Self.domain, agent.plistURL.path],
            ])
        }
    }

    @Test("install waits while a booted-out job is still shutting down")
    func installWaitsForShutdown() throws {
        try withAgent { agent, fake, _ in
            fake.loaded = true
            fake.lingerPrints = 3
            try agent.install()
            // One print before bootout, three that still see the job, one that sees it gone.
            #expect(fake.verbs == ["print", "bootout", "print", "print", "print", "print", "bootstrap"])
            #expect(fake.loaded)
        }
    }

    @Test("install does not boot out anything when nothing is loaded")
    func installWithoutLoadedJob() throws {
        try withAgent { agent, fake, _ in
            try agent.install()
            #expect(fake.verbs == ["print", "bootstrap"])
        }
    }

    @Test("uninstall boots the job out, deletes the file and says whether there was anything")
    func uninstallRemovesJobAndFile() throws {
        try withAgent { agent, fake, _ in
            #expect(try !agent.uninstall())
            #expect(fake.verbs == ["print", "print"])

            try agent.install()
            #expect(try agent.uninstall())
            #expect(!fake.loaded)
            #expect(!fileExists(agent.plistURL))
            #expect(fake.verbs.suffix(4) == ["print", "print", "bootout", "print"])
        }
    }

    @Test("a failing bootstrap throws a file operation error with the exit status")
    func bootstrapFailure() throws {
        try withAgent { agent, fake, _ in
            fake.bootstrapStatus = 5
            #expect {
                try agent.install()
            } throws: { error in
                guard case .fileOperation(let message) = error as? HubError else { return false }
                return message.contains("exit 5")
            }
            #expect(!fake.loaded)
        }
    }
}
