import Foundation
import Testing
@testable import HubCore

/// Serves alpha with the shared alpha signer: registry + manifest for `build`.
func serveAlpha(_ hub: TestHub, _ build: AppBuild, data: [String]? = nil) throws {
    try hub.serve([hub.manifest(for: build, data: data)], signer: try Fx.alphaSigner)
}

/// Serves a manifest for alpha (registry unchanged otherwise).
func serveAlpha(_ hub: TestHub, manifest: Manifest) throws {
    try hub.serve([manifest], signer: try Fx.alphaSigner)
}

/// A fresh engine with alpha 1.0 installed through it.
func engineWithAlpha1(_ hub: TestHub, data: [String]? = nil) async throws -> LiveHubEngine {
    try serveAlpha(hub, try Fx.alpha1, data: data)
    let engine = hub.makeEngine()
    await engine.refresh()
    try await engine.install(Fx.alphaID)
    #expect(hub.installedVersion("Alpha.app") == "1.0")
    hub.system.resetCalls()
    return engine
}

private func rank(_ activity: AppActivity) -> Int {
    switch activity {
    case .downloading: return 0
    case .verifying: return 1
    case .installing: return 2
    case .uninstalling: return 3
    }
}

extension SignedApps {
@Suite("Engine: refresh, install, update")
struct EngineInstallTests {
    @Test("refresh lists the registry's apps as not installed, with manifest details")
    func refreshLists() async throws {
        try await withHub { hub in
            let alpha = try Fx.alpha1
            var betaManifest = hub.manifest(for: try Fx.beta("1.0"))
            betaManifest.homepage = "http://insecure.example.com"
            betaManifest.icon = "https://example.com/beta.png"
            betaManifest.permissions = nil
            betaManifest.released = "not a date"
            try hub.writeRegistry(signers: ["a": try Fx.alphaSigner, "b": try Fx.betaSigner],
                                  apps: [(Fx.alphaID, "a"), (Fx.betaID, "b")])
            try hub.writeManifest(hub.manifest(for: alpha, data: ["~/.config/alpha"]))
            try hub.writeManifest(betaManifest)

            let engine = hub.makeEngine()
            #expect(await engine.snapshot().apps.isEmpty)
            await engine.refresh()
            let snapshot = await engine.snapshot()

            #expect(snapshot.registries == [RegistryInfo(url: hub.registryURL, name: "Test Registry")])
            #expect(snapshot.apps.map(\.id) == [Fx.alphaID, Fx.betaID])
            #expect(snapshot.isChecking == false)
            #expect(snapshot.lastCheck != nil)
            #expect(snapshot.updateCount == 0)

            let a = snapshot.apps[0]
            #expect(a.status == .notInstalled)
            #expect(a.name == "Alpha")
            #expect(a.summary == "Alpha does things")
            #expect(a.kind == Manifest.kindMacApp)
            #expect(a.latestVersion == "1.0")
            #expect(a.permissions == [Permission(type: "microphone", reason: "Listens")])
            #expect(a.dataPaths == ["~/.config/alpha"])
            #expect(a.homepage == URL(string: "https://example.com/com.hubtest.alpha"))
            #expect(a.registry == hub.registryURL)
            #expect(a.notes == "First line\nSecond line")
            #expect(a.released == ISO8601DateFormatter().date(from: "2026-12-05T10:42:17Z"))
            #expect(a.installed == nil)
            #expect(a.activity == nil)
            #expect(a.autoUpdate)
            #expect(a.lastError == nil)
            #expect(!a.isSelf)

            let b = snapshot.apps[1]
            #expect(b.name == "Beta Tool")
            #expect(b.homepage == nil, "only https homepages are shown")
            #expect(b.iconURL == URL(string: "https://example.com/beta.png"))
            #expect(b.permissions.isEmpty)
            #expect(b.released == nil)

            #expect(hub.state.lastCheck != nil)
            #expect(hub.contents(of: hub.applications).isEmpty)
            #expect(hub.system.calls.isEmpty)
        }
    }

    @Test("first install: bundle in place, state recorded, launched, activity streamed")
    func firstInstall() async throws {
        try await withHub { hub in
            try serveAlpha(hub, try Fx.alpha1)
            let engine = hub.makeEngine()
            await engine.refresh()
            let recorder = await SnapshotRecorder.start(engine)
            defer { recorder.stop() }
            hub.system.quitDelay = 0.3 // keeps the "installing" phase visible to the stream

            let outcome = try await engine.install(Fx.alphaID)
            let destination = hub.applications.appendingPathComponent("Alpha.app")

            #expect(outcome.id == Fx.alphaID)
            #expect(outcome.name == "Alpha")
            #expect(outcome.version == "1.0")
            #expect(outcome.path.standardizedFileURL.path == destination.path)
            #expect(!outcome.replacedSelf)
            #expect(!outcome.resetPermissions)

            #expect(hub.installedVersion("Alpha.app") == "1.0")
            try CodeSignature.verify(bundle: destination, id: Fx.alphaID, signer: try Fx.alpha1.requirement)
            #expect(hub.contents(of: hub.applications) == ["Alpha.app"])

            let record = try #require(hub.state.installed[Fx.alphaID])
            #expect(record.version == "1.0")
            #expect(record.name == "Alpha")
            #expect(URL(fileURLWithPath: record.path).standardizedFileURL.path == destination.path)
            #expect(record.signer == (try Fx.alphaSigner))
            #expect(record.registry == hub.registryURL.absoluteString)
            #expect(record.summary == "Alpha does things")

            let entry = try #require(await engine.entry(Fx.alphaID))
            #expect(entry.status == .upToDate)
            #expect(entry.installed?.version == "1.0")
            #expect(entry.installed?.managed == true)
            #expect(entry.installed?.signerMatches == true)
            #expect(entry.installed?.needsMove == false)
            #expect(entry.activity == nil)
            #expect(entry.lastError == nil)

            #expect(hub.system.calls == [.quit(Fx.alphaID), .launch(destination.path)])

            // The stream delivers the work in progress and then the idle, installed state.
            let settled = await eventually {
                guard let last = recorder.snapshots.last?.apps.first(where: { $0.id == Fx.alphaID }) else { return false }
                return last.activity == nil && last.status == .upToDate
            }
            #expect(settled)
            let activities = recorder.snapshots.compactMap { $0.apps.first { $0.id == Fx.alphaID }?.activity }
            #expect(!activities.isEmpty)
            #expect(activities.contains(.installing))
            #expect(activities.map(rank) == activities.map(rank).sorted(), "activity must never step backwards: \(activities)")
            #expect(recorder.snapshots.first?.apps.first?.status == .notInstalled)

            // Downloads and staging are cleaned up.
            #expect(hub.contents(of: hub.cache.appendingPathComponent("downloads")).isEmpty)
            #expect(hub.contents(of: hub.cache.appendingPathComponent("staging")).isEmpty)
        }
    }

    @Test("update of a running app: quit, swap, relaunch")
    func updateRunning() async throws {
        try await withHub { hub in
            let engine = try await engineWithAlpha1(hub)
            try serveAlpha(hub, try Fx.alpha2)
            await engine.refresh()
            var entry = try #require(await engine.entry(Fx.alphaID))
            #expect(entry.status == .updateAvailable)
            #expect(entry.latestVersion == "2.0")
            #expect(entry.installed?.version == "1.0")
            #expect(await engine.snapshot().updateCount == 1)

            hub.system.setRunning(Fx.alphaID)
            let outcome = try await engine.install(Fx.alphaID)
            #expect(outcome.version == "2.0")
            #expect(!outcome.resetPermissions)
            #expect(hub.installedVersion("Alpha.app") == "2.0")
            let destination = hub.applications.appendingPathComponent("Alpha.app").path
            #expect(hub.system.calls == [.quit(Fx.alphaID), .launch(destination)])
            #expect(hub.state.installed[Fx.alphaID]?.version == "2.0")
            entry = try #require(await engine.entry(Fx.alphaID))
            #expect(entry.status == .upToDate)
            #expect(entry.installed?.version == "2.0")
            #expect(hub.contents(of: hub.applications) == ["Alpha.app"])
            #expect(hub.contents(of: hub.trash).isEmpty, "the old version is replaced, not trashed")
        }
    }

    @Test("update of an app that is not running does not launch it")
    func updateNotRunning() async throws {
        try await withHub { hub in
            let engine = try await engineWithAlpha1(hub)
            try serveAlpha(hub, try Fx.alpha2)
            await engine.refresh()
            try await engine.install(Fx.alphaID)
            #expect(hub.installedVersion("Alpha.app") == "2.0")
            #expect(hub.system.calls == [.quit(Fx.alphaID)])
        }
    }

    @Test("a manifest older than the installed copy is never applied")
    func neverDowngrades() async throws {
        try await withHub { hub in
            try serveAlpha(hub, try Fx.alpha2)
            let engine = hub.makeEngine()
            await engine.refresh()
            try await engine.install(Fx.alphaID)
            try serveAlpha(hub, try Fx.alpha09)
            await engine.refresh()
            let entry = try #require(await engine.entry(Fx.alphaID))
            #expect(entry.status == .upToDate)
            #expect(entry.latestVersion == "0.9")
            #expect(await engine.snapshot().updateCount == 0)
            let report = await engine.runAgentPass()
            #expect(report.updated.isEmpty)
            #expect(report.failed.isEmpty)
            #expect(hub.installedVersion("Alpha.app") == "2.0")
        }
    }

    @Test("install refuses to downgrade, but reinstalls the same version")
    func installRefusesDowngrade() async throws {
        try await withHub { hub in
            try serveAlpha(hub, try Fx.alpha2)
            let engine = hub.makeEngine()
            await engine.refresh()
            try await engine.install(Fx.alphaID)
            try serveAlpha(hub, try Fx.alpha09)
            await engine.refresh()
            hub.system.resetCalls()
            do {
                try await engine.install(Fx.alphaID)
                Issue.record("a downgrade must be refused")
            } catch let error as HubError {
                guard case .unsupported = error else { Issue.record("unexpected \(error)"); return }
            }
            #expect(hub.installedVersion("Alpha.app") == "2.0")
            #expect(hub.system.calls.isEmpty)
            #expect(hub.state.installed[Fx.alphaID]?.version == "2.0")

            try serveAlpha(hub, try Fx.alpha2)
            await engine.refresh()
            let again = try await engine.install(Fx.alphaID)
            #expect(again.version == "2.0")
            #expect(hub.installedVersion("Alpha.app") == "2.0")
        }
    }

    @Test("install of an id the catalog does not know throws notFound")
    func unknownID() async throws {
        try await withHub { hub in
            try serveAlpha(hub, try Fx.alpha1)
            let engine = hub.makeEngine()
            // Before any refresh, the catalog is empty.
            await #expect(throws: HubError.notFound(Fx.alphaID)) { try await engine.install(Fx.alphaID) }
            await engine.refresh()
            await #expect(throws: HubError.notFound("com.hubtest.nothing")) { try await engine.install("com.hubtest.nothing") }
            #expect(hub.state.failures.isEmpty)
        }
    }

    @Test("open launches the installed copy and does nothing for an app that is not installed")
    func openApp() async throws {
        try await withHub { hub in
            let engine = try await engineWithAlpha1(hub)
            await engine.open("com.hubtest.nothing")
            #expect(hub.system.calls.isEmpty)
            await engine.open(Fx.alphaID)
            #expect(hub.system.launches == [hub.applications.appendingPathComponent("Alpha.app").path])
        }
    }
}
}

// MARK: - Failures

enum BrokenUpdate: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case shaMismatch, sizeMismatch, zipWithoutBundle, extraTopLevelEntry, bundleIDMismatch, versionMismatch,
         wrongSigner, tamperedBundle, notAZip, missingDownload

    var testDescription: String { rawValue }

    func manifest(_ hub: TestHub) throws -> Manifest {
        switch self {
        case .shaMismatch:
            var m = hub.manifest(for: try Fx.alpha2)
            m.artifacts![0].sha256 = String(repeating: "0", count: 64)
            return m
        case .sizeMismatch:
            var m = hub.manifest(for: try Fx.alpha2)
            m.artifacts![0].size! += 1
            return m
        case .zipWithoutBundle: return hub.manifest(for: try Fx.alphaWrongName2, bundle: "Alpha.app")
        case .extraTopLevelEntry: return hub.manifest(for: try Fx.alphaExtraEntry2)
        case .bundleIDMismatch: return hub.manifest(for: try Fx.impostor2, id: Fx.alphaID)
        case .versionMismatch: return hub.manifest(for: try Fx.alpha2, version: "3.0")
        case .wrongSigner: return hub.manifest(for: try Fx.alphaForeign2)
        case .tamperedBundle: return hub.manifest(for: try Fx.alphaTampered2)
        case .notAZip: return hub.manifest(for: try Fx.alphaNotAZip2)
        case .missingDownload:
            var m = hub.manifest(for: try Fx.alpha2)
            m.artifacts![0].url = hub.served.appendingPathComponent("missing.zip").absoluteString
            return m
        }
    }

    func matches(_ error: HubError) -> Bool {
        switch (self, error) {
        case (.shaMismatch, .hashMismatch), (.sizeMismatch, .sizeMismatch), (.zipWithoutBundle, .wrongBundle),
             (.extraTopLevelEntry, .wrongBundle), (.wrongSigner, .signatureInvalid), (.tamperedBundle, .signatureInvalid),
             (.notAZip, .unpackFailed), (.missingDownload, .network):
            return true
        case (.bundleIDMismatch, .wrongBundle(let m)): return m.contains("com.hubtest.impostor")
        case (.versionMismatch, .versionMismatch(let expected, let found)): return expected == "3.0" && found == "2.0"
        default: return false
        }
    }
}

extension SignedApps {
@Suite("Engine: failed updates")
struct EngineFailureTests {
    @Test("a failed update keeps the installed version and records the error", arguments: BrokenUpdate.allCases)
    func failedUpdate(_ broken: BrokenUpdate) async throws {
        try await withHub { hub in
            let engine = try await engineWithAlpha1(hub)
            hub.system.setRunning(Fx.alphaID)
            try serveAlpha(hub, manifest: try broken.manifest(hub))
            await engine.refresh()
            #expect(await engine.entry(Fx.alphaID)?.status == .updateAvailable)

            var thrown: HubError?
            do {
                try await engine.install(Fx.alphaID)
                Issue.record("install should have failed")
            } catch let error as HubError {
                thrown = error
            }
            let error = try #require(thrown)
            #expect(broken.matches(error), "unexpected error \(error)")

            // The old copy is untouched and still valid.
            #expect(hub.installedVersion("Alpha.app") == "1.0")
            try CodeSignature.verify(bundle: hub.applications.appendingPathComponent("Alpha.app"), id: Fx.alphaID,
                                     signer: try Fx.alpha1.requirement)
            #expect(hub.contents(of: hub.applications) == ["Alpha.app"])
            // The running app was never quit: every check happens before that.
            #expect(hub.system.calls.isEmpty, "\(hub.system.calls)")

            let entry = try #require(await engine.entry(Fx.alphaID))
            #expect(entry.status == .updateAvailable)
            #expect(entry.installed?.version == "1.0")
            #expect(entry.activity == nil)
            #expect(entry.lastError?.message == error.localizedDescription)
            #expect(entry.lastError?.isPermissionProblem == false)

            let state = hub.state
            #expect(state.failures[Fx.alphaID]?.count == 1)
            #expect(state.installed[Fx.alphaID]?.version == "1.0")

            #expect(hub.contents(of: hub.cache.appendingPathComponent("downloads")).isEmpty)
            #expect(hub.contents(of: hub.cache.appendingPathComponent("staging")).isEmpty)
        }
    }

    @Test("failures count up and the next successful install clears them")
    func failureCountAndRecovery() async throws {
        try await withHub { hub in
            let engine = try await engineWithAlpha1(hub)
            try serveAlpha(hub, manifest: try BrokenUpdate.shaMismatch.manifest(hub))
            await engine.refresh()
            await #expect(throws: HubError.hashMismatch) { try await engine.install(Fx.alphaID) }
            await #expect(throws: HubError.hashMismatch) { try await engine.install(Fx.alphaID) }
            #expect(hub.state.failures[Fx.alphaID]?.count == 2)
            #expect(await engine.entry(Fx.alphaID)?.lastError != nil)

            // A new engine (as after a relaunch) still shows the error.
            let relaunched = hub.makeEngine()
            await relaunched.refresh()
            #expect(await relaunched.entry(Fx.alphaID)?.lastError?.message == HubError.hashMismatch.localizedDescription)

            try serveAlpha(hub, try Fx.alpha2)
            await engine.refresh()
            try await engine.install(Fx.alphaID)
            #expect(hub.installedVersion("Alpha.app") == "2.0")
            #expect(await engine.entry(Fx.alphaID)?.lastError == nil)
            #expect(hub.state.failures.isEmpty)
        }
    }

    @Test("a failed first install leaves nothing behind")
    func failedFirstInstall() async throws {
        try await withHub { hub in
            try serveAlpha(hub, manifest: try BrokenUpdate.tamperedBundle.manifest(hub))
            let engine = hub.makeEngine()
            await engine.refresh()
            await #expect(throws: HubError.self) { try await engine.install(Fx.alphaID) }
            #expect(hub.contents(of: hub.applications).isEmpty)
            #expect(hub.state.installed.isEmpty)
            #expect(hub.state.failures[Fx.alphaID]?.count == 1)
            let entry = try #require(await engine.entry(Fx.alphaID))
            #expect(entry.status == .notInstalled)
            #expect(entry.lastError != nil)
            #expect(hub.system.calls.isEmpty)
        }
    }

    @Test("a zip whose symlink points outside the staging folder cannot write there")
    func symlinkEscape() async throws {
        try await withHub { hub in
            let engine = try await engineWithAlpha1(hub)
            let escape = hub.root.appendingPathComponent("escape", isDirectory: true)
            try FileManager.default.createDirectory(at: escape, withIntermediateDirectories: true)
            // Alpha.app/Contents/link -> <escape>, then Alpha.app/Contents/link/evil.txt.
            let work = hub.root.appendingPathComponent("evil", isDirectory: true)
            let contents = work.appendingPathComponent("Alpha.app/Contents", isDirectory: true)
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let zip = hub.served.appendingPathComponent("evil.zip")
            try FileManager.default.createSymbolicLink(atPath: contents.appendingPathComponent("link").path,
                                                       withDestinationPath: escape.path)
            try runTool("/bin/sh", ["-c", "cd \"$1\" && /usr/bin/zip -q -y \"$2\" Alpha.app/Contents/link", "sh", work.path, zip.path])
            try FileManager.default.removeItem(at: contents.appendingPathComponent("link"))
            try FileManager.default.createDirectory(at: contents.appendingPathComponent("link"), withIntermediateDirectories: true)
            try Data("pwned".utf8).write(to: contents.appendingPathComponent("link/evil.txt"))
            try runTool("/bin/sh", ["-c", "cd \"$1\" && /usr/bin/zip -q \"$2\" Alpha.app/Contents/link/evil.txt", "sh", work.path, zip.path])

            var m = hub.manifest(for: try Fx.alpha2)
            let data = try Data(contentsOf: zip)
            m.artifacts = [.init(url: zip.absoluteString, sha256: sha256Hex(data), size: Int64(data.count), format: "zip", arch: nil)]
            try serveAlpha(hub, manifest: m)
            await engine.refresh()
            await #expect(throws: HubError.self) { try await engine.install(Fx.alphaID) }
            #expect(hub.contents(of: escape).isEmpty)
            #expect(hub.installedVersion("Alpha.app") == "1.0")
        }
    }
}
}
