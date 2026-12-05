import Foundation
import Testing
@testable import HubCore

extension SignedApps {
@Suite("Engine: existing copies")
struct EngineAdoptionTests {
    @Test("an unmanaged copy in Applications signed by the registry's signer is adopted")
    func adoptsTrustedCopy() async throws {
        try await withHub { hub in
            try hub.place(try Fx.alpha1, in: hub.applications)
            try serveAlpha(hub, try Fx.alpha2)
            let engine = hub.makeEngine()
            await engine.refresh()

            let entry = try #require(await engine.entry(Fx.alphaID))
            #expect(entry.installed?.managed == true)
            #expect(entry.installed?.signerMatches == true)
            #expect(entry.installed?.needsMove == false)
            #expect(entry.installed?.version == "1.0")
            #expect(entry.status == .updateAvailable)
            let record = try #require(hub.state.installed[Fx.alphaID])
            #expect(record.version == "1.0")
            #expect(record.signer == (try Fx.alphaSigner))
            #expect(hub.system.calls.isEmpty)

            let outcome = try await engine.install(Fx.alphaID)
            #expect(!outcome.resetPermissions)
            #expect(hub.installedVersion("Alpha.app") == "2.0")
            #expect(hub.system.resets(Fx.alphaID) == 0)
            #expect(hub.system.launches.isEmpty, "an existing copy that was not running is not launched")
        }
    }

    @Test("a copy signed by someone else is not adopted; installing over it resets privacy once")
    func foreignCopy() async throws {
        try await withHub { hub in
            try hub.place(try Fx.alphaForeign1, in: hub.applications)
            try serveAlpha(hub, try Fx.alpha1)
            let engine = hub.makeEngine()
            await engine.refresh()

            var entry = try #require(await engine.entry(Fx.alphaID))
            #expect(entry.installed?.managed == false)
            #expect(entry.installed?.signerMatches == false)
            #expect(entry.installed?.needsMove == false)
            #expect(entry.status == .upToDate)
            #expect(hub.state.installed.isEmpty)

            let outcome = try await engine.install(Fx.alphaID)
            #expect(outcome.resetPermissions)
            #expect(hub.system.resets(Fx.alphaID) == 1)
            #expect(hub.system.calls.filter { if case .resetPrivacy = $0 { return true }; return false }.count == 1)
            let installed = hub.applications.appendingPathComponent("Alpha.app")
            try CodeSignature.verify(bundle: installed, id: Fx.alphaID, signer: try Fx.alphaSigner)
            #expect(!CodeSignature.satisfies(bundle: installed, id: Fx.alphaID, signer: try Fx.alphaForeign1.requirement))
            entry = try #require(await engine.entry(Fx.alphaID))
            #expect(entry.installed?.managed == true)
            #expect(entry.installed?.signerMatches == true)
            #expect(hub.state.installed[Fx.alphaID] != nil)

            // Reinstalling over our own copy does not reset again.
            let again = try await engine.install(Fx.alphaID)
            #expect(!again.resetPermissions)
            #expect(hub.system.resets(Fx.alphaID) == 1)
        }
    }

    @Test("a copy in another applications folder needs a move; installing trashes it when asked")
    func movesFromOtherFolder() async throws {
        try await withHub { hub in
            let old = try hub.place(try Fx.alpha1, in: hub.otherApplications)
            try serveAlpha(hub, try Fx.alpha1)
            let engine = hub.makeEngine()
            await engine.refresh()

            var entry = try #require(await engine.entry(Fx.alphaID))
            #expect(entry.installed?.needsMove == true)
            #expect(entry.installed?.managed == false)
            #expect(entry.installed?.signerMatches == true)
            #expect(entry.installed?.path.standardizedFileURL.path == old.path)
            #expect(hub.state.installed.isEmpty, "copies outside Applications are not adopted")

            try await engine.install(Fx.alphaID, options: InstallOptions(removeOldCopy: true))
            #expect(hub.installedVersion("Alpha.app") == "1.0")
            #expect(!fileExists(old))
            #expect(hub.system.trashed == [old.path])
            entry = try #require(await engine.entry(Fx.alphaID))
            #expect(entry.installed?.needsMove == false)
            #expect(entry.installed?.managed == true)
            #expect(entry.installed?.path.standardizedFileURL.path == hub.applications.appendingPathComponent("Alpha.app").path)
        }
    }

    @Test("with removeOldCopy false the other copy stays where it is")
    func keepsOtherCopy() async throws {
        try await withHub { hub in
            let old = try hub.place(try Fx.alpha1, in: hub.otherApplications)
            try serveAlpha(hub, try Fx.alpha2)
            let engine = hub.makeEngine()
            await engine.refresh()
            #expect(await engine.entry(Fx.alphaID)?.status == .updateAvailable)
            try await engine.install(Fx.alphaID, options: InstallOptions(removeOldCopy: false))
            #expect(hub.installedVersion("Alpha.app") == "2.0")
            #expect(hub.installedVersion("Alpha.app", in: hub.otherApplications) == "1.0")
            #expect(hub.system.trashed.isEmpty)
            await engine.refresh()
            let entry = try #require(await engine.entry(Fx.alphaID))
            #expect(entry.installed?.managed == true)
            #expect(entry.installed?.version == "2.0")
            #expect(entry.status == .upToDate)
            #expect(fileExists(old))
        }
    }

    @Test("bundle names with spaces are found and adopted")
    func spacesInBundleName() async throws {
        try await withHub { hub in
            try hub.place(try Fx.beta("1.0"), in: hub.applications)
            try hub.serve([hub.manifest(for: try Fx.beta("2.0"))], signer: try Fx.betaSigner)
            let engine = hub.makeEngine()
            await engine.refresh()
            #expect(await engine.entry(Fx.betaID)?.installed?.managed == true)
            try await engine.install(Fx.betaID)
            #expect(hub.installedVersion("Beta Tool.app") == "2.0")
        }
    }

    @Test("install refuses to replace an unrelated app that has the same bundle name")
    func unrelatedAppAtDestination() async throws {
        try await withHub { hub in
            let unrelated = try hub.place(try Fx.unrelatedAlpha, in: hub.applications)
            try serveAlpha(hub, try Fx.alpha1)
            let engine = hub.makeEngine()
            await engine.refresh()
            #expect(await engine.entry(Fx.alphaID)?.status == .notInstalled)
            var thrown: HubError?
            do { try await engine.install(Fx.alphaID) } catch let error as HubError { thrown = error }
            guard case .fileOperation = thrown else { Issue.record("expected fileOperation, got \(String(describing: thrown))"); return }
            #expect(BundleInfo(bundle: unrelated)?.identifier == "com.someoneelse.alpha")
            #expect(BundleInfo(bundle: unrelated)?.version == "5.0")
            try CodeSignature.verify(bundle: unrelated, id: "com.someoneelse.alpha", signer: try Fx.unrelatedAlpha.requirement)
            #expect(hub.contents(of: hub.applications) == ["Alpha.app"])
            #expect(hub.system.calls.isEmpty, "nothing quit, launched or trashed: \(hub.system.calls)")
            #expect(hub.state.installed.isEmpty)
            #expect(hub.state.failures[Fx.alphaID]?.count == 1)
            let entry = try #require(await engine.entry(Fx.alphaID))
            #expect(entry.lastError?.message == thrown?.localizedDescription)
            #expect(entry.status == .notInstalled)
            #expect(hub.contents(of: hub.cache.appendingPathComponent("staging")).isEmpty)
        }
    }

    @Test("a swap that macOS refuses keeps the old copy, does not reset privacy and relaunches the app")
    func swapRefused() async throws {
        try await withHub { hub in
            let foreign = try hub.place(try Fx.alphaForeign1, in: hub.applications)
            try serveAlpha(hub, try Fx.alpha1)
            let engine = hub.makeEngine()
            await engine.refresh()
            #expect(await engine.entry(Fx.alphaID)?.installed?.signerMatches == false)
            hub.system.setRunning(Fx.alphaID)
            // A read-only Applications folder: the old bundle cannot be moved aside.
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: hub.applications.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hub.applications.path) }
            var thrown: HubError?
            do { try await engine.install(Fx.alphaID) } catch let error as HubError { thrown = error }
            let error = try #require(thrown)
            #expect(error.isPermissionProblem, "\(error)")
            #expect(hub.system.resets(Fx.alphaID) == 0)
            #expect(hub.system.calls == [.quit(Fx.alphaID), .launch(foreign.path)])
            #expect(CodeSignature.satisfies(bundle: foreign, id: Fx.alphaID, signer: try Fx.alphaForeign1.requirement))
            let entry = try #require(await engine.entry(Fx.alphaID))
            #expect(entry.lastError?.isPermissionProblem == true)
            #expect(hub.state.failures[Fx.alphaID]?.count == 1)
        }
    }
}
}

extension SignedApps {
@Suite("Engine: signer changes")
struct EngineSignerTests {
    @Test("a new signer in the registry blocks updates until confirmed")
    func blocksUntilConfirmed() async throws {
        try await withHub { hub in
            let engine = try await engineWithAlpha1(hub)
            let newSigner = try Fx.alphaSigner + " or " + Fx.alphaForeign2.requirement
            try hub.serve([hub.manifest(for: try Fx.alphaForeign2)], signer: newSigner)
            await engine.refresh()

            var entry = try #require(await engine.entry(Fx.alphaID))
            #expect(entry.status == .signerChanged)
            #expect(entry.installed?.signerMatches == true)
            await #expect(throws: HubError.signerChanged) { try await engine.install(Fx.alphaID) }
            #expect(hub.installedVersion("Alpha.app") == "1.0")
            let report = await engine.runAgentPass()
            #expect(report.updated.isEmpty)
            #expect(report.failed.isEmpty)
            #expect(hub.installedVersion("Alpha.app") == "1.0")
            #expect(hub.system.calls.isEmpty)

            await engine.confirmSigner(Fx.alphaID)
            #expect(hub.state.installed[Fx.alphaID]?.signer == newSigner)
            entry = try #require(await engine.entry(Fx.alphaID))
            #expect(entry.status == .updateAvailable)
            let outcome = try await engine.install(Fx.alphaID)
            #expect(outcome.version == "2.0")
            #expect(!outcome.resetPermissions, "the old copy also satisfies the new signer")
            #expect(hub.installedVersion("Alpha.app") == "2.0")
        }
    }

    @Test("a rotated signer: after confirming, the update installs and privacy is reset")
    func rotation() async throws {
        try await withHub { hub in
            let engine = try await engineWithAlpha1(hub)
            try hub.serve([hub.manifest(for: try Fx.alphaForeign2)], signer: try Fx.alphaForeign2.requirement)
            await engine.refresh()
            #expect(await engine.entry(Fx.alphaID)?.status == .signerChanged)
            #expect(await engine.entry(Fx.alphaID)?.installed?.signerMatches == false)
            await engine.confirmSigner(Fx.alphaID)
            let outcome = try await engine.install(Fx.alphaID)
            #expect(outcome.resetPermissions)
            #expect(hub.system.resets(Fx.alphaID) == 1)
            try CodeSignature.verify(bundle: hub.applications.appendingPathComponent("Alpha.app"), id: Fx.alphaID,
                                     signer: try Fx.alphaForeign2.requirement)
            #expect(await engine.entry(Fx.alphaID)?.status == .upToDate)
        }
    }

    @Test("confirming does not bypass the signature check")
    func confirmedButNotSatisfied() async throws {
        try await withHub { hub in
            let engine = try await engineWithAlpha1(hub)
            // The registry now trusts only the foreign 1.0 build, but publishes the trusted 2.0.
            try hub.serve([hub.manifest(for: try Fx.alpha2)], signer: try Fx.alphaForeign1.requirement)
            await engine.refresh()
            await engine.confirmSigner(Fx.alphaID)
            do {
                try await engine.install(Fx.alphaID)
                Issue.record("install should have failed")
            } catch let error as HubError {
                guard case .signatureInvalid = error else { Issue.record("unexpected \(error)"); return }
            }
            #expect(hub.installedVersion("Alpha.app") == "1.0")
            #expect(hub.system.resets(Fx.alphaID) == 0)
        }
    }

    @Test("confirmSigner for an unknown id changes nothing")
    func confirmUnknown() async throws {
        try await withHub { hub in
            let engine = try await engineWithAlpha1(hub)
            let before = hub.state
            await engine.confirmSigner("com.hubtest.nothing")
            #expect(hub.state.installed == before.installed)
        }
    }
}
}

extension SignedApps {
@Suite("Engine: delisting, uninstall, auto-update")
struct EngineLifecycleTests {
    static let dataPaths = ["~/.config/alpha", "~/Library/Application Support/Alpha", "~/Documents", "/etc/hosts",
                            "~/../outside", "~/Library/Caches/AlphaMissing", "~"]

    private func makeData(_ hub: TestHub) throws -> (keep: [URL], remove: [URL]) {
        let fm = FileManager.default
        let config = hub.home.appendingPathComponent(".config/alpha")
        let support = hub.home.appendingPathComponent("Library/Application Support/Alpha")
        let documents = hub.home.appendingPathComponent("Documents")
        let outside = hub.root.appendingPathComponent("outside")
        for dir in [config, support, documents, outside] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        try Data("x".utf8).write(to: config.appendingPathComponent("settings.json"))
        try Data("x".utf8).write(to: documents.appendingPathComponent("keep.txt"))
        return ([documents, outside], [config, support])
    }

    @Test("an app removed from the registry shows as delisted and can still be uninstalled")
    func delisted() async throws {
        try await withHub { hub in
            let engine = try await engineWithAlpha1(hub)
            try hub.writeRegistry(signers: ["dev": try Fx.alphaSigner], apps: [])
            await engine.refresh()
            let entry = try #require(await engine.entry(Fx.alphaID))
            #expect(entry.status == .delisted)
            #expect(entry.name == "Alpha")
            #expect(entry.summary == "Alpha does things")
            #expect(entry.installed?.version == "1.0")
            #expect(entry.registry == hub.registryURL)
            await #expect(throws: HubError.notFound(Fx.alphaID)) { try await engine.install(Fx.alphaID) }
            let report = await engine.runAgentPass()
            #expect(report.updated.isEmpty && report.failed.isEmpty)

            try await engine.uninstall(Fx.alphaID, removeData: false)
            #expect(await engine.entry(Fx.alphaID) == nil)
            #expect(hub.contents(of: hub.applications).isEmpty)
            #expect(hub.state.installed.isEmpty)
        }
    }

    @Test("uninstall trashes the bundle, resets privacy and forgets the app, keeping data by default")
    func uninstallKeepsData() async throws {
        try await withHub { hub in
            let engine = try await engineWithAlpha1(hub, data: Self.dataPaths)
            let data = try makeData(hub)
            let bundle = hub.applications.appendingPathComponent("Alpha.app")
            try await engine.uninstall(Fx.alphaID, removeData: false)

            #expect(hub.system.calls == [.quit(Fx.alphaID), .trash(bundle.path), .resetPrivacy(Fx.alphaID)])
            #expect(!fileExists(bundle))
            #expect(hub.contents(of: hub.trash).count == 1)
            #expect(hub.state.installed[Fx.alphaID] == nil)
            for url in data.keep + data.remove { #expect(fileExists(url), "\(url.path)") }
            let entry = try #require(await engine.entry(Fx.alphaID))
            #expect(entry.status == .notInstalled)
            #expect(entry.installed == nil)
            #expect(entry.activity == nil)
        }
    }

    @Test("uninstall with removeData trashes only the valid data paths")
    func uninstallRemovesData() async throws {
        try await withHub { hub in
            let engine = try await engineWithAlpha1(hub, data: Self.dataPaths)
            let data = try makeData(hub)
            let bundle = hub.applications.appendingPathComponent("Alpha.app")
            try await engine.uninstall(Fx.alphaID, removeData: true)
            #expect(Set(hub.system.trashed) == Set([bundle.path] + data.remove.map(\.path)))
            #expect(hub.system.trashed.count == 3)
            for url in data.remove { #expect(!fileExists(url), "\(url.path)") }
            for url in data.keep { #expect(fileExists(url), "\(url.path)") }
            #expect(fileExists(hub.home.appendingPathComponent("Documents/keep.txt")))
        }
    }

    @Test("the snapshot lists only data paths the engine would remove")
    func dataPathsFiltered() async throws {
        try await withHub { hub in
            let engine = try await engineWithAlpha1(hub, data: Self.dataPaths)
            #expect(await engine.entry(Fx.alphaID)?.dataPaths
                    == ["~/.config/alpha", "~/Library/Application Support/Alpha", "~/Library/Caches/AlphaMissing"])
        }
    }

    @Test("uninstall removes the data paths recorded at install, not the ones a newer manifest lists")
    func recordedDataPathsWin() async throws {
        try await withHub { hub in
            let engine = try await engineWithAlpha1(hub, data: ["~/.config/alpha"])
            let recorded = hub.home.appendingPathComponent(".config/alpha")
            let other = hub.home.appendingPathComponent(".config/other")
            try FileManager.default.createDirectory(at: recorded, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            try serveAlpha(hub, try Fx.alpha1, data: ["~/.config/other"])
            await engine.refresh()
            #expect(await engine.entry(Fx.alphaID)?.dataPaths == ["~/.config/alpha"])
            try await engine.uninstall(Fx.alphaID, removeData: true)
            #expect(!fileExists(recorded))
            #expect(fileExists(other))
        }
    }

    @Test("an install record without data paths falls back to the manifest's")
    func manifestDataPathsFallback() async throws {
        try await withHub { hub in
            let engine = try await engineWithAlpha1(hub)
            #expect(hub.state.installed[Fx.alphaID]?.dataPaths == nil)
            let config = hub.home.appendingPathComponent(".config/alpha")
            try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
            try serveAlpha(hub, try Fx.alpha1, data: ["~/.config/alpha"])
            await engine.refresh()
            try await engine.uninstall(Fx.alphaID, removeData: true)
            #expect(!fileExists(config))
        }
    }

    @Test("a delisted app's data paths come from the install record")
    func delistedDataFromRecord() async throws {
        try await withHub { hub in
            let engine = try await engineWithAlpha1(hub, data: ["~/.config/alpha"])
            let config = hub.home.appendingPathComponent(".config/alpha")
            try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
            try hub.writeRegistry(signers: ["dev": try Fx.alphaSigner], apps: [])
            await engine.refresh()
            #expect(await engine.entry(Fx.alphaID)?.dataPaths == ["~/.config/alpha"])
            try await engine.uninstall(Fx.alphaID, removeData: true)
            #expect(!fileExists(config))
        }
    }

    @Test("uninstall of something not installed throws notInstalled")
    func uninstallNotInstalled() async throws {
        try await withHub { hub in
            try serveAlpha(hub, try Fx.alpha1)
            let engine = hub.makeEngine()
            await engine.refresh()
            await #expect(throws: HubError.notInstalled) { try await engine.uninstall(Fx.alphaID, removeData: true) }
            #expect(hub.system.calls.isEmpty)
        }
    }

    @Test("Hub cannot uninstall itself")
    func cannotUninstallSelf() async throws {
        try await withHub { hub in
            try hub.serve([hub.manifest(for: try Fx.hub("1.0"))], signer: try Fx.hubSigner)
            let engine = hub.makeEngine()
            await engine.refresh()
            try await engine.install(Fx.hubID)
            hub.system.resetCalls()
            await #expect(throws: HubError.self) { try await engine.uninstall(Fx.hubID, removeData: true) }
            #expect(hub.installedVersion("Hub.app") == "1.0")
            #expect(hub.system.calls.isEmpty)
            #expect(await engine.entry(Fx.hubID)?.isSelf == true)
        }
    }

    @Test("the auto-update switch persists and shows in the snapshot")
    func autoUpdate() async throws {
        try await withHub { hub in
            let engine = try await engineWithAlpha1(hub)
            #expect(await engine.entry(Fx.alphaID)?.autoUpdate == true)
            await engine.setAutoUpdate(Fx.alphaID, enabled: false)
            await engine.setAutoUpdate(Fx.alphaID, enabled: false)
            #expect(await engine.entry(Fx.alphaID)?.autoUpdate == false)
            #expect(hub.state.autoUpdateOff == [Fx.alphaID])

            let relaunched = hub.makeEngine()
            await relaunched.refresh()
            #expect(await relaunched.entry(Fx.alphaID)?.autoUpdate == false)

            await engine.setAutoUpdate(Fx.alphaID, enabled: true)
            #expect(await engine.entry(Fx.alphaID)?.autoUpdate == true)
            #expect(hub.state.autoUpdateOff.isEmpty)
        }
    }
}
}
