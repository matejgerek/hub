import CryptoKit
import Foundation
import Testing
@testable import HubCore

// Shared helpers for the HubCore tests. Nothing here touches /Applications, ~/Library, the real
// Trash, tccutil or running apps: every test environment lives in its own temporary folder and
// talks to the system through `MockSystem`.

struct TestFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Every suite that validates code signatures runs inside this one, one test at a time.
/// SecStaticCodeCheckValidity waits on a dispatch group for work it schedules on GCD's global
/// queues. The tests themselves call CodeSignature.verify/satisfies from async test bodies, and
/// the engine's probe calls satisfies on its actor, both on cooperative threads; with many tests
/// in parallel every such thread can end up in that wait and the process hangs. Run in parallel
/// this suite hung on the first of several attempts even after the installer moved its own
/// checks off the pool, so it stays serialised.
@Suite("Signed apps", .serialized)
struct SignedApps {}

// MARK: - Temporary folders and processes

enum Temp {
    /// All test folders live below this one, so a stray path is easy to recognise.
    static let base: URL = {
        // Standardized the way Foundation does it (/private/var/... becomes /var/...), so paths
        // the engine standardizes compare equal to the ones the tests build.
        let url = FileManager.default.temporaryDirectory.standardizedFileURL
            .appendingPathComponent("HubCoreTests-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        atexit { try? FileManager.default.removeItem(at: Temp.base) }
        return url
    }()

    /// A new, empty folder below `base`.
    static func makeDir(_ label: String) -> URL {
        let dir = base.appendingPathComponent("\(label)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

/// Runs a tool with arguments (no shell). Throws when it exits non-zero.
@discardableResult
func runTool(_ tool: String, _ arguments: [String]) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    process.standardInput = FileHandle.nullDevice
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let output = String(decoding: data, as: UTF8.self)
    guard process.terminationStatus == 0 else {
        throw TestFailure("\(tool) \(arguments.joined(separator: " ")) failed (\(process.terminationStatus)): \(output)")
    }
    return output
}

func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func fileExists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

/// Polls `condition` until it holds or `timeout` passes.
func eventually(timeout: TimeInterval = 5, _ condition: () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return await condition()
}

// MARK: - System actions

/// Records every side effect the engine asks for. `trash` moves the item into a private folder
/// inside the test's temporary directory, and refuses anything outside `allowedRoot`.
final class MockSystem: SystemActions, @unchecked Sendable {
    enum Call: Equatable, CustomStringConvertible {
        case quit(String)
        case launch(String)
        case resetPrivacy(String)
        case trash(String)
        case requestStatusReports

        var description: String {
            switch self {
            case .quit(let id): return "quit(\(id))"
            case .launch(let path): return "launch(\(path))"
            case .resetPrivacy(let id): return "resetPrivacy(\(id))"
            case .trash(let path): return "trash(\(path))"
            case .requestStatusReports: return "requestStatusReports"
            }
        }
    }

    let trashDir: URL
    let allowedRoot: URL
    private let lock = NSLock()
    private var _calls: [Call] = []
    private var _running: Set<String> = []
    private var _quitDelay: TimeInterval = 0

    init(trashDir: URL, allowedRoot: URL) {
        self.trashDir = trashDir
        self.allowedRoot = allowedRoot
    }

    var calls: [Call] { lock.withLock { _calls } }
    var quitDelay: TimeInterval {
        get { lock.withLock { _quitDelay } }
        set { lock.withLock { _quitDelay = newValue } }
    }

    func setRunning(_ id: String, _ running: Bool = true) {
        lock.withLock { if running { _running.insert(id) } else { _running.remove(id) } }
    }

    func resetCalls() { lock.withLock { _calls = [] } }

    func quits(_ id: String) -> Int { calls.filter { $0 == .quit(id) }.count }
    func resets(_ id: String) -> Int { calls.filter { $0 == .resetPrivacy(id) }.count }
    var launches: [String] { calls.compactMap { if case .launch(let p) = $0 { return p } else { return nil } } }
    var trashed: [String] { calls.compactMap { if case .trash(let p) = $0 { return p } else { return nil } } }

    /// The most quit calls that were in progress at the same time.
    var maxConcurrentQuits: Int { lock.withLock { _maxInFlight } }
    private var _inFlight = 0
    private var _maxInFlight = 0

    func quit(bundleID: String, timeout: TimeInterval) async -> Bool {
        let (wasRunning, delay) = lock.withLock { () -> (Bool, TimeInterval) in
            _calls.append(.quit(bundleID))
            _inFlight += 1
            _maxInFlight = max(_maxInFlight, _inFlight)
            return (_running.remove(bundleID) != nil, _quitDelay)
        }
        if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        lock.withLock { _inFlight -= 1 }
        return wasRunning
    }

    func launch(_ app: URL) async {
        lock.withLock { _calls.append(.launch(app.standardizedFileURL.path)) }
    }

    func resetPrivacy(bundleID: String) {
        lock.withLock { _calls.append(.resetPrivacy(bundleID)) }
    }

    func requestStatusReports() {
        lock.withLock { _calls.append(.requestStatusReports) }
    }

    func trash(_ url: URL) throws {
        let path = url.standardizedFileURL.path
        lock.withLock { _calls.append(.trash(path)) }
        guard path.hasPrefix(allowedRoot.standardizedFileURL.path + "/") else {
            Issue.record("The engine tried to trash \(path), outside the test folder")
            throw TestFailure("refusing to trash \(path)")
        }
        let slot = trashDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: slot, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: url, to: slot.appendingPathComponent(url.lastPathComponent))
    }
}

// MARK: - Test environment

/// A complete Hub environment inside one temporary folder, with a file: registry.
final class TestHub: @unchecked Sendable {
    static let ownID = "com.hubtest.hub"

    let root: URL
    let applications: URL
    let otherApplications: URL
    let home: URL
    let support: URL
    let cache: URL
    let logs: URL
    let trash: URL
    let served: URL
    let system: MockSystem
    var env: HubEnvironment

    var registryURL: URL { served.appendingPathComponent("registry.json") }

    init(ownBundleID: String? = TestHub.ownID, osVersion: String = "26.0", arch: String = "arm64") {
        root = Temp.makeDir("hub")
        applications = root.appendingPathComponent("Applications", isDirectory: true)
        otherApplications = root.appendingPathComponent("home/Applications", isDirectory: true)
        home = root.appendingPathComponent("home", isDirectory: true)
        support = root.appendingPathComponent("home/Library/Application Support/Hub", isDirectory: true)
        cache = root.appendingPathComponent("home/Library/Caches/Hub", isDirectory: true)
        logs = root.appendingPathComponent("home/Library/Logs/Hub", isDirectory: true)
        trash = root.appendingPathComponent("Trash", isDirectory: true)
        served = root.appendingPathComponent("served", isDirectory: true)
        for dir in [applications, otherApplications, home, trash, served] {
            try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        system = MockSystem(trashDir: trash, allowedRoot: root)
        env = HubEnvironment(
            applicationsDir: applications, otherApplicationsDirs: [otherApplications], homeDir: home,
            supportDir: support, cacheDir: cache, logDir: logs,
            defaultRegistries: [served.appendingPathComponent("registry.json")],
            ownBundleID: ownBundleID, arch: arch, osVersion: Version(osVersion)!, system: system)
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func makeEngine() -> LiveHubEngine { LiveHubEngine(env: env) }

    var store: StateStore { StateStore(directory: support) }
    var statusStore: StatusReportStore { StatusReportStore(directory: env.statusDir) }
    var state: HubState { store.load() }

    // MARK: Serving registries and manifests

    func manifestURL(_ id: String) -> URL { served.appendingPathComponent("manifests/\(id).json") }

    @discardableResult
    func writeManifest(_ manifest: Manifest) throws -> URL {
        let url = manifestURL(manifest.id)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: url, options: .atomic)
        return url
    }

    func writeManifestJSON(_ json: String, id: String) throws {
        let url = manifestURL(id)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(json.utf8).write(to: url, options: .atomic)
    }

    func removeManifest(_ id: String) { try? FileManager.default.removeItem(at: manifestURL(id)) }

    func writeRegistry(_ registry: Registry, to url: URL? = nil) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(registry).write(to: url ?? registryURL, options: .atomic)
    }

    /// A registry listing `apps` (id, signer name), each pointing at `manifestURL(id)`.
    func writeRegistry(name: String? = "Test Registry", signers: [String: String],
                       apps: [(id: String, signer: String)], to url: URL? = nil) throws {
        try writeRegistry(Registry(name: name, signers: signers, apps: apps.map {
            RegistryApp(id: $0.id, manifest: manifestURL($0.id).absoluteString, signer: $0.signer)
        }), to: url)
    }

    func writeRegistryJSON(_ json: String) throws {
        try Data(json.utf8).write(to: registryURL, options: .atomic)
    }

    /// The manifest the release pipeline would publish for `build`.
    func manifest(for build: AppBuild, id: String? = nil, name: String? = nil, version: String? = nil,
                  bundle: String? = nil, data: [String]? = nil) -> Manifest {
        Manifest(
            id: id ?? build.id, name: name ?? build.displayName, summary: "\(build.displayName) does things",
            homepage: "https://example.com/\(build.id)", version: version ?? build.version,
            requires: .init(macos: "26.0", arch: ["arm64"]), install: .init(bundle: bundle ?? build.bundleName),
            permissions: [Permission(type: "microphone", reason: "Listens")],
            uninstall: data.map { Manifest.UninstallSpec(data: $0) },
            released: "2026-12-05T10:42:17Z", notes: "First line\nSecond line",
            artifacts: [Manifest.Artifact(url: build.zip.absoluteString, sha256: build.sha256, size: build.size,
                                          format: "zip", arch: ["arm64"])])
    }

    /// Registry with one signer "dev" and the given apps, plus their manifests.
    func serve(_ manifests: [Manifest], signer: String, registryName: String? = "Test Registry") throws {
        try writeRegistry(name: registryName, signers: ["dev": signer], apps: manifests.map { ($0.id, "dev") })
        for manifest in manifests { try writeManifest(manifest) }
    }

    // MARK: Placing existing copies

    /// Copies a fixture bundle into `dir` (signature intact), as if the user had put it there.
    @discardableResult
    func place(_ build: AppBuild, in dir: URL) throws -> URL {
        let target = dir.appendingPathComponent(build.bundleName, isDirectory: true)
        try runTool("/usr/bin/ditto", [build.app.path, target.path])
        return target
    }

    func installedVersion(_ bundleName: String, in dir: URL? = nil) -> String? {
        BundleInfo(bundle: (dir ?? applications).appendingPathComponent(bundleName, isDirectory: true))?.version
    }

    func contents(of dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0 != ".DS_Store" }.sorted()
    }
}

/// Runs `body` with a fresh environment and always removes it afterwards.
func withHub<T>(ownBundleID: String? = TestHub.ownID, _ body: (TestHub) async throws -> T) async throws -> T {
    let hub = TestHub(ownBundleID: ownBundleID)
    defer { hub.cleanup() }
    return try await body(hub)
}

extension LiveHubEngine {
    func entry(_ id: String) -> AppEntry? { snapshot().apps.first { $0.id == id } }
}

/// Collects every snapshot the engine publishes.
final class SnapshotRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _snapshots: [HubSnapshot] = []
    private var task: Task<Void, Never>?

    var snapshots: [HubSnapshot] { lock.withLock { _snapshots } }

    static func start(_ engine: LiveHubEngine) async -> SnapshotRecorder {
        let recorder = SnapshotRecorder()
        let stream = await engine.snapshots()
        recorder.task = Task { for await snapshot in stream { recorder.lock.withLock { recorder._snapshots.append(snapshot) } } }
        return recorder
    }

    func stop() { task?.cancel() }
}

// MARK: - Fixture apps

/// A signed app bundle and the zip the release pipeline would publish for it.
struct AppBuild: Sendable {
    var id: String
    var displayName: String
    var bundleName: String
    var version: String
    /// The signed bundle. Shared between tests: never modify it, copy it with `TestHub.place`.
    var app: URL
    var zip: URL
    var sha256: String
    var size: Int64
    var cdhash: String
    var requirement: String { "cdhash H\"\(cdhash)\"" }
}

enum ZipLayout: String, Sendable {
    /// `ditto -c -k --keepParent X.app X.zip`, as the release workflow does.
    case standard
    /// The bundle plus a README.txt next to it at the top level.
    case extraTopLevelEntry
    /// Not a zip at all.
    case notAZip
}

/// Builds and caches signed fixture apps. Bundles are ad hoc signed (no certificate needed),
/// so the "signer" requirements are lists of cdhashes.
final class Fixtures: @unchecked Sendable {
    static let shared = Fixtures()
    // Recursive: a tampered build first builds (or fetches) its untampered original.
    private let lock = NSRecursiveLock()
    private var cache: [String: AppBuild] = [:]
    private lazy var dir: URL = Temp.makeDir("fixtures")
    private lazy var stubExecutable: URL = makeStubExecutable()

    struct Spec: Hashable {
        var id: String
        var bundleName: String
        var version: String
        /// Changes a resource so the bundle gets a different cdhash ("another signer").
        var variant: String = ""
        /// CFBundleIdentifier, when it should differ from the signing identifier.
        var plistID: String?
        /// Modify a sealed file after signing.
        var tamper = false
        var layout: ZipLayout = .standard
    }

    func build(_ spec: Spec) throws -> AppBuild {
        lock.lock()
        defer { lock.unlock() }
        let key = "\(spec)"
        if let cached = cache[key] { return cached }
        let built = try make(spec)
        cache[key] = built
        return built
    }

    private func make(_ spec: Spec) throws -> AppBuild {
        let fm = FileManager.default
        let folder = dir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let app = folder.appendingPathComponent(spec.bundleName, isDirectory: true)
        let displayName = String(spec.bundleName.dropLast(4))
        let cdhash: String
        if spec.tamper {
            // Same signature as the untampered build, then one sealed file changes.
            var clean = spec
            clean.tamper = false
            clean.layout = .standard
            let original = try build(clean)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try runTool("/usr/bin/ditto", [original.app.path, app.path])
            let payload = app.appendingPathComponent("Contents/Resources/payload.txt")
            let handle = try FileHandle(forWritingTo: payload)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("tampered\n".utf8))
            try handle.close()
            cdhash = original.cdhash
        } else {
            let exeName = displayName.replacingOccurrences(of: " ", with: "")
            try fm.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
            try fm.createDirectory(at: app.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
            try fm.copyItem(at: stubExecutable, to: app.appendingPathComponent("Contents/MacOS/\(exeName)"))
            try Data("\(spec.id) \(spec.version) \(spec.variant)\n".utf8)
                .write(to: app.appendingPathComponent("Contents/Resources/payload.txt"))
            let plist: [String: Any] = [
                "CFBundleIdentifier": spec.plistID ?? spec.id,
                "CFBundleShortVersionString": spec.version,
                "CFBundleVersion": spec.version,
                "CFBundleExecutable": exeName,
                "CFBundleName": displayName,
                "CFBundlePackageType": "APPL",
                "LSMinimumSystemVersion": "13.0",
            ]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                .write(to: app.appendingPathComponent("Contents/Info.plist"))
            try runTool("/usr/bin/codesign", ["--force", "--sign", "-", "--identifier", spec.plistID ?? spec.id, app.path])
            cdhash = try Self.cdhash(of: app)
        }

        let zip = folder.appendingPathComponent(displayName.replacingOccurrences(of: " ", with: "-") + ".zip")
        switch spec.layout {
        case .standard:
            try runTool("/usr/bin/ditto", ["-c", "-k", "--keepParent", app.path, zip.path])
        case .extraTopLevelEntry:
            let stage = folder.appendingPathComponent("stage", isDirectory: true)
            try fm.createDirectory(at: stage, withIntermediateDirectories: true)
            try runTool("/usr/bin/ditto", [app.path, stage.appendingPathComponent(spec.bundleName).path])
            try Data("hello\n".utf8).write(to: stage.appendingPathComponent("README.txt"))
            try runTool("/usr/bin/ditto", ["-c", "-k", stage.path, zip.path])
        case .notAZip:
            try Data("this is not a zip file\n".utf8).write(to: zip)
        }
        let data = try Data(contentsOf: zip)
        return AppBuild(id: spec.id, displayName: displayName, bundleName: spec.bundleName, version: spec.version,
                        app: app, zip: zip, sha256: sha256Hex(data), size: Int64(data.count), cdhash: cdhash)
    }

    static func cdhash(of app: URL) throws -> String {
        let output = try runTool("/usr/bin/codesign", ["-dvvv", app.path])
        guard let line = output.split(separator: "\n").first(where: { $0.hasPrefix("CDHash=") }) else {
            throw TestFailure("no CDHash in codesign output: \(output)")
        }
        return String(line.dropFirst("CDHash=".count))
    }

    /// A thin copy of /usr/bin/true for this Mac's architecture. A thin binary has a single
    /// cdhash, so a `cdhash H"…"` requirement holds for every architecture Hub checks.
    private func makeStubExecutable() -> URL {
        let target = dir.appendingPathComponent("stub")
        let archs = ((try? runTool("/usr/bin/lipo", ["-archs", "/usr/bin/true"])) ?? "")
            .split(whereSeparator: \.isWhitespace).map(String.init)
        #if arch(arm64)
        let preferred = ["arm64e", "arm64"]
        #else
        let preferred = ["x86_64"]
        #endif
        if let arch = preferred.first(where: archs.contains),
           (try? runTool("/usr/bin/lipo", ["-thin", arch, "/usr/bin/true", "-output", target.path])) != nil {
            return target
        }
        try? FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: target)
        return target
    }
}

/// The fixture apps the engine tests share.
enum Fx {
    static let alphaID = "com.hubtest.alpha"
    static let betaID = "com.hubtest.beta"
    static let hubID = TestHub.ownID

    static func alpha(_ version: String, variant: String = "", tamper: Bool = false,
                      layout: ZipLayout = .standard) throws -> AppBuild {
        try Fixtures.shared.build(.init(id: alphaID, bundleName: "Alpha.app", version: version, variant: variant,
                                        tamper: tamper, layout: layout))
    }

    static var alpha1: AppBuild { get throws { try alpha("1.0") } }
    static var alpha2: AppBuild { get throws { try alpha("2.0") } }
    static var alpha09: AppBuild { get throws { try alpha("0.9") } }
    /// Same app, signed "by someone else" (a cdhash outside `alphaSigner`).
    static var alphaForeign1: AppBuild { get throws { try alpha("1.0", variant: "foreign") } }
    static var alphaForeign2: AppBuild { get throws { try alpha("2.0", variant: "foreign") } }
    static var alphaTampered2: AppBuild { get throws { try alpha("2.0", tamper: true) } }
    static var alphaExtraEntry2: AppBuild { get throws { try alpha("2.0", layout: .extraTopLevelEntry) } }
    static var alphaNotAZip2: AppBuild { get throws { try alpha("2.0", layout: .notAZip) } }
    /// An `Other.app` with alpha's id, for a zip that lacks `Alpha.app`.
    static var alphaWrongName2: AppBuild {
        get throws { try Fixtures.shared.build(.init(id: alphaID, bundleName: "Other.app", version: "2.0")) }
    }
    /// `Alpha.app` whose bundle id is someone else's.
    static var impostor2: AppBuild {
        get throws { try Fixtures.shared.build(.init(id: "com.hubtest.impostor", bundleName: "Alpha.app", version: "2.0")) }
    }
    /// A different app that happens to be called Alpha.app.
    static var unrelatedAlpha: AppBuild {
        get throws { try Fixtures.shared.build(.init(id: "com.someoneelse.alpha", bundleName: "Alpha.app", version: "5.0")) }
    }

    /// Bundle name with a space, like "M7 Control.app".
    static func beta(_ version: String, variant: String = "") throws -> AppBuild {
        try Fixtures.shared.build(.init(id: betaID, bundleName: "Beta Tool.app", version: version, variant: variant))
    }

    static func hub(_ version: String) throws -> AppBuild {
        try Fixtures.shared.build(.init(id: hubID, bundleName: "Hub.app", version: version))
    }

    static func signer(_ builds: [AppBuild]) -> String {
        builds.map(\.requirement).joined(separator: " or ")
    }

    /// The registry's signer for alpha: accepts every "trusted" alpha build, never the foreign ones.
    static var alphaSigner: String {
        get throws { signer([try alpha1, try alpha2, try alpha09, try alphaExtraEntry2, try alphaWrongName2]) }
    }
    static var betaSigner: String { get throws { signer([try beta("1.0"), try beta("2.0")]) } }
    static var hubSigner: String { get throws { signer([try hub("1.0"), try hub("2.0")]) } }
}
