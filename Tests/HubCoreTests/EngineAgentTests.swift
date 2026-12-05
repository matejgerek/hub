import Foundation
import Testing
@testable import HubCore

extension SignedApps {
@Suite("Engine: background agent pass")
struct EngineAgentTests {
    @Test("updates a managed app, reports it, and never installs a new one")
    func updatesManaged() async throws {
        try await withHub { hub in
            try hub.writeRegistry(signers: ["a": try Fx.alphaSigner, "b": try Fx.betaSigner],
                                  apps: [(Fx.alphaID, "a"), (Fx.betaID, "b")])
            try hub.writeManifest(hub.manifest(for: try Fx.alpha1))
            try hub.writeManifest(hub.manifest(for: try Fx.beta("1.0")))
            let engine = hub.makeEngine()
            await engine.refresh()
            try await engine.install(Fx.alphaID)
            hub.system.resetCalls()

            try hub.writeManifest(hub.manifest(for: try Fx.alpha2))
            try hub.writeManifest(hub.manifest(for: try Fx.beta("2.0")))
            let report = await engine.runAgentPass()
            #expect(report.updated.map(\.id) == [Fx.alphaID])
            #expect(report.updated.first?.version == "2.0")
            #expect(report.failed.isEmpty)
            #expect(hub.installedVersion("Alpha.app") == "2.0")
            #expect(hub.installedVersion("Beta Tool.app") == nil)
            #expect(hub.contents(of: hub.applications) == ["Alpha.app"])
            #expect(hub.system.launches.isEmpty)

            // Nothing left to do on the next pass.
            let second = await engine.runAgentPass()
            #expect(second.updated.isEmpty && second.failed.isEmpty)
        }
    }

    @Test("a fresh engine (a new agent process) updates too")
    func freshProcess() async throws {
        try await withHub { hub in
            _ = try await engineWithAlpha1(hub)
            try serveAlpha(hub, try Fx.alpha2)
            let agent = hub.makeEngine()
            let report = await agent.runAgentPass()
            #expect(report.updated.map(\.id) == [Fx.alphaID])
            #expect(hub.installedVersion("Alpha.app") == "2.0")
        }
    }

    @Test("skips apps whose auto-update is off")
    func skipsAutoUpdateOff() async throws {
        try await withHub { hub in
            let engine = try await engineWithAlpha1(hub)
            await engine.setAutoUpdate(Fx.alphaID, enabled: false)
            try serveAlpha(hub, try Fx.alpha2)
            let report = await engine.runAgentPass()
            #expect(report.updated.isEmpty && report.failed.isEmpty)
            #expect(hub.installedVersion("Alpha.app") == "1.0")
            #expect(await engine.entry(Fx.alphaID)?.status == .updateAvailable)
        }
    }

    @Test("never touches an unmanaged copy signed by someone else")
    func skipsForeignCopy() async throws {
        try await withHub { hub in
            let copy = try hub.place(try Fx.alphaForeign1, in: hub.applications)
            try serveAlpha(hub, try Fx.alpha2)
            let engine = hub.makeEngine()
            let report = await engine.runAgentPass()
            #expect(report.updated.isEmpty && report.failed.isEmpty)
            #expect(CodeSignature.satisfies(bundle: copy, id: Fx.alphaID, signer: try Fx.alphaForeign1.requirement))
            #expect(hub.system.calls.isEmpty)
            #expect(hub.state.installed.isEmpty)
            #expect(await engine.entry(Fx.alphaID)?.status == .updateAvailable)
        }
    }

    @Test("never moves a copy from another applications folder")
    func skipsCopyThatNeedsMove() async throws {
        try await withHub { hub in
            try hub.place(try Fx.alpha1, in: hub.otherApplications)
            try serveAlpha(hub, try Fx.alpha2)
            let report = await hub.makeEngine().runAgentPass()
            #expect(report.updated.isEmpty && report.failed.isEmpty)
            #expect(hub.contents(of: hub.applications).isEmpty)
            #expect(hub.installedVersion("Alpha.app", in: hub.otherApplications) == "1.0")
            #expect(hub.system.calls.isEmpty)
        }
    }

    @Test("reports failures with a consecutive count, cleared by the next success")
    func consecutiveFailures() async throws {
        try await withHub { hub in
            let engine = try await engineWithAlpha1(hub)
            try serveAlpha(hub, manifest: try BrokenUpdate.shaMismatch.manifest(hub))

            let first = await engine.runAgentPass()
            #expect(first.updated.isEmpty)
            #expect(first.failed.count == 1)
            #expect(first.failed.first?.name == "Alpha")
            #expect(first.failed.first?.message == HubError.hashMismatch.localizedDescription)
            #expect(first.failed.first?.count == 1)

            let second = await hub.makeEngine().runAgentPass()
            #expect(second.failed.first?.count == 2)
            #expect(hub.installedVersion("Alpha.app") == "1.0")

            try serveAlpha(hub, try Fx.alpha2)
            let third = await engine.runAgentPass()
            #expect(third.updated.map(\.version) == ["2.0"])
            #expect(third.failed.isEmpty)
            #expect(hub.state.failures.isEmpty)
        }
    }

    @Test("when another Hub holds the install lock the pass skips quietly")
    func busy() async throws {
        try await withHub { hub in
            let engine = try await engineWithAlpha1(hub)
            try serveAlpha(hub, try Fx.alpha2)
            let lock = try #require(FileLock.acquire(hub.support.appendingPathComponent("install.lock"), timeout: 0))
            let report = await engine.runAgentPass()
            lock.unlock()
            #expect(report.updated.isEmpty && report.failed.isEmpty)
            #expect(hub.installedVersion("Alpha.app") == "1.0")
            #expect(hub.state.failures.isEmpty)
            let retry = await engine.runAgentPass()
            #expect(retry.updated.count == 1)
        }
    }
}
}

extension SignedApps {
@Suite("Engine: registry problems")
struct EngineRegistryTests {
    @Test("an unreachable registry is reported and nothing crashes")
    func unreachable() async throws {
        try await withHub { hub in
            let engine = hub.makeEngine()
            await engine.refresh()
            let snapshot = await engine.snapshot()
            #expect(snapshot.registries.count == 1)
            #expect(snapshot.registries.first?.url == hub.registryURL)
            #expect(snapshot.registries.first?.error != nil)
            #expect(snapshot.apps.isEmpty)
            #expect(snapshot.isChecking == false)
        }
    }

    @Test("a registry that is not valid JSON or has a newer schema is reported", arguments: [
        "not json at all", "{\"schema\": \"hub-registry/2\", \"signers\": {}, \"apps\": []}",
        "{\"schema\": \"hub-registry/1\", \"apps\": []}", "{\"schema\": \"hub-registry/1\", \"signers\": {}, \"apps\": [{\"id\": 1}]}",
    ])
    func invalidRegistry(json: String) async throws {
        try await withHub { hub in
            try hub.writeRegistryJSON(json)
            let engine = hub.makeEngine()
            await engine.refresh()
            let snapshot = await engine.snapshot()
            let error = try #require(snapshot.registries.first?.error)
            #expect(error.hasPrefix("The registry is not valid"))
            #expect(snapshot.apps.isEmpty)
        }
    }

    @Test("a registry entry naming an unknown signer shows as unavailable")
    func unknownSigner() async throws {
        try await withHub { hub in
            try hub.writeRegistry(signers: ["dev": try Fx.alphaSigner], apps: [(Fx.alphaID, "nobody")])
            try hub.writeManifest(hub.manifest(for: try Fx.alpha1))
            let engine = hub.makeEngine()
            await engine.refresh()
            let entry = try #require(await engine.entry(Fx.alphaID))
            guard case .unavailable(let reason) = entry.status else { Issue.record("got \(entry.status)"); return }
            #expect(reason.contains("nobody"))
            await #expect(throws: HubError.self) { try await engine.install(Fx.alphaID) }
            #expect(hub.contents(of: hub.applications).isEmpty)
        }
    }

    @Test("a signer that is not a valid code requirement makes the app unavailable", arguments: [
        "anchor apple) or (anchor apple", "not a requirement", "",
    ])
    func invalidRequirement(signer: String) async throws {
        try await withHub { hub in
            try hub.writeRegistry(signers: ["dev": signer], apps: [(Fx.alphaID, "dev")])
            try hub.writeManifest(hub.manifest(for: try Fx.alpha1))
            let engine = hub.makeEngine()
            await engine.refresh()
            let entry = try #require(await engine.entry(Fx.alphaID))
            guard case .unavailable = entry.status else { Issue.record("got \(entry.status)"); return }
            await #expect(throws: HubError.self) { try await engine.install(Fx.alphaID) }
            #expect(hub.contents(of: hub.applications).isEmpty)
        }
    }

    @Test("a broken signer never leads to adopting an existing copy")
    func brokenSignerNoAdoption() async throws {
        try await withHub { hub in
            try hub.place(try Fx.alpha1, in: hub.applications)
            try hub.writeRegistry(signers: ["dev": "not a requirement"], apps: [(Fx.alphaID, "dev")])
            try hub.writeManifest(hub.manifest(for: try Fx.alpha1))
            let engine = hub.makeEngine()
            await engine.refresh()
            #expect(hub.state.installed.isEmpty)
        }
    }

    @Test("duplicate ids: the first entry wins")
    func duplicateIDs() async throws {
        try await withHub { hub in
            let first = hub.manifest(for: try Fx.alpha1, name: "First")
            var second = hub.manifest(for: try Fx.alpha1, name: "Second")
            second.version = "1.0"
            try hub.writeManifest(first)
            let secondURL = hub.served.appendingPathComponent("second.json")
            try JSONEncoder().encode(second).write(to: secondURL)
            try hub.writeRegistry(Registry(name: "R", signers: ["dev": try Fx.alphaSigner], apps: [
                RegistryApp(id: Fx.alphaID, manifest: hub.manifestURL(Fx.alphaID).absoluteString, signer: "dev"),
                RegistryApp(id: Fx.alphaID, manifest: secondURL.absoluteString, signer: "dev"),
            ]))
            let engine = hub.makeEngine()
            await engine.refresh()
            let apps = await engine.snapshot().apps
            #expect(apps.count == 1)
            #expect(apps.first?.name == "First")
        }
    }

    @Test("entries with invalid ids are skipped, valid ones still listed")
    func invalidIDs() async throws {
        try await withHub { hub in
            try hub.writeManifest(hub.manifest(for: try Fx.alpha1))
            let manifest = hub.manifestURL(Fx.alphaID).absoluteString
            try hub.writeRegistry(Registry(name: "R", signers: ["dev": try Fx.alphaSigner], apps: [
                RegistryApp(id: "nodot", manifest: manifest, signer: "dev"),
                RegistryApp(id: "com.bad\" or anchor apple", manifest: manifest, signer: "dev"),
                RegistryApp(id: "", manifest: manifest, signer: "dev"),
                RegistryApp(id: "../../etc", manifest: manifest, signer: "dev"),
                RegistryApp(id: Fx.alphaID, manifest: manifest, signer: "dev"),
            ]))
            let engine = hub.makeEngine()
            await engine.refresh()
            #expect(await engine.snapshot().apps.map(\.id) == [Fx.alphaID])
        }
    }

    @Test("a missing manifest shows as unavailable")
    func missingManifest() async throws {
        try await withHub { hub in
            try hub.writeRegistry(signers: ["dev": try Fx.alphaSigner], apps: [(Fx.alphaID, "dev")])
            let engine = hub.makeEngine()
            await engine.refresh()
            let entry = try #require(await engine.entry(Fx.alphaID))
            guard case .unavailable = entry.status else { Issue.record("got \(entry.status)"); return }
            #expect(entry.name == Fx.alphaID, "with no manifest the id stands in for the name")
        }
    }

    @Test("a manifest URL that is not https shows as unavailable")
    func httpManifest() async throws {
        try await withHub { hub in
            try hub.writeRegistry(Registry(name: "R", signers: ["dev": try Fx.alphaSigner], apps: [
                RegistryApp(id: Fx.alphaID, manifest: "http://127.0.0.1:9/manifest.json", signer: "dev"),
            ]))
            let engine = hub.makeEngine()
            await engine.refresh()
            #expect(await engine.entry(Fx.alphaID)?.status == .unavailable("The manifest URL must be https."))
        }
    }

    @Test("an unknown manifest kind shows as unsupported with the manifest's name")
    func unknownKind() async throws {
        try await withHub { hub in
            var m = hub.manifest(for: try Fx.alpha1)
            m.kind = "macos-pkg"
            try serveAlpha(hub, manifest: m)
            let engine = hub.makeEngine()
            await engine.refresh()
            let entry = try #require(await engine.entry(Fx.alphaID))
            guard case .unsupported = entry.status else { Issue.record("got \(entry.status)"); return }
            #expect(entry.name == "Alpha")
            await #expect(throws: HubError.self) { try await engine.install(Fx.alphaID) }
        }
    }

    @Test("other manifest problems: id mismatch, macOS too new, not JSON")
    func otherManifestProblems() async throws {
        try await withHub { hub in
            try hub.writeRegistry(signers: ["dev": try Fx.alphaSigner, "b": try Fx.betaSigner],
                                  apps: [(Fx.alphaID, "dev"), (Fx.betaID, "b"), ("com.hubtest.gamma", "dev")])
            try hub.writeManifestJSON(String(data: try JSONEncoder().encode(hub.manifest(for: try Fx.beta("1.0"))), encoding: .utf8)!,
                                      id: Fx.alphaID) // beta's manifest at alpha's URL
            var beta = hub.manifest(for: try Fx.beta("1.0"))
            beta.requires = .init(macos: "99.0", arch: nil)
            try hub.writeManifest(beta)
            try hub.writeManifestJSON("{ nope", id: "com.hubtest.gamma")
            let engine = hub.makeEngine()
            await engine.refresh()
            guard case .unavailable = await engine.entry(Fx.alphaID)?.status else { Issue.record("alpha"); return }
            guard case .unsupported = await engine.entry(Fx.betaID)?.status else { Issue.record("beta"); return }
            guard case .unavailable = await engine.entry("com.hubtest.gamma")?.status else { Issue.record("gamma"); return }
        }
    }

    @Test("registries stored in state.json replace the default; one failing does not hide the other")
    func multipleRegistries() async throws {
        try await withHub { hub in
            try serveAlpha(hub, try Fx.alpha1)
            let missing = hub.served.appendingPathComponent("missing-registry.json")
            hub.store.update {
                $0.registries = [hub.registryURL.absoluteString, missing.absoluteString, "http://insecure.example.com/r.json"]
            }
            let engine = hub.makeEngine()
            await engine.refresh()
            let snapshot = await engine.snapshot()
            #expect(snapshot.registries.map(\.url) == [hub.registryURL, missing], "http registries are dropped")
            #expect(snapshot.registries[0].error == nil)
            #expect(snapshot.registries[1].error != nil)
            #expect(snapshot.apps.map(\.id) == [Fx.alphaID])
        }
    }

    @Test("with one of two registries failing, an app missing from the catalog is not called delisted")
    func notDelistedWhenOneRegistryFails() async throws {
        try await withHub { hub in
            _ = try await engineWithAlpha1(hub)
            try hub.writeRegistry(signers: ["dev": try Fx.alphaSigner], apps: [])
            hub.store.update {
                $0.registries = [hub.registryURL.absoluteString, hub.served.appendingPathComponent("gone.json").absoluteString]
            }
            let engine = hub.makeEngine()
            await engine.refresh()
            #expect(await engine.entry(Fx.alphaID)?.status == .unavailable("The registry could not be read."))
        }
    }

    @Test("a registry that fails later keeps the last catalog")
    func keepsCatalogWhenOffline() async throws {
        try await withHub { hub in
            let engine = try await engineWithAlpha1(hub)
            try FileManager.default.removeItem(at: hub.registryURL)
            await engine.refresh()
            let snapshot = await engine.snapshot()
            #expect(snapshot.registries.first?.error != nil)
            #expect(snapshot.apps.map(\.id) == [Fx.alphaID])
            #expect(snapshot.apps.first?.status == .upToDate)
            #expect(hub.state.installed[Fx.alphaID] != nil)
        }
    }

    @Test("an installed app is unavailable, not delisted, when the registry could not be read at all")
    func notDelistedWhenOfflineAtStart() async throws {
        try await withHub { hub in
            _ = try await engineWithAlpha1(hub)
            try FileManager.default.removeItem(at: hub.registryURL)
            let engine = hub.makeEngine() // e.g. the window launched while offline, no cached registry
            await engine.refresh()
            let entry = try #require(await engine.entry(Fx.alphaID))
            #expect(entry.installed?.version == "1.0")
            #expect(hub.state.installed[Fx.alphaID] != nil, "the record must survive")
            #expect(entry.status == .unavailable("The registry could not be read."))
            #expect(entry.name == "Alpha")
            let report = await engine.runAgentPass()
            #expect(report.updated.isEmpty && report.failed.isEmpty)
            #expect(hub.installedVersion("Alpha.app") == "1.0")
        }
    }
}
}

extension SignedApps {
@Suite("Engine: self-update and concurrency")
struct EngineSelfAndConcurrencyTests {
    @Test("updating Hub itself reports replacedSelf and neither quits nor launches")
    func selfUpdate() async throws {
        try await withHub { hub in
            try hub.serve([hub.manifest(for: try Fx.hub("1.0"))], signer: try Fx.hubSigner)
            let engine = hub.makeEngine()
            await engine.refresh()
            #expect(await engine.entry(Fx.hubID)?.isSelf == true)
            let first = try await engine.install(Fx.hubID)
            #expect(first.replacedSelf)
            #expect(hub.system.calls.isEmpty)

            try hub.serve([hub.manifest(for: try Fx.hub("2.0"))], signer: try Fx.hubSigner)
            await engine.refresh()
            #expect(await engine.entry(Fx.hubID)?.status == .updateAvailable)
            hub.system.setRunning(Fx.hubID)
            let second = try await engine.install(Fx.hubID)
            #expect(second.replacedSelf)
            #expect(second.version == "2.0")
            #expect(hub.installedVersion("Hub.app") == "2.0")
            #expect(hub.system.quits(Fx.hubID) == 0)
            #expect(hub.system.launches.isEmpty)
        }
    }

    @Test("an app is not treated as Hub when ownBundleID is something else")
    func notSelf() async throws {
        try await withHub(ownBundleID: "com.hubtest.someotherhub") { hub in
            try hub.serve([hub.manifest(for: try Fx.hub("1.0"))], signer: try Fx.hubSigner)
            let engine = hub.makeEngine()
            await engine.refresh()
            let outcome = try await engine.install(Fx.hubID)
            #expect(!outcome.replacedSelf)
            #expect(hub.system.quits(Fx.hubID) == 1)
            #expect(hub.system.launches.count == 1)
        }
    }

    @Test("overlapping installs of different apps both succeed, one at a time")
    func overlappingInstalls() async throws {
        try await withHub { hub in
            try hub.writeRegistry(signers: ["a": try Fx.alphaSigner, "b": try Fx.betaSigner],
                                  apps: [(Fx.alphaID, "a"), (Fx.betaID, "b")])
            try hub.writeManifest(hub.manifest(for: try Fx.alpha1))
            try hub.writeManifest(hub.manifest(for: try Fx.beta("1.0")))
            let engine = hub.makeEngine()
            await engine.refresh()
            hub.system.quitDelay = 0.2
            async let a = engine.install(Fx.alphaID)
            async let b = engine.install(Fx.betaID)
            let (ra, rb) = try await (a, b)
            #expect(ra.id == Fx.alphaID && rb.id == Fx.betaID)
            #expect(hub.installedVersion("Alpha.app") == "1.0")
            #expect(hub.installedVersion("Beta Tool.app") == "1.0")
            #expect(Set(hub.state.installed.keys) == [Fx.alphaID, Fx.betaID])
            #expect(hub.system.maxConcurrentQuits == 1, "installs must not overlap")
            let statuses = await engine.snapshot().apps.map(\.status)
            #expect(statuses == [.upToDate, .upToDate])
        }
    }

    @Test("a held install lock makes install(lockTimeout: 0) throw busy without recording a failure")
    func busy() async throws {
        try await withHub { hub in
            try serveAlpha(hub, try Fx.alpha1)
            let engine = hub.makeEngine()
            await engine.refresh()
            let lock = try #require(FileLock.acquire(hub.support.appendingPathComponent("install.lock"), timeout: 0))
            await #expect(throws: HubError.busy) {
                try await engine.install(Fx.alphaID, options: InstallOptions(), lockTimeout: 0)
            }
            #expect(hub.contents(of: hub.applications).isEmpty)
            #expect(hub.state.failures.isEmpty)
            #expect(await engine.entry(Fx.alphaID)?.activity == nil)
            lock.unlock()
            try await engine.install(Fx.alphaID, options: InstallOptions(), lockTimeout: 0)
            #expect(hub.installedVersion("Alpha.app") == "1.0")
        }
    }

    @Test("two engines on the same folders (window and agent) share state without losing records")
    func twoEngines() async throws {
        try await withHub { hub in
            try hub.writeRegistry(signers: ["a": try Fx.alphaSigner, "b": try Fx.betaSigner],
                                  apps: [(Fx.alphaID, "a"), (Fx.betaID, "b")])
            try hub.writeManifest(hub.manifest(for: try Fx.alpha1))
            try hub.writeManifest(hub.manifest(for: try Fx.beta("1.0")))
            let window = hub.makeEngine()
            let agent = hub.makeEngine()
            await window.refresh()
            await agent.refresh()
            async let a = window.install(Fx.alphaID)
            async let b = agent.install(Fx.betaID)
            _ = try await (a, b)
            #expect(Set(hub.state.installed.keys) == [Fx.alphaID, Fx.betaID])
            await window.refresh()
            #expect(await window.entry(Fx.betaID)?.installed?.managed == true)
        }
    }
}
}
