import Foundation

/// The real engine: reads registries and manifests, reconciles them with what is on disk,
/// and installs, updates and uninstalls apps.
public actor LiveHubEngine: HubEngine {
    /// One app as a registry lists it, with the outcome of fetching its manifest.
    struct CatalogItem: Sendable {
        var id: String
        var registry: URL
        /// The signer's code requirement, nil when the registry entry itself is broken.
        var signer: String?
        var check: ManifestCheck
    }

    public let env: HubEnvironment
    private let store: StateStore
    private let fetcher: Fetcher
    private let installer: MacAppInstaller
    private let log: HubLog
    private let installLockURL: URL
    private let statusStore: StatusReportStore

    private var state: HubState
    private var registries: [RegistryInfo] = []
    private var catalog: [CatalogItem] = []
    private var probes: [String: InstalledInfo] = [:]
    private var reports: [String: StatusReport] = [:]
    private var statusWatcher: DirectoryWatcher?
    private var activities: [String: AppActivity] = [:]
    private var isChecking = false
    private var hasLoaded = false
    private var continuations: [UUID: AsyncStream<HubSnapshot>.Continuation] = [:]
    private var lastPublished: HubSnapshot?
    // One install or uninstall at a time inside this process.
    private var working = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(env: HubEnvironment = .live()) {
        self.env = env
        store = StateStore(directory: env.supportDir)
        fetcher = Fetcher(cacheDir: env.cacheDir)
        log = HubLog(directory: env.logDir)
        installer = MacAppInstaller(env: env, fetcher: fetcher, log: log)
        installLockURL = env.supportDir.appendingPathComponent("install.lock")
        statusStore = StatusReportStore(directory: env.statusDir)
        state = store.load()
    }

    public nonisolated var logger: HubLog { log }

    // MARK: - HubEngine

    public func snapshots() -> AsyncStream<HubSnapshot> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: HubSnapshot.self, bufferingPolicy: .bufferingNewest(1))
        continuations[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.removeContinuation(id) } }
        // Someone is watching, so pick up reports the moment an app writes them.
        if statusWatcher == nil {
            statusWatcher = DirectoryWatcher(env.statusDir) { [weak self] in Task { await self?.reloadReports() } }
            loadReports()
        }
        continuation.yield(snapshot())
        return stream
    }

    public func refresh() async {
        guard !isChecking else { return }
        isChecking = true
        publish()
        state = store.load()

        let urls = registryURLs()
        var infos: [RegistryInfo] = []
        var entries: [(registry: URL, app: RegistryApp, signer: String?, problem: String?)] = []
        var seen = Set<String>()
        let loaded = await withTaskGroup(of: (Int, Result<Registry, Error>).self) { group -> [Result<Registry, Error>] in
            for (index, url) in urls.enumerated() {
                group.addTask { [fetcher] in
                    do { return (index, .success(try await fetcher.fetch(url, parse: Self.parseRegistry))) }
                    catch { return (index, .failure(error)) }
                }
            }
            var results = [Result<Registry, Error>?](repeating: nil, count: urls.count)
            for await (index, result) in group { results[index] = result }
            return results.map { $0! }
        }
        for (url, result) in zip(urls, loaded) {
            switch result {
            case .failure(let error):
                infos.append(RegistryInfo(url: url, name: url.host ?? url.lastPathComponent, error: error.localizedDescription))
                log.write("registry \(url.absoluteString): \(error.localizedDescription)")
            case .success(let registry):
                infos.append(RegistryInfo(url: url, name: registry.name ?? url.host ?? "Registry"))
                for app in registry.apps where CodeSignature.isValidIdentifier(app.id) && seen.insert(app.id).inserted {
                    let signer = registry.signers[app.signer]
                    var problem: String?
                    if signer == nil { problem = "The registry names no signer \"\(app.signer)\"." }
                    else if !CodeSignature.isValidRequirement(signer!) { problem = "The registry's signer \"\(app.signer)\" is not a valid code requirement." }
                    else if URL(string: app.manifest).map(Fetcher.isAllowed) != true { problem = "The manifest URL must be https." }
                    entries.append((url, app, problem == nil ? signer : nil, problem))
                }
            }
        }

        let env = self.env
        let checks = await withTaskGroup(of: (Int, ManifestCheck).self) { group -> [ManifestCheck] in
            for (index, entry) in entries.enumerated() {
                group.addTask { [fetcher] in
                    if let problem = entry.problem { return (index, .invalid(problem)) }
                    do {
                        let manifest = try await fetcher.fetch(URL(string: entry.app.manifest)!, parse: ManifestValidator.decode)
                        return (index, ManifestValidator.check(manifest, expectedID: entry.app.id, env: env))
                    } catch {
                        return (index, .invalid(error.localizedDescription))
                    }
                }
            }
            var results = [ManifestCheck?](repeating: nil, count: entries.count)
            for await (index, check) in group { results[index] = check }
            return results.map { $0! }
        }

        // If every registry failed and nothing was ever loaded, keep whatever we showed before.
        if !(entries.isEmpty && infos.allSatisfy({ $0.error != nil }) && hasLoaded) {
            catalog = zip(entries, checks).map { CatalogItem(id: $0.app.id, registry: $0.registry, signer: $0.signer, check: $1) }
        }
        registries = infos
        hasLoaded = true
        reconcile()
        state = store.update { $0.lastCheck = Date() }
        isChecking = false
        publish()
    }

    @discardableResult
    public func install(_ id: String, options: InstallOptions) async throws -> InstallOutcome {
        try await install(id, options: options, lockTimeout: 120)
    }

    /// `lockTimeout` is how long to wait for another Hub process (window or agent) that is
    /// installing right now. The agent passes 0 and simply tries again on its next run.
    @discardableResult
    public func install(_ id: String, options: InstallOptions, lockTimeout: TimeInterval) async throws -> InstallOutcome {
        await beginWork()
        defer { endWork() }
        guard let lock = await acquireInstallLock(timeout: lockTimeout) else { throw HubError.busy }
        defer { lock.unlock() }

        // The other process may have changed things while we waited.
        state = store.load()
        probe(id)
        guard let item = catalog.first(where: { $0.id == id }) else { throw HubError.notFound(id) }
        guard let signer = item.signer else { throw HubError.invalidRegistry("no usable signer for \(id)") }
        let valid: ValidManifest
        switch item.check {
        case .ok(let v): valid = v
        case .unsupported(_, let reason): throw HubError.unsupported(reason)
        case .invalid(let reason): throw HubError.invalidManifest(reason)
        }
        if let record = state.installed[id], record.signer != signer { throw HubError.signerChanged }
        let existing = probes[id]
        if let existing, let current = Version(existing.version), current > valid.version {
            throw HubError.unsupported("Version \(existing.version) is installed, which is newer than \(valid.manifest.version).")
        }

        activities[id] = .downloading(0)
        publish()
        do {
            let outcome = try await installer.install(valid, signer: signer, existing: existing, options: options) { activity in
                Task { await self.setActivity(id, activity) }
            }
            let manifest = valid.manifest
            state = store.update {
                $0.installed[id] = InstalledRecord(
                    id: id, name: manifest.name, version: manifest.version, path: outcome.path.path,
                    registry: item.registry.absoluteString, signer: signer, dataPaths: manifest.uninstall?.data,
                    summary: manifest.summary, homepage: manifest.homepage)
                $0.failures[id] = nil
            }
            activities[id] = nil
            probe(id)
            loadReports()
            publish()
            return outcome
        } catch {
            let hubError = error as? HubError ?? .fileOperation(error.localizedDescription)
            let failure = HubFailure(message: hubError.localizedDescription, isPermissionProblem: hubError.isPermissionProblem)
            state = store.update {
                $0.failures[id] = FailureRecord(count: ($0.failures[id]?.count ?? 0) + 1, failure: failure)
            }
            log.write("\(id): install failed: \(hubError.localizedDescription)")
            activities[id] = nil
            probe(id)
            publish()
            throw hubError
        }
    }

    public func uninstall(_ id: String, removeData: Bool) async throws {
        guard id != env.ownBundleID else { throw HubError.unsupported("Hub cannot uninstall itself.") }
        await beginWork()
        defer { endWork() }
        guard let lock = await acquireInstallLock(timeout: 120) else { throw HubError.busy }
        defer { lock.unlock() }

        state = store.load()
        probe(id)
        guard let installed = probes[id] else { throw HubError.notInstalled }
        // Prefer the paths recorded at install over whatever the manifest says today.
        var dataPaths = state.installed[id]?.dataPaths
        if dataPaths == nil, case .ok(let valid)? = catalog.first(where: { $0.id == id })?.check {
            dataPaths = valid.manifest.uninstall?.data
        }

        activities[id] = .uninstalling
        publish()
        defer { activities[id] = nil; probe(id); loadReports(); publish() }
        do {
            try await installer.uninstall(id: id, bundle: installed.path, dataPaths: dataPaths ?? [], removeData: removeData)
        } catch {
            log.write("\(id): uninstall failed: \(error.localizedDescription)")
            throw error
        }
        state = store.update { $0.installed[id] = nil; $0.failures[id] = nil }
    }

    public func setAutoUpdate(_ id: String, enabled: Bool) {
        state = store.update {
            $0.autoUpdateOff.removeAll { $0 == id }
            if !enabled { $0.autoUpdateOff.append(id) }
        }
        publish()
    }

    public func confirmSigner(_ id: String) {
        guard let signer = catalog.first(where: { $0.id == id })?.signer else { return }
        state = store.update { $0.installed[id]?.signer = signer }
        log.write("\(id): new signer confirmed")
        publish()
    }

    public func requestStatusReports() {
        env.system.requestStatusReports()
        reloadReports()
    }

    public func open(_ id: String) async {
        probe(id)
        guard let path = probes[id]?.path else { return }
        await env.system.launch(path)
    }

    // MARK: - Background agent

    public struct AgentReport: Sendable {
        public var updated: [InstallOutcome] = []
        /// Apps whose update failed, with the number of consecutive failures so far.
        public var failed: [(name: String, message: String, count: Int)] = []
    }

    /// One headless pass: check, then update every managed app that allows automatic updates.
    /// Never installs something new, never adopts a foreign copy, never accepts a new signer.
    public func runAgentPass() async -> AgentReport {
        var report = AgentReport()
        await refresh()
        for app in snapshot().apps {
            guard app.status == .updateAvailable, app.autoUpdate, let installed = app.installed,
                  installed.managed, installed.signerMatches, !installed.needsMove else { continue }
            do {
                report.updated.append(try await install(app.id, options: InstallOptions(), lockTimeout: 0))
            } catch HubError.busy {
                log.write("\(app.id): another Hub is installing, will retry on the next run")
            } catch {
                report.failed.append((app.name, error.localizedDescription, state.failures[app.id]?.count ?? 1))
            }
        }
        log.write("agent: \(report.updated.count) updated, \(report.failed.count) failed")
        return report
    }

    // MARK: - Snapshot

    public func snapshot() -> HubSnapshot {
        var apps: [AppEntry] = []
        let off = Set(state.autoUpdateOff)
        for item in catalog {
            let installed = probes[item.id]
            let record = state.installed[item.id]
            var entry = AppEntry(id: item.id, registry: item.registry, name: record?.name ?? item.id,
                                 summary: record?.summary ?? "", homepage: record?.homepage.flatMap(URL.init(string:)),
                                 installed: installed, status: .notInstalled)
            var manifest: Manifest?
            switch item.check {
            case .ok(let valid):
                manifest = valid.manifest
                if let installed {
                    if let record, installed.managed, let signer = item.signer, record.signer != signer {
                        entry.status = .signerChanged
                    } else if let current = Version(installed.version), current >= valid.version {
                        entry.status = .upToDate
                    } else {
                        entry.status = .updateAvailable
                    }
                }
            case .unsupported(let m, let reason):
                manifest = m
                entry.status = .unsupported(reason)
            case .invalid(let reason):
                entry.status = .unavailable(reason)
            }
            if let manifest {
                entry.name = manifest.name
                entry.summary = manifest.summary ?? ""
                entry.kind = manifest.kind
                entry.homepage = manifest.homepage.flatMap(URL.init(string:)).flatMap { $0.scheme == "https" ? $0 : nil }
                entry.iconURL = manifest.icon.flatMap(URL.init(string:)).flatMap { Fetcher.isAllowed($0) ? $0 : nil }
                entry.latestVersion = manifest.version
                entry.released = manifest.released.flatMap(Self.parseDate)
                entry.notes = manifest.notes
                entry.permissions = manifest.permissions ?? []
                if let report = reports[item.id] {
                    entry.permissionStates = entry.permissions.reduce(into: [:]) {
                        $0[$1.type] = report.permissions[$1.type] ?? .unknown
                    }
                    entry.statusReported = report.reported
                }
                entry.dataPaths = record?.dataPaths ?? manifest.uninstall?.data ?? []
            }
            finish(&entry, off: off)
            apps.append(entry)
        }
        // Installed through Hub, but no longer in any registry.
        let listed = Set(catalog.map(\.id))
        for record in state.installed.values.sorted(by: { $0.name < $1.name }) where !listed.contains(record.id) {
            guard let installed = probes[record.id] else { continue }
            // "Delisted" only when the registries were actually read; otherwise we simply do not know.
            let known = !registries.isEmpty && registries.allSatisfy { $0.error == nil }
            var entry = AppEntry(id: record.id, registry: record.registry.flatMap(URL.init(string:)), name: record.name,
                                 summary: record.summary ?? "", homepage: record.homepage.flatMap(URL.init(string:)),
                                 dataPaths: record.dataPaths ?? [], installed: installed,
                                 status: known ? .delisted : .unavailable("The registry could not be read."))
            finish(&entry, off: off)
            apps.append(entry)
        }
        return HubSnapshot(apps: apps, registries: registries, lastCheck: state.lastCheck, isChecking: isChecking)
    }

    private func finish(_ entry: inout AppEntry, off: Set<String>) {
        entry.dataPaths = entry.dataPaths.filter { ManifestValidator.resolveDataPath($0, home: env.homeDir) != nil }
        entry.activity = activities[entry.id]
        entry.autoUpdate = !off.contains(entry.id)
        entry.lastError = state.failures[entry.id]?.failure
        entry.isSelf = entry.id == env.ownBundleID
    }

    // MARK: - Reconciling with the disk

    /// Looks at what is really installed, adopts copies that already carry the registry's
    /// signature, and forgets records whose app is gone.
    private func reconcile() {
        let ids = Set(catalog.map(\.id)).union(state.installed.keys)
        ids.forEach(probe)
        loadReports()
        var adopted: [InstalledRecord] = []
        for item in catalog {
            guard let installed = probes[item.id], !installed.managed, installed.signerMatches, !installed.needsMove,
                  let signer = item.signer, case .ok(let valid) = item.check else { continue }
            adopted.append(InstalledRecord(
                id: item.id, name: valid.manifest.name, version: installed.version, path: installed.path.path,
                registry: item.registry.absoluteString, signer: signer, dataPaths: valid.manifest.uninstall?.data,
                summary: valid.manifest.summary, homepage: valid.manifest.homepage))
        }
        // A bundle is briefly absent while another Hub process swaps it; only then is the lock held.
        var gone: [String] = []
        if let lock = FileLock.acquire(installLockURL, timeout: 0) {
            gone = state.installed.keys.filter { probes[$0] == nil }
            lock.unlock()
        }
        if !adopted.isEmpty || !gone.isEmpty {
            var fresh: [InstalledRecord] = []
            state = store.update { state in
                // The window and the agent may both get here; only the first one adopts.
                fresh = adopted.filter { state.installed[$0.id] == nil }
                fresh.forEach { state.installed[$0.id] = $0 }
                gone.forEach { state.installed[$0] = nil; state.failures[$0] = nil }
            }
            fresh.forEach { log.write("\($0.id): adopted existing copy at \($0.path)") }
            adopted.forEach { probe($0.id) }
        }
    }

    /// Finds the app on disk: the recorded path first, then /Applications, then the other folders.
    private func probe(_ id: String) {
        let record = state.installed[id]
        let item = catalog.first { $0.id == id }
        var bundleName: String?
        if case .ok(let valid)? = item?.check { bundleName = valid.bundleName }
        var candidates: [URL] = []
        if let record { candidates.append(URL(fileURLWithPath: record.path, isDirectory: true)) }
        if let bundleName {
            candidates.append(env.applicationsDir.appendingPathComponent(bundleName, isDirectory: true))
            candidates += env.otherApplicationsDirs.map { $0.appendingPathComponent(bundleName, isDirectory: true) }
        }
        let applications = env.applicationsDir.standardizedFileURL.path
        for url in candidates {
            guard let info = BundleInfo(bundle: url), info.identifier == id else { continue }
            let managed = record.map { URL(fileURLWithPath: $0.path).standardizedFileURL == url.standardizedFileURL } ?? false
            let signer = item?.signer ?? record?.signer
            probes[id] = InstalledInfo(
                version: info.version, path: url, managed: managed,
                signerMatches: signer.map { CodeSignature.satisfies(bundle: url, id: id, signer: $0) } ?? true,
                needsMove: url.deletingLastPathComponent().standardizedFileURL.path != applications)
            return
        }
        probes[id] = nil
    }

    /// Reads the reports of the apps that are installed. A report without its app says nothing.
    private func loadReports() {
        reports = probes.keys.reduce(into: [:]) { $0[$1] = statusStore.load($1) }
    }

    private func reloadReports() {
        loadReports()
        publish()
    }

    // MARK: - Plumbing

    private func registryURLs() -> [URL] {
        let stored = state.registries.compactMap(URL.init(string:)).filter(Fetcher.isAllowed)
        return stored.isEmpty ? env.defaultRegistries : stored
    }

    static func parseRegistry(_ data: Data) throws -> Registry {
        let registry: Registry
        do { registry = try JSONDecoder().decode(Registry.self, from: data) } catch {
            throw HubError.invalidRegistry(ManifestValidator.describe(error))
        }
        guard registry.schema == Registry.schemaPrefix || registry.schema.hasPrefix(Registry.schemaPrefix + ".") else {
            throw HubError.invalidRegistry("needs a newer Hub (registry format \(registry.schema))")
        }
        return registry
    }

    static func parseDate(_ string: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: string)
    }

    private func setActivity(_ id: String, _ activity: AppActivity) {
        // Progress callbacks arrive asynchronously; ignore any that land after the work ended,
        // and never step backwards from installing to downloading.
        guard let current = activities[id], current != activity else { return }
        if case .downloading = activity, case .downloading = current {} else if case .downloading = activity { return }
        if case .verifying = activity, current == .installing { return }
        activities[id] = activity
        publish()
    }

    private func publish() {
        let snapshot = snapshot()
        guard snapshot != lastPublished else { return }
        lastPublished = snapshot
        continuations.values.forEach { $0.yield(snapshot) }
    }

    private func removeContinuation(_ id: UUID) { continuations[id] = nil }

    private func beginWork() async {
        if working {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            working = true
        }
    }

    private func endWork() {
        if waiters.isEmpty { working = false } else { waiters.removeFirst().resume() }
    }

    private func acquireInstallLock(timeout: TimeInterval) async -> FileLock? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let lock = FileLock.acquire(installLockURL, timeout: 0) { return lock }
            if Date() >= deadline { return nil }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
    }
}
