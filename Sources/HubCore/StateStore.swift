import Foundation

/// What Hub remembers between runs: ~/Library/Application Support/Hub/state.json.
public struct HubState: Codable, Sendable, Equatable {
    public var version: Int = 1
    /// Registry URLs. Empty means "use the built-in default".
    public var registries: [String] = []
    public var installed: [String: InstalledRecord] = [:]
    /// Ids whose "Update automatically" switch is off.
    public var autoUpdateOff: [String] = []
    public var failures: [String: FailureRecord] = [:]
    public var lastCheck: Date?

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        registries = try c.decodeIfPresent([String].self, forKey: .registries) ?? []
        // One unreadable record must not cost the rest of the state.
        installed = (try? c.decodeIfPresent([String: InstalledRecord].self, forKey: .installed)) ?? [:]
        autoUpdateOff = try c.decodeIfPresent([String].self, forKey: .autoUpdateOff) ?? []
        failures = (try? c.decodeIfPresent([String: FailureRecord].self, forKey: .failures)) ?? [:]
        lastCheck = try c.decodeIfPresent(Date.self, forKey: .lastCheck)
    }
}

public struct InstalledRecord: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var version: String
    public var path: String
    public var registry: String?
    /// The signer requirement this app was installed with. A different one in the registry
    /// blocks updates until the user confirms.
    public var signer: String
    public var installedAt: Date
    public var dataPaths: [String]?
    public var summary: String?
    public var homepage: String?

    public init(id: String, name: String, version: String, path: String, registry: String?, signer: String,
                installedAt: Date = Date(), dataPaths: [String]? = nil, summary: String? = nil, homepage: String? = nil) {
        self.id = id; self.name = name; self.version = version; self.path = path; self.registry = registry
        self.signer = signer; self.installedAt = installedAt; self.dataPaths = dataPaths
        self.summary = summary; self.homepage = homepage
    }
}

public struct FailureRecord: Codable, Sendable, Equatable {
    /// Consecutive failures for this app.
    public var count: Int
    public var failure: HubFailure

    public init(count: Int, failure: HubFailure) { self.count = count; self.failure = failure }
}

/// Reads and writes state.json. The window and the background agent are separate processes,
/// so every change is a read-modify-write under a file lock.
public final class StateStore: Sendable {
    public let url: URL
    private let lockURL: URL

    public init(directory: URL) {
        url = directory.appendingPathComponent("state.json")
        lockURL = directory.appendingPathComponent("state.lock")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    public func load() -> HubState {
        guard let data = try? Data(contentsOf: url) else { return HubState() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let state = try? decoder.decode(HubState.self, from: data) { return state }
        // Unreadable: keep the broken file for inspection and start clean. Apps on disk are re-adopted.
        let backup = url.deletingLastPathComponent().appendingPathComponent("state.corrupt.json")
        try? FileManager.default.removeItem(at: backup)
        try? FileManager.default.moveItem(at: url, to: backup)
        return HubState()
    }

    @discardableResult
    public func update(_ change: (inout HubState) -> Void) -> HubState {
        let lock = FileLock.acquire(lockURL, timeout: 10)
        defer { lock?.unlock() }
        var state = load()
        change(&state)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? encoder.encode(state) { try? data.write(to: url, options: .atomic) }
        return state
    }
}

/// An exclusive advisory lock on a file (flock). Released on `unlock()` or when the object dies.
public final class FileLock: @unchecked Sendable {
    private var fd: Int32

    private init(fd: Int32) { self.fd = fd }

    /// Tries until `timeout` passes. Returns nil when someone else still holds the lock.
    public static func acquire(_ url: URL, timeout: TimeInterval) -> FileLock? {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if Date() >= deadline { close(fd); return nil }
            usleep(100_000)
        }
        return FileLock(fd: fd)
    }

    public func unlock() {
        guard fd >= 0 else { return }
        flock(fd, LOCK_UN)
        close(fd)
        fd = -1
    }

    deinit { unlock() }
}

public extension HubEnvironment {
    /// Held by whichever Hub process, window or agent, is installing or uninstalling right now.
    var installLockURL: URL { supportDir.appendingPathComponent("install.lock") }
}
