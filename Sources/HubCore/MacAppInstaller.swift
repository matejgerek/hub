import Foundation

/// A manifest that passed every check Hub can do without downloading anything.
public struct ValidManifest: Sendable, Equatable {
    public var manifest: Manifest
    public var version: Version
    public var bundleName: String
    public var artifact: Manifest.Artifact
    public var artifactURL: URL
}

public enum ManifestCheck: Sendable, Equatable {
    case ok(ValidManifest)
    /// Well-formed, but not for this Hub or this Mac.
    case unsupported(Manifest?, String)
    case invalid(String)
}

public enum ManifestValidator {
    public static func decode(_ data: Data) throws -> Manifest {
        do { return try JSONDecoder().decode(Manifest.self, from: data) } catch {
            throw HubError.invalidManifest(describe(error))
        }
    }

    public static func check(_ manifest: Manifest, expectedID: String, env: HubEnvironment) -> ManifestCheck {
        guard manifest.schema == Manifest.schemaPrefix || manifest.schema.hasPrefix(Manifest.schemaPrefix + ".") else {
            return .unsupported(nil, "Needs a newer Hub (manifest format \(manifest.schema)).")
        }
        guard manifest.id == expectedID else {
            return .invalid("The manifest is for \(manifest.id), the registry lists \(expectedID).")
        }
        guard manifest.kind == Manifest.kindMacApp else {
            return .unsupported(manifest, "Needs a newer Hub (app type \(manifest.kind)).")
        }
        guard let version = Version(manifest.version) else {
            return .invalid("\"\(manifest.version)\" is not a version number.")
        }
        guard let bundleName = manifest.install?.bundle, isValidBundleName(bundleName) else {
            return .invalid("install.bundle must be a single file name ending in .app.")
        }
        if let minimum = manifest.requires?.macos {
            guard let minimumVersion = Version(minimum) else { return .invalid("requires.macos is not a version number.") }
            if env.osVersion < minimumVersion { return .unsupported(manifest, "Needs macOS \(minimum) or later.") }
        }
        if let archs = manifest.requires?.arch, !archs.isEmpty, !archs.contains(env.arch) {
            return .unsupported(manifest, "Not built for this Mac (\(archs.joined(separator: ", ")) only).")
        }
        let candidates = (manifest.artifacts ?? []).filter {
            ($0.format ?? "zip") == "zip" && ($0.arch == nil || $0.arch!.isEmpty || $0.arch!.contains(env.arch))
        }
        guard let artifact = candidates.first else {
            return .unsupported(manifest, "No download fits this Mac.")
        }
        guard let url = URL(string: artifact.url), Fetcher.isAllowed(url) else {
            return .invalid("The download URL must be https.")
        }
        guard artifact.sha256.count == 64, artifact.sha256.allSatisfy(\.isHexDigit) else {
            return .invalid("The download's sha256 is missing or malformed.")
        }
        return .ok(ValidManifest(manifest: manifest, version: version, bundleName: bundleName,
                                 artifact: artifact, artifactURL: url))
    }

    /// One path component ending in `.app`: no separators, no leading dot, nothing that could
    /// point outside /Applications.
    public static func isValidBundleName(_ name: String) -> Bool {
        guard name.hasSuffix(".app"), name.count > 4, name.count <= 255, !name.hasPrefix(".") else { return false }
        return !name.contains("/") && !name.contains(":") && !name.contains("\0") && name != ".." &&
            (name as NSString).lastPathComponent == name
    }

    /// Expands an `uninstall.data` path. Accepted only when it starts with `~/` and resolves to
    /// something inside the home folder that is specific enough to belong to one app: at least
    /// two levels deep, and at least three under `~/Library`.
    public static func resolveDataPath(_ path: String, home: URL) -> URL? {
        guard path.hasPrefix("~/") else { return nil }
        let components = path.dropFirst(2).split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !components.contains(".."), !components.contains(".") else { return nil }
        guard components.count >= (components.first == "Library" ? 3 : 2) else { return nil }
        let homePath = home.resolvingSymlinksInPath().standardizedFileURL.path
        let url = components.reduce(home) { $0.appendingPathComponent($1) }
        // Resolve the parent, which exists whenever the path does, so a link out of home is caught.
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
        guard parent == homePath || parent.hasPrefix(homePath + "/") else { return nil }
        return url
    }

    static func describe(_ error: Error) -> String {
        switch error {
        case DecodingError.keyNotFound(let key, _): return "missing field \"\(key.stringValue)\""
        case DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context):
            return "wrong type at \"\(context.codingPath.map(\.stringValue).joined(separator: "."))\""
        case DecodingError.dataCorrupted: return "not valid JSON"
        default: return error.localizedDescription
        }
    }
}

/// The `macos-app` installer: download, verify, stage, swap, relaunch.
struct MacAppInstaller: Sendable {
    let env: HubEnvironment
    let fetcher: Fetcher
    let log: HubLog

    func install(_ valid: ValidManifest, signer: String, existing: InstalledInfo?, options: InstallOptions,
                 progress: @escaping @Sendable (AppActivity) -> Void) async throws -> InstallOutcome {
        let fm = FileManager.default
        let id = valid.manifest.id
        let isSelf = id == env.ownBundleID
        let destination = env.applicationsDir.appendingPathComponent(valid.bundleName, isDirectory: true)

        // 1. Download.
        progress(.downloading(0))
        let downloads = env.cacheDir.appendingPathComponent("downloads", isDirectory: true)
        let zip = downloads.appendingPathComponent("\(id)-\(valid.manifest.version).zip")
        defer { try? fm.removeItem(at: zip) }
        try await fetcher.download(valid.artifactURL, to: zip) { progress(.downloading($0)) }

        // 2. Verify the file.
        progress(.verifying)
        if let expected = valid.artifact.size {
            let size = (try? fm.attributesOfItem(atPath: zip.path))?[.size] as? Int64
            guard size == expected else { throw HubError.sizeMismatch }
        }
        guard try await offload({ try Hashing.sha256(of: zip) }) == valid.artifact.sha256.lowercased() else {
            throw HubError.hashMismatch
        }

        // 3. Unpack into a staging folder on the same volume as the destination.
        let staging = try makeStagingDir()
        defer { try? fm.removeItem(at: staging) }
        let unpacked = staging.appendingPathComponent("new", isDirectory: true)
        try fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
        let ditto = try await offload {
            try checkArchiveLayout(zip, bundleName: valid.bundleName)
            return Shell.run("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path])
        }
        guard ditto.status == 0 else { throw HubError.unpackFailed(ditto.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let staged = unpacked.appendingPathComponent(valid.bundleName, isDirectory: true)
        let values = try? staged.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values?.isDirectory == true, values?.isSymbolicLink != true else {
            throw HubError.wrongBundle("the zip does not contain \(valid.bundleName)")
        }

        // 4. Verify the app: id, version, signature against the registry's signer.
        guard let info = BundleInfo(bundle: staged) else { throw HubError.wrongBundle("it has no readable Info.plist") }
        guard info.identifier == id else { throw HubError.wrongBundle("its bundle id is \(info.identifier)") }
        guard Version(info.version) == valid.version else {
            throw HubError.versionMismatch(expected: valid.manifest.version, found: info.version)
        }
        try await offload { try CodeSignature.verify(bundle: staged, id: id, signer: signer) }

        // 5. Never replace something that is not this app.
        if fm.fileExists(atPath: destination.path), BundleInfo(bundle: destination)?.identifier != id {
            throw HubError.fileOperation("\(destination.path) already exists and is a different app. Move it away first.")
        }

        // 6. Quit, swap, and reset stale privacy grants if the signer changed.
        progress(.installing)
        let wasRunning = isSelf ? false : await env.system.quit(bundleID: id, timeout: 5)
        do {
            try swap(staged: staged, into: destination, backupIn: staging)
        } catch {
            if wasRunning, let existing { await env.system.launch(existing.path) }
            throw error
        }
        var resetPermissions = false
        if let existing, !existing.signerMatches {
            // macOS pins a grant to the signer it first saw. A copy signed by someone else leaves
            // grants the new signer can never use, so clear them and let the app ask afresh.
            resetPrivacy(id)
            resetPermissions = true
            log.write("\(id): reset privacy grants (signer changed)")
        }

        // 7. An old copy elsewhere (e.g. ~/Applications) goes to the Trash.
        if let existing, existing.path.standardizedFileURL != destination.standardizedFileURL, options.removeOldCopy,
           fm.fileExists(atPath: existing.path.path) {
            do { try env.system.trash(existing.path) } catch {
                log.write("\(id): could not move the old copy at \(existing.path.path) to the Trash: \(error.localizedDescription)")
            }
        }

        // 8. Relaunch.
        if !isSelf, wasRunning || existing == nil { await env.system.launch(destination) }
        log.write("\(id): installed \(valid.manifest.version) at \(destination.path)")
        return InstallOutcome(id: id, name: valid.manifest.name, version: valid.manifest.version, path: destination,
                              replacedSelf: isSelf, resetPermissions: resetPermissions)
    }

    func uninstall(id: String, bundle: URL, dataPaths: [String], removeData: Bool) async throws {
        let fm = FileManager.default
        _ = await env.system.quit(bundleID: id, timeout: 5)
        if fm.fileExists(atPath: bundle.path) {
            do { try env.system.trash(bundle) } catch { throw Self.map(error, "moving \(bundle.lastPathComponent) to the Trash") }
        }
        resetPrivacy(id)
        if removeData {
            for path in dataPaths {
                guard let url = ManifestValidator.resolveDataPath(path, home: env.homeDir) else {
                    log.write("\(id): skipped data path outside the home folder: \(path)")
                    continue
                }
                guard fm.fileExists(atPath: url.path) else { continue }
                do { try env.system.trash(url) } catch {
                    log.write("\(id): could not remove \(path): \(error.localizedDescription)")
                }
            }
        }
        log.write("\(id): uninstalled")
    }

    // MARK: - Pieces

    /// Forgets the app's privacy grants, and with them what it last reported about them.
    private func resetPrivacy(_ id: String) {
        env.system.resetPrivacy(bundleID: id)
        StatusReportStore(directory: env.statusDir).remove(id)
    }

    /// Runs blocking work (hashing, child processes, signature checks) off the Swift concurrency
    /// pool, whose few threads must never all sit in a blocking wait.
    private func offload<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result(catching: work)) }
        }
    }

    /// A fresh folder that a bundle can be renamed from into the applications folder.
    private func makeStagingDir() throws -> URL {
        let fm = FileManager.default
        let preferred = env.cacheDir.appendingPathComponent("staging", isDirectory: true)
        do {
            try fm.createDirectory(at: preferred, withIntermediateDirectories: true)
            let a = try preferred.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier
            let b = try env.applicationsDir.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier
            if let a, let b, a.isEqual(b) {
                let dir = preferred.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                return dir
            }
            return try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: env.applicationsDir, create: true)
        } catch {
            throw Self.map(error, "creating a staging folder")
        }
    }

    /// Every entry must live under the bundle (or be AppleDouble metadata for it), with no
    /// absolute paths and no `..`, so unpacking cannot write outside the staging folder.
    private func checkArchiveLayout(_ zip: URL, bundleName: String) throws {
        let listing = Shell.run("/usr/bin/zipinfo", ["-1", zip.path])
        guard listing.status == 0 else { throw HubError.unpackFailed("not a readable zip") }
        let allowedRoots: Set<String> = [bundleName, "__MACOSX", "._" + bundleName]
        for entry in listing.output.split(separator: "\n") where !entry.isEmpty {
            let parts = entry.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            guard !entry.hasPrefix("/"), let root = parts.first, allowedRoots.contains(root), !parts.contains("..") else {
                throw HubError.wrongBundle("the zip holds unexpected files (\(entry))")
            }
        }
    }

    /// Old bundle aside, new bundle in, old bundle deleted. If the new one cannot move in, the
    /// old one goes back.
    private func swap(staged: URL, into destination: URL, backupIn staging: URL) throws {
        let fm = FileManager.default
        var backup: URL?
        if fm.fileExists(atPath: destination.path) {
            let old = staging.appendingPathComponent("old", isDirectory: true)
            do {
                try fm.createDirectory(at: old, withIntermediateDirectories: true)
                let target = old.appendingPathComponent(destination.lastPathComponent)
                try fm.moveItem(at: destination, to: target)
                backup = target
            } catch {
                throw Self.map(error, "moving the old \(destination.lastPathComponent) aside")
            }
        }
        do {
            try fm.moveItem(at: staged, to: destination)
        } catch {
            if let backup { try? fm.moveItem(at: backup, to: destination) }
            throw Self.map(error, "moving \(destination.lastPathComponent) into \(destination.deletingLastPathComponent().path)")
        }
    }

    static func map(_ error: Error, _ doing: String) -> HubError {
        if let hub = error as? HubError { return hub }
        let ns = error as NSError
        let posix = (ns.userInfo[NSUnderlyingErrorKey] as? NSError)?.code ?? (ns.domain == NSPOSIXErrorDomain ? ns.code : 0)
        let denied = (ns.domain == NSCocoaErrorDomain && [NSFileWriteNoPermissionError, NSFileReadNoPermissionError].contains(ns.code))
            || posix == Int(EPERM) || posix == Int(EACCES)
        let message = "\(doing) failed: \(ns.localizedDescription)"
        return denied ? .permissionDenied(message) : .fileOperation(message)
    }
}
