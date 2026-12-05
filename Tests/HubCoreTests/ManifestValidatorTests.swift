import Foundation
import Testing
@testable import HubCore

/// An environment for pure checks: nothing in it is read or written.
private func checkEnv(os: String = "26.0", arch: String = "arm64") -> HubEnvironment {
    let nowhere = Temp.base.appendingPathComponent("unused-\(UUID().uuidString)")
    return HubEnvironment(applicationsDir: nowhere, otherApplicationsDirs: [], homeDir: nowhere, supportDir: nowhere,
                          cacheDir: nowhere, logDir: nowhere, defaultRegistries: [], ownBundleID: nil, arch: arch,
                          osVersion: Version(os)!, system: MockSystem(trashDir: nowhere, allowedRoot: nowhere))
}

private let goodSHA = String(repeating: "ab", count: 32)

private func base() -> Manifest {
    Manifest(id: "com.example.app", name: "Example", summary: "Does things", version: "1.2.3",
             requires: .init(macos: "26.0", arch: ["arm64"]), install: .init(bundle: "Example.app"),
             artifacts: [.init(url: "https://example.com/Example.zip", sha256: goodSHA, size: 10, format: "zip", arch: ["arm64"])])
}

private func check(_ m: Manifest, id: String = "com.example.app", os: String = "26.0", arch: String = "arm64") -> ManifestCheck {
    ManifestValidator.check(m, expectedID: id, env: checkEnv(os: os, arch: arch))
}

private func isUnsupported(_ c: ManifestCheck) -> Bool { if case .unsupported = c { return true }; return false }
private func isInvalid(_ c: ManifestCheck) -> Bool { if case .invalid = c { return true }; return false }
private func valid(_ c: ManifestCheck) -> ValidManifest? { if case .ok(let v) = c { return v }; return nil }

@Suite("ManifestValidator")
struct ManifestValidatorTests {
    // MARK: decode

    @Test("decodes the published example and ignores unknown fields")
    func decodesExampleWithUnknownFields() throws {
        let json = """
        {
          "schema": "hub-manifest/1", "id": "com.m7control.app", "kind": "macos-app", "name": "M7 Control",
          "version": "1.0.42", "requires": { "macos": "13.0", "arch": ["arm64"], "gpu": "any" },
          "install": { "bundle": "M7 Control.app", "future": true },
          "permissions": [ { "type": "accessibility", "reason": "Keys", "extra": 1 } ],
          "uninstall": { "data": ["~/.config/m7ctl"] },
          "build": { "run": "./build.sh", "output": "build/M7 Control.app" },
          "somethingNew": { "nested": [1, 2, 3] },
          "artifacts": [ { "url": "https://example.com/M7-Control.zip", "sha256": "\(goodSHA)", "size": 1843207,
                           "format": "zip", "arch": ["arm64"], "signature": "later" } ]
        }
        """
        let manifest = try ManifestValidator.decode(Data(json.utf8))
        #expect(manifest.id == "com.m7control.app")
        #expect(manifest.install?.bundle == "M7 Control.app")
        #expect(manifest.permissions == [Permission(type: "accessibility", reason: "Keys")])
        #expect(manifest.artifacts?.first?.size == 1_843_207)
        let v = try #require(valid(check(manifest, id: "com.m7control.app")))
        #expect(v.bundleName == "M7 Control.app")
        #expect(v.version == Version("1.0.42"))
    }

    @Test("decode errors become HubError.invalidManifest with a readable reason", arguments: [
        ("not json", "not valid JSON"),
        ("{\"schema\":\"hub-manifest/1\",\"kind\":\"macos-app\",\"name\":\"X\",\"version\":\"1.0\"}", "missing field \"id\""),
        ("{\"schema\":\"hub-manifest/1\",\"id\":\"a.b\",\"kind\":\"macos-app\",\"name\":\"X\",\"version\":1}", "wrong type at \"version\""),
        ("{\"schema\":\"hub-manifest/1\",\"id\":\"a.b\",\"kind\":\"macos-app\",\"name\":null,\"version\":\"1\"}", "wrong type at \"name\""),
        ("[]", "wrong type at \"\""),
    ])
    func decodeErrors(json: String, reason: String) {
        #expect(throws: HubError.invalidManifest(reason)) { try ManifestValidator.decode(Data(json.utf8)) }
    }

    // MARK: check

    @Test("a complete manifest is ok and selects its artifact")
    func ok() throws {
        let v = try #require(valid(check(base())))
        #expect(v.version == Version("1.2.3"))
        #expect(v.bundleName == "Example.app")
        #expect(v.artifactURL == URL(string: "https://example.com/Example.zip"))
        #expect(v.artifact.sha256 == goodSHA)
        #expect(v.manifest == base())
    }

    @Test("schema: 1 and 1.x are accepted, anything else needs a newer Hub",
          arguments: [("hub-manifest/1", true), ("hub-manifest/1.3", true), ("hub-manifest/2", false),
                      ("hub-manifest/10", false), ("hub-manifest/1x", false), ("", false), ("hub-registry/1", false)])
    func schema(schema: String, accepted: Bool) {
        var m = base()
        m.schema = schema
        let result = check(m)
        if accepted { #expect(valid(result) != nil) } else {
            #expect(result == .unsupported(nil, "Needs a newer Hub (manifest format \(schema))."))
        }
    }

    @Test("an id other than the registry's is invalid")
    func idMismatch() {
        #expect(isInvalid(check(base(), id: "com.example.other")))
        var m = base()
        m.id = "com.example.APP"
        #expect(isInvalid(check(m)))
    }

    @Test("an unknown kind is unsupported and keeps the manifest for display")
    func unknownKind() {
        var m = base()
        m.kind = "ios-app"
        guard case .unsupported(let kept, _) = check(m) else { Issue.record("expected unsupported"); return }
        #expect(kept?.name == "Example")
    }

    @Test("a malformed version is invalid", arguments: ["", "1.x", "latest", "-1", "1.0-beta"])
    func badVersion(version: String) {
        var m = base()
        m.version = version
        #expect(isInvalid(check(m)))
    }

    @Test("bad bundle names are invalid", arguments: [
        "", "Example", ".app", ".Example.app", "..", "../Example.app", "a/../Example.app", "Sub/Example.app",
        "/Applications/Example.app", "Example.app/", "Ex:ample.app", "Ex\0ample.app", "Example.APP", "..app",
        "Example.app.zip", String(repeating: "a", count: 252) + ".app",
    ])
    func badBundleNames(name: String) {
        var m = base()
        m.install = .init(bundle: name)
        #expect(isInvalid(check(m)))
        #expect(!ManifestValidator.isValidBundleName(name))
    }

    @Test("a missing install section or bundle is invalid")
    func missingBundle() {
        var m = base()
        m.install = nil
        #expect(isInvalid(check(m)))
        m.install = .init(bundle: nil)
        #expect(isInvalid(check(m)))
    }

    @Test("good bundle names", arguments: ["Example.app", "M7 Control.app", "a.app", "Ünïcode Ápp.app",
                                           String(repeating: "a", count: 251) + ".app"])
    func goodBundleNames(name: String) {
        #expect(ManifestValidator.isValidBundleName(name))
        var m = base()
        m.install = .init(bundle: name)
        #expect(valid(check(m))?.bundleName == name)
    }

    @Test("requires.macos newer than this Mac is unsupported")
    func macOSRequirement() {
        var m = base()
        m.requires = .init(macos: "26.1", arch: nil)
        #expect(isUnsupported(check(m, os: "26.0")))
        #expect(valid(check(m, os: "26.1")) != nil)
        #expect(valid(check(m, os: "26.1.0")) != nil)
        #expect(valid(check(m, os: "27.0")) != nil)
        m.requires = .init(macos: "13", arch: nil)
        #expect(valid(check(m, os: "26.0")) != nil)
        m.requires = .init(macos: "twenty-six", arch: nil)
        #expect(isInvalid(check(m)))
        m.requires = nil
        #expect(valid(check(m, os: "11.0")) != nil)
    }

    @Test("requires.arch that excludes this Mac is unsupported")
    func archRequirement() {
        var m = base()
        m.requires = .init(macos: nil, arch: ["x86_64"])
        #expect(isUnsupported(check(m, arch: "arm64")))
        m.requires = .init(macos: nil, arch: ["x86_64", "arm64"])
        #expect(valid(check(m, arch: "arm64")) != nil)
        m.requires = .init(macos: nil, arch: [])
        m.artifacts![0].arch = nil
        #expect(valid(check(m, arch: "x86_64")) != nil)
    }

    @Test("the first zip artifact for this architecture is chosen")
    func artifactSelection() throws {
        var m = base()
        m.requires = nil
        m.artifacts = [
            .init(url: "https://example.com/intel.zip", sha256: goodSHA, format: "zip", arch: ["x86_64"]),
            .init(url: "https://example.com/arm.dmg", sha256: goodSHA, format: "dmg", arch: ["arm64"]),
            .init(url: "https://example.com/arm.zip", sha256: goodSHA, format: nil, arch: ["arm64"]),
            .init(url: "https://example.com/any.zip", sha256: goodSHA, format: "zip", arch: nil),
        ]
        #expect(try #require(valid(check(m, arch: "arm64"))).artifactURL.lastPathComponent == "arm.zip")
        #expect(try #require(valid(check(m, arch: "x86_64"))).artifactURL.lastPathComponent == "intel.zip")
        m.artifacts!.removeLast()
        #expect(isUnsupported(check(m, arch: "riscv")))
        m.artifacts![2].arch = []
        #expect(try #require(valid(check(m, arch: "riscv"))).artifactURL.lastPathComponent == "arm.zip")
    }

    @Test("no artifacts at all is unsupported")
    func noArtifacts() {
        var m = base()
        m.artifacts = nil
        #expect(isUnsupported(check(m)))
        m.artifacts = []
        #expect(isUnsupported(check(m)))
        m.artifacts = [.init(url: "https://example.com/a.pkg", sha256: goodSHA, format: "pkg")]
        #expect(isUnsupported(check(m)))
    }

    @Test("non-https download URLs are rejected", arguments: [
        "http://example.com/a.zip", "ftp://example.com/a.zip", "example.com/a.zip", "", "javascript:alert(1)",
        "data:application/zip;base64,AAAA", "HTTP://example.com/a.zip",
    ])
    func nonHTTPS(url: String) {
        var m = base()
        m.artifacts![0].url = url
        #expect(isInvalid(check(m)))
    }

    @Test("a malformed sha256 is invalid", arguments: [
        "", "abc", String(repeating: "a", count: 63), String(repeating: "a", count: 65),
        String(repeating: "g", count: 64), String(repeating: "a", count: 62) + " a",
    ])
    func badSHA(sha: String) {
        var m = base()
        m.artifacts![0].sha256 = sha
        #expect(isInvalid(check(m)))
    }

    @Test("an upper-case sha256 is accepted")
    func upperCaseSHA() {
        var m = base()
        m.artifacts![0].sha256 = goodSHA.uppercased()
        #expect(valid(check(m)) != nil)
    }

    // MARK: data paths

    @Suite("resolveDataPath")
    struct DataPaths {
        private func withHome<T>(_ body: (URL) throws -> T) rethrows -> T {
            let home = Temp.makeDir("home")
            defer { try? FileManager.default.removeItem(at: home) }
            return try body(home)
        }

        private func mkdir(_ url: URL) throws {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }

        @Test("accepts app-specific paths inside home, existing or not")
        func accepts() throws {
            try withHome { home in
                try mkdir(home.appendingPathComponent(".config/m7ctl"))
                try mkdir(home.appendingPathComponent("Library/Application Support/X"))
                try mkdir(home.appendingPathComponent("Library/Caches"))
                #expect(ManifestValidator.resolveDataPath("~/.config/m7ctl", home: home)?.path == home.path + "/.config/m7ctl")
                #expect(ManifestValidator.resolveDataPath("~/Library/Application Support/X", home: home)?.path
                        == home.path + "/Library/Application Support/X")
                #expect(ManifestValidator.resolveDataPath("~//Library//Application Support/X", home: home) != nil)
                // A leaf that does not exist yet, in a folder that does.
                #expect(ManifestValidator.resolveDataPath("~/Library/Caches/X", home: home) != nil)
                #expect(ManifestValidator.resolveDataPath("~/.config/not-yet", home: home) != nil)
            }
        }

        @Test("accepts paths in a plain home that does not exist on disk")
        func acceptsInPlainHome() {
            let home = URL(fileURLWithPath: "/Users/hubtest-nonexistent-user", isDirectory: true)
            #expect(ManifestValidator.resolveDataPath("~/.config/x", home: home)?.path == home.path + "/.config/x")
            #expect(ManifestValidator.resolveDataPath("~/Library/Application Support/X", home: home) != nil)
            #expect(ManifestValidator.resolveDataPath("~/Library/Preferences", home: home) == nil)
        }

        @Test("rejects paths outside home or too broad to belong to one app", arguments: [
            "/etc/hosts", "/Users/someone/Library/X", "~", "~/", "~//", "~/Documents", "~/Library", "Library/X",
            "~/.ssh", "~/.config", "~/.m7ctl", "~/.gnupg", "~/Library/Preferences", "~/Library/Application Support",
            "~/Library/Caches", "~/Library/X",
            "~user/Library/X", "~/../outside/x", "~/Library/../../outside", "~/./Library/X", "~/Library/./X",
            "~/Library/X/..", "~/.config/x/..", "$HOME/Library/X", " ~/Library/X",
        ])
        func rejects(path: String) throws {
            try withHome { home in
                try mkdir(home.appendingPathComponent(".ssh"))
                try mkdir(home.appendingPathComponent("Library/Preferences"))
                #expect(ManifestValidator.resolveDataPath(path, home: home) == nil)
            }
        }

        @Test("rejects a path whose folder is a link out of home; a leaf link is allowed")
        func symlinks() throws {
            let root = Temp.makeDir("symlink")
            defer { try? FileManager.default.removeItem(at: root) }
            let fm = FileManager.default
            let home = root.appendingPathComponent("home", isDirectory: true)
            let outside = root.appendingPathComponent("outside", isDirectory: true)
            try mkdir(home.appendingPathComponent("Library/Application Support"))
            try mkdir(home.appendingPathComponent(".config"))
            try mkdir(outside.appendingPathComponent("data"))
            // ~/.local -> outside: ~/.local/data has its parent outside home.
            try fm.createSymbolicLink(at: home.appendingPathComponent(".local"), withDestinationURL: outside)
            #expect(ManifestValidator.resolveDataPath("~/.local/data", home: home) == nil)
            #expect(ManifestValidator.resolveDataPath("~/.local/missing", home: home) == nil)
            // A link deeper down: ~/Library/Application Support/Elsewhere -> outside.
            try fm.createSymbolicLink(at: home.appendingPathComponent("Library/Application Support/Elsewhere"), withDestinationURL: outside)
            #expect(ManifestValidator.resolveDataPath("~/Library/Application Support/Elsewhere/data", home: home) == nil)
            // ~/Library itself linked out of home.
            let home2 = root.appendingPathComponent("home2", isDirectory: true)
            try mkdir(home2)
            try fm.createSymbolicLink(at: home2.appendingPathComponent("Library"), withDestinationURL: outside)
            #expect(ManifestValidator.resolveDataPath("~/Library/data/x", home: home2) == nil)
            // The leaf itself is a link out of home: accepted, trashing it removes only the link.
            try fm.createSymbolicLink(at: home.appendingPathComponent(".config/linked"), withDestinationURL: outside)
            #expect(ManifestValidator.resolveDataPath("~/.config/linked", home: home)?.path == home.path + "/.config/linked")
            // A folder link that stays inside home is fine.
            try mkdir(home.appendingPathComponent("Library/Real/Folder"))
            try fm.createSymbolicLink(at: home.appendingPathComponent("Library/Alias"),
                                      withDestinationURL: home.appendingPathComponent("Library/Real"))
            #expect(ManifestValidator.resolveDataPath("~/Library/Alias/Folder", home: home) != nil)
        }

        @Test("works when home itself is reached through a symlink (/var -> /private/var)")
        func homeBehindSymlink() throws {
            let root = Temp.makeDir("linkedhome")
            defer { try? FileManager.default.removeItem(at: root) }
            let real = root.appendingPathComponent("real", isDirectory: true)
            try mkdir(real.appendingPathComponent(".config/x"))
            try mkdir(real.appendingPathComponent("Library/Application Support"))
            let link = root.appendingPathComponent("link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
            #expect(ManifestValidator.resolveDataPath("~/.config/x", home: link) != nil)
            #expect(ManifestValidator.resolveDataPath("~/.config/missing", home: link) != nil)
            #expect(ManifestValidator.resolveDataPath("~/Library/Application Support/X", home: link) != nil)
            #expect(ManifestValidator.resolveDataPath("~/.ssh", home: link) == nil)
        }
    }
}
