import Foundation

// MARK: - Registry (schema hub-registry/1)

/// A registry is pointers plus trust: which apps exist, where each manifest lives,
/// and which signer Hub accepts for it.
public struct Registry: Codable, Sendable, Equatable {
    public static let schemaPrefix = "hub-registry/1"

    public var schema: String
    public var name: String?
    /// Signer name -> macOS code requirement, e.g. `certificate leaf = H"…"`.
    public var signers: [String: String]
    public var apps: [RegistryApp]

    public init(schema: String = Registry.schemaPrefix, name: String? = nil,
                signers: [String: String], apps: [RegistryApp]) {
        self.schema = schema; self.name = name; self.signers = signers; self.apps = apps
    }
}

public struct RegistryApp: Codable, Sendable, Equatable {
    public var id: String
    public var manifest: String
    public var signer: String

    public init(id: String, manifest: String, signer: String) {
        self.id = id; self.manifest = manifest; self.signer = signer
    }
}

// MARK: - Manifest (schema hub-manifest/1)

/// The published `manifest.json` of one app. Pure data: no scripts, unknown fields ignored.
public struct Manifest: Codable, Sendable, Equatable {
    public static let schemaPrefix = "hub-manifest/1"
    public static let kindMacApp = "macos-app"

    public var schema: String
    public var id: String
    public var kind: String
    public var name: String
    public var summary: String?
    public var homepage: String?
    public var version: String
    public var requires: Requirements?
    public var install: InstallSpec?
    public var permissions: [Permission]?
    public var uninstall: UninstallSpec?
    public var released: String?
    public var commit: String?
    public var notes: String?
    public var icon: String?
    public var artifacts: [Artifact]?

    public struct Requirements: Codable, Sendable, Equatable {
        public var macos: String?
        public var arch: [String]?
        public init(macos: String? = nil, arch: [String]? = nil) { self.macos = macos; self.arch = arch }
    }

    public struct InstallSpec: Codable, Sendable, Equatable {
        /// For `macos-app`: the bundle's file name, e.g. `Tonal.app`.
        public var bundle: String?
        public init(bundle: String? = nil) { self.bundle = bundle }
    }

    public struct UninstallSpec: Codable, Sendable, Equatable {
        public var data: [String]?
        public init(data: [String]? = nil) { self.data = data }
    }

    public struct Artifact: Codable, Sendable, Equatable {
        public var url: String
        public var sha256: String
        public var size: Int64?
        public var format: String?
        public var arch: [String]?
        public init(url: String, sha256: String, size: Int64? = nil, format: String? = "zip", arch: [String]? = nil) {
            self.url = url; self.sha256 = sha256; self.size = size; self.format = format; self.arch = arch
        }
    }

    public init(schema: String = Manifest.schemaPrefix, id: String, kind: String = Manifest.kindMacApp,
                name: String, summary: String? = nil, homepage: String? = nil, version: String,
                requires: Requirements? = nil, install: InstallSpec? = nil, permissions: [Permission]? = nil,
                uninstall: UninstallSpec? = nil, released: String? = nil, commit: String? = nil,
                notes: String? = nil, icon: String? = nil, artifacts: [Artifact]? = nil) {
        self.schema = schema; self.id = id; self.kind = kind; self.name = name; self.summary = summary
        self.homepage = homepage; self.version = version; self.requires = requires; self.install = install
        self.permissions = permissions; self.uninstall = uninstall; self.released = released
        self.commit = commit; self.notes = notes; self.icon = icon; self.artifacts = artifacts
    }
}

/// A permission the app will ask for. Informational: Hub cannot grant it. Whether it is granted
/// comes from the app's own `StatusReport`.
public struct Permission: Codable, Sendable, Equatable, Hashable {
    /// e.g. `accessibility`, `audio-capture`, `local-network`, `microphone`, `screen-recording`.
    public var type: String
    public var reason: String?

    public init(type: String, reason: String? = nil) { self.type = type; self.reason = reason }

    /// Human name for the permission.
    public var title: String {
        switch type {
        case "accessibility": return "Accessibility"
        case "audio-capture": return "System Audio Recording"
        case "local-network": return "Local Network"
        case "microphone": return "Microphone"
        case "camera": return "Camera"
        case "screen-recording": return "Screen Recording"
        case "input-monitoring": return "Input Monitoring"
        case "full-disk-access": return "Full Disk Access"
        case "automation": return "Automation"
        case "bluetooth": return "Bluetooth"
        case "notifications": return "Notifications"
        default: return type.replacingOccurrences(of: "-", with: " ").capitalized
        }
    }

    /// Deep link to the matching pane in System Settings, when there is one.
    public var settingsURL: URL? {
        let base = "x-apple.systempreferences:com.apple.preference.security?"
        let anchor: String
        switch type {
        case "accessibility": anchor = "Privacy_Accessibility"
        case "audio-capture": anchor = "Privacy_AudioCapture"
        case "local-network": anchor = "Privacy_LocalNetwork"
        case "microphone": anchor = "Privacy_Microphone"
        case "camera": anchor = "Privacy_Camera"
        case "screen-recording": anchor = "Privacy_ScreenCapture"
        case "input-monitoring": anchor = "Privacy_ListenEvent"
        case "full-disk-access": anchor = "Privacy_AllFiles"
        case "automation": anchor = "Privacy_Automation"
        case "bluetooth": anchor = "Privacy_Bluetooth"
        case "notifications": return URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")
        default: return URL(string: base + "Privacy")
        }
        return URL(string: base + anchor)
    }
}

// MARK: - Version

/// Dotted numeric version. Compared numerically, missing parts count as zero.
public struct Version: Comparable, Sendable, CustomStringConvertible, Hashable {
    public let parts: [Int]
    public let description: String

    public init?(_ string: String) {
        let trimmed = string.trimmingCharacters(in: .whitespaces)
        let pieces = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard !pieces.isEmpty, pieces.count <= 6 else { return nil }
        var parts: [Int] = []
        for piece in pieces {
            guard !piece.isEmpty, piece.count <= 9, piece.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let n = Int(piece) else { return nil }
            parts.append(n)
        }
        self.parts = parts
        self.description = trimmed
    }

    public static func < (a: Version, b: Version) -> Bool {
        for i in 0..<max(a.parts.count, b.parts.count) {
            let x = i < a.parts.count ? a.parts[i] : 0
            let y = i < b.parts.count ? b.parts[i] : 0
            if x != y { return x < y }
        }
        return false
    }

    public static func == (a: Version, b: Version) -> Bool { !(a < b) && !(b < a) }

    public func hash(into hasher: inout Hasher) {
        var p = parts
        while p.last == 0 { p.removeLast() }
        hasher.combine(p)
    }
}

// MARK: - What the window shows

/// Everything the UI needs, as one value. The engine publishes a new one on every change.
public struct HubSnapshot: Sendable, Equatable {
    public var apps: [AppEntry]
    public var registries: [RegistryInfo]
    public var lastCheck: Date?
    public var isChecking: Bool

    public init(apps: [AppEntry] = [], registries: [RegistryInfo] = [], lastCheck: Date? = nil, isChecking: Bool = false) {
        self.apps = apps; self.registries = registries; self.lastCheck = lastCheck; self.isChecking = isChecking
    }

    public var updateCount: Int { apps.filter { $0.status == .updateAvailable }.count }
}

public struct RegistryInfo: Identifiable, Sendable, Equatable {
    public var url: URL
    public var name: String
    /// Set when the last fetch failed and no cached copy could be used.
    public var error: String?
    public var id: URL { url }

    public init(url: URL, name: String, error: String? = nil) { self.url = url; self.name = name; self.error = error }
}

public struct AppEntry: Identifiable, Sendable, Equatable {
    public var id: String
    public var registry: URL?
    public var name: String
    public var summary: String
    public var kind: String
    public var homepage: URL?
    public var iconURL: URL?
    public var latestVersion: String?
    public var released: Date?
    /// Release notes of the latest version, plain text, one change per line.
    public var notes: String?
    public var permissions: [Permission]
    /// What the installed app last reported about its permissions, by permission type.
    /// Empty when the app does not report. Otherwise every declared permission has a state,
    /// `unknown` when the report leaves it out.
    public var permissionStates: [String: PermissionState]
    /// When the app wrote that report.
    public var statusReported: Date?
    /// Paths (with `~`) the app declares as its data; offered for removal on uninstall.
    public var dataPaths: [String]
    public var installed: InstalledInfo?
    public var status: AppStatus
    /// Non-nil while Hub is working on this app.
    public var activity: AppActivity?
    public var autoUpdate: Bool
    /// The last install/update failure, until the next success.
    public var lastError: HubFailure?
    /// True for Hub's own entry. Hub cannot uninstall itself.
    public var isSelf: Bool

    public init(id: String, registry: URL? = nil, name: String, summary: String = "", kind: String = Manifest.kindMacApp,
                homepage: URL? = nil, iconURL: URL? = nil, latestVersion: String? = nil, released: Date? = nil,
                notes: String? = nil, permissions: [Permission] = [],
                permissionStates: [String: PermissionState] = [:], statusReported: Date? = nil, dataPaths: [String] = [],
                installed: InstalledInfo? = nil, status: AppStatus, activity: AppActivity? = nil,
                autoUpdate: Bool = true, lastError: HubFailure? = nil, isSelf: Bool = false) {
        self.id = id; self.registry = registry; self.name = name; self.summary = summary; self.kind = kind
        self.homepage = homepage; self.iconURL = iconURL; self.latestVersion = latestVersion
        self.released = released; self.notes = notes; self.permissions = permissions; self.dataPaths = dataPaths
        self.permissionStates = permissionStates; self.statusReported = statusReported
        self.installed = installed; self.status = status; self.activity = activity; self.autoUpdate = autoUpdate
        self.lastError = lastError; self.isSelf = isSelf
    }
}

public struct InstalledInfo: Sendable, Equatable {
    public var version: String
    public var path: URL
    /// True once Hub has installed or adopted this copy and keeps it updated.
    public var managed: Bool
    /// False when the copy on disk is signed by someone other than the registry's signer.
    /// Installing over it resets the app's privacy grants, so it asks for them once more.
    public var signerMatches: Bool
    /// True when the copy sits outside /Applications (e.g. ~/Applications). Installing moves it.
    public var needsMove: Bool

    public init(version: String, path: URL, managed: Bool, signerMatches: Bool = true, needsMove: Bool = false) {
        self.version = version; self.path = path; self.managed = managed
        self.signerMatches = signerMatches; self.needsMove = needsMove
    }
}

public enum AppStatus: Sendable, Equatable {
    case notInstalled
    case upToDate
    case updateAvailable
    /// Installed, but no longer listed in any registry. Hub stops updating it and offers Uninstall.
    case delisted
    /// Hub cannot handle this entry (unknown kind or schema, newer macOS needed, wrong architecture).
    case unsupported(String)
    /// The registry now names a different signer than the one this app was installed with.
    /// Updates are blocked until the user confirms in the window.
    case signerChanged
    /// The manifest could not be fetched or is invalid.
    case unavailable(String)
}

public enum AppActivity: Sendable, Equatable {
    /// Fraction 0...1.
    case downloading(Double)
    case verifying
    case installing
    case uninstalling
}

public struct HubFailure: Sendable, Equatable, Codable {
    public var message: String
    /// macOS refused the file operation. Show a link to Privacy & Security instead of retrying.
    public var isPermissionProblem: Bool
    public var date: Date

    public init(message: String, isPermissionProblem: Bool = false, date: Date = Date()) {
        self.message = message; self.isPermissionProblem = isPermissionProblem; self.date = date
    }
}

public struct InstallOptions: Sendable {
    /// When the existing copy sits outside /Applications, move that old copy to the Trash after installing.
    public var removeOldCopy: Bool
    public init(removeOldCopy: Bool = true) { self.removeOldCopy = removeOldCopy }
}

public struct InstallOutcome: Sendable, Equatable {
    public var id: String
    public var name: String
    public var version: String
    public var path: URL
    /// Hub replaced its own bundle. The window should relaunch to run the new version.
    public var replacedSelf: Bool
    /// The app's privacy grants were reset because the signer changed; it will ask again once.
    public var resetPermissions: Bool
}

// MARK: - Errors

public enum HubError: Error, LocalizedError, Sendable, Equatable {
    case network(String)
    case invalidRegistry(String)
    case invalidManifest(String)
    case unsupported(String)
    case noArtifact
    case hashMismatch
    case sizeMismatch
    case unpackFailed(String)
    case signatureInvalid(String)
    case wrongBundle(String)
    case versionMismatch(expected: String, found: String)
    case signerChanged
    case permissionDenied(String)
    case fileOperation(String)
    case busy
    case notFound(String)
    case notInstalled

    public var errorDescription: String? {
        switch self {
        case .network(let m): return "Network problem: \(m)"
        case .invalidRegistry(let m): return "The registry is not valid: \(m)"
        case .invalidManifest(let m): return "The manifest is not valid: \(m)"
        case .unsupported(let m): return m
        case .noArtifact: return "No download fits this Mac."
        case .hashMismatch: return "The download does not match the manifest's SHA-256."
        case .sizeMismatch: return "The download does not match the manifest's size."
        case .unpackFailed(let m): return "Could not unpack the download: \(m)"
        case .signatureInvalid(let m): return "The code signature was rejected: \(m)"
        case .wrongBundle(let m): return "The download holds the wrong app: \(m)"
        case .versionMismatch(let e, let f): return "The app is version \(f), the manifest says \(e)."
        case .signerChanged: return "The registry names a new signer for this app. Confirm it in Hub first."
        case .permissionDenied(let m): return "macOS did not allow Hub to change the app: \(m)"
        case .fileOperation(let m): return m
        case .busy: return "Another Hub is installing right now. Try again in a moment."
        case .notFound(let id): return "No app with id \(id)."
        case .notInstalled: return "The app is not installed."
        }
    }

    public var isPermissionProblem: Bool {
        if case .permissionDenied = self { return true }
        return false
    }
}
