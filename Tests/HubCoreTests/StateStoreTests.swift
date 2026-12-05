import Foundation
import Testing
@testable import HubCore

@Suite("StateStore")
struct StateStoreTests {
    private func withDir<T>(_ body: (URL) async throws -> T) async rethrows -> T {
        let dir = Temp.makeDir("state")
        defer { try? FileManager.default.removeItem(at: dir) }
        return try await body(dir)
    }

    @Test("a missing file loads as an empty state")
    func missingFile() async {
        await withDir { dir in
            let store = StateStore(directory: dir.appendingPathComponent("not/yet/there"))
            #expect(store.load() == HubState())
            // init creates the folder so the first write succeeds.
            #expect(fileExists(dir.appendingPathComponent("not/yet/there")))
        }
    }

    @Test("every field survives a write and a fresh read")
    func roundTrip() async {
        await withDir { dir in
            // Whole seconds: state.json stores ISO 8601 dates without fractions.
            let date = Date(timeIntervalSince1970: 1_780_000_000)
            let written = StateStore(directory: dir).update { state in
                state.registries = ["https://example.com/registry.json"]
                state.installed["com.example.app"] = InstalledRecord(
                    id: "com.example.app", name: "Example", version: "1.0.42", path: "/Applications/Example.app",
                    registry: "https://example.com/registry.json", signer: "certificate leaf = H\"AB\"",
                    installedAt: date, dataPaths: ["~/.config/example"], summary: "Sum", homepage: "https://example.com")
                state.autoUpdateOff = ["com.example.other"]
                state.failures["com.example.other"] = FailureRecord(
                    count: 3, failure: HubFailure(message: "boom", isPermissionProblem: true, date: date))
                state.lastCheck = date
            }
            let read = StateStore(directory: dir).load()
            #expect(read == written)
            #expect(read.installed["com.example.app"]?.signer == "certificate leaf = H\"AB\"")
            #expect(read.failures["com.example.other"]?.count == 3)
            #expect(read.lastCheck == date)
        }
    }

    @Test("dates with fractional seconds are stored to the second")
    func fractionalDates() async {
        await withDir { dir in
            let date = Date(timeIntervalSince1970: 1_780_000_000.75)
            StateStore(directory: dir).update { $0.lastCheck = date }
            let read = StateStore(directory: dir).load()
            #expect(read.lastCheck != nil)
            #expect(abs(read.lastCheck!.timeIntervalSince(date)) < 1)
        }
    }

    @Test("a corrupt file is kept as state.corrupt.json and the state starts empty")
    func corruptFile() async throws {
        try await withDir { dir in
            let store = StateStore(directory: dir)
            let garbage = Data("{ this is not json".utf8)
            try garbage.write(to: store.url)
            #expect(store.load() == HubState())
            #expect(!fileExists(store.url))
            #expect(try Data(contentsOf: dir.appendingPathComponent("state.corrupt.json")) == garbage)
            // A second corrupt file replaces the first backup.
            try Data("[]".utf8).write(to: store.url)
            #expect(store.load() == HubState())
            #expect(try Data(contentsOf: dir.appendingPathComponent("state.corrupt.json")) == Data("[]".utf8))
            // And the store is usable again.
            store.update { $0.autoUpdateOff = ["a.b"] }
            #expect(store.load().autoUpdateOff == ["a.b"])
        }
    }

    @Test("older or partial files decode with defaults", arguments: [
        "{}",
        "{\"version\": 1}",
        "{\"installed\": {}}",
        "{\"registries\": [\"https://example.com/r.json\"], \"someFutureField\": {\"x\": 1}}",
        "{\"autoUpdateOff\": [\"a.b\"], \"lastCheck\": null}",
    ])
    func partialFiles(json: String) async throws {
        try await withDir { dir in
            let store = StateStore(directory: dir)
            try Data(json.utf8).write(to: store.url)
            let state = store.load()
            #expect(fileExists(store.url), "a readable file must not be treated as corrupt")
            #expect(state.version == 1)
            #expect(state.installed.isEmpty)
            #expect(state.failures.isEmpty)
        }
    }

    @Test("records without optional fields and with unknown fields decode")
    func partialRecords() async throws {
        try await withDir { dir in
            let store = StateStore(directory: dir)
            let json = """
            { "installed": { "a.b": { "id": "a.b", "name": "A", "version": "1.0", "path": "/Applications/A.app",
                                      "signer": "anchor apple", "installedAt": "2026-01-01T00:00:00Z", "future": 1 } } }
            """
            try Data(json.utf8).write(to: store.url)
            let record = try #require(store.load().installed["a.b"])
            #expect(record.registry == nil)
            #expect(record.dataPaths == nil)
            #expect(record.signer == "anchor apple")
        }
    }

    @Test("a malformed installed or failures map does not cost the rest of the state", arguments: [
        "{\"installed\": {\"a.b\": {\"id\": \"a.b\", \"name\": \"A\"}}, \"failures\": 5",
        "{\"installed\": [1, 2], \"failures\": {\"a.b\": {\"count\": \"x\"}}",
        "{\"installed\": {\"a.b\": {\"id\": \"a.b\", \"name\": \"A\", \"version\": \"1\", \"path\": \"/A.app\", \"installedAt\": \"2026-01-01T00:00:00Z\"}}",
    ])
    func malformedMaps(prefix: String) async throws {
        try await withDir { dir in
            let store = StateStore(directory: dir)
            let json = prefix + ", \"registries\": [\"https://example.com/r.json\"], \"autoUpdateOff\": [\"c.d\"], \"lastCheck\": \"2026-01-01T00:00:00Z\"}"
            try Data(json.utf8).write(to: store.url)
            let state = store.load()
            #expect(fileExists(store.url), "the file must not be treated as corrupt")
            #expect(!fileExists(dir.appendingPathComponent("state.corrupt.json")))
            #expect(state.registries == ["https://example.com/r.json"])
            #expect(state.autoUpdateOff == ["c.d"])
            #expect(state.lastCheck != nil)
            #expect(state.installed.isEmpty)
            #expect(state.failures.isEmpty)
        }
    }

    @Test("concurrent updates from several stores and threads lose no writes")
    func concurrentUpdates() async {
        await withDir { dir in
            let workers = 4, perWorker = 8
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                let group = DispatchGroup()
                for worker in 0..<workers {
                    group.enter()
                    // Separate StateStore objects, like the window and the agent.
                    let store = StateStore(directory: dir)
                    DispatchQueue.global().async {
                        for i in 0..<perWorker {
                            store.update { state in
                                state.autoUpdateOff.append("w\(worker).i\(i)")
                                let key = "counter"
                                let n = state.failures[key]?.count ?? 0
                                state.failures[key] = FailureRecord(count: n + 1, failure: HubFailure(message: "n"))
                            }
                        }
                        group.leave()
                    }
                }
                group.notify(queue: .global()) { done.resume() }
            }
            let state = StateStore(directory: dir).load()
            #expect(state.autoUpdateOff.count == workers * perWorker)
            #expect(Set(state.autoUpdateOff).count == workers * perWorker)
            #expect(state.failures["counter"]?.count == workers * perWorker)
        }
    }
}

@Suite("FileLock")
struct FileLockTests {
    @Test("a held lock blocks a second acquire until it is released")
    func exclusive() throws {
        let dir = Temp.makeDir("lock")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("sub/install.lock")
        let first = try #require(FileLock.acquire(url, timeout: 0))
        #expect(FileLock.acquire(url, timeout: 0) == nil)
        let start = Date()
        #expect(FileLock.acquire(url, timeout: 0.3) == nil)
        #expect(Date().timeIntervalSince(start) >= 0.29)
        first.unlock()
        first.unlock() // twice is harmless
        let second = try #require(FileLock.acquire(url, timeout: 0))
        second.unlock()
    }

    @Test("a lock is released when its object goes away")
    func releasedOnDeinit() throws {
        let dir = Temp.makeDir("lock")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("a.lock")
        do {
            let held = FileLock.acquire(url, timeout: 0)
            #expect(held != nil)
            #expect(FileLock.acquire(url, timeout: 0) == nil)
            withExtendedLifetime(held) {}
        }
        #expect(FileLock.acquire(url, timeout: 0) != nil)
    }

    @Test("a waiting acquire succeeds once the holder lets go")
    func waits() async throws {
        let dir = Temp.makeDir("lock")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("a.lock")
        let held = try #require(FileLock.acquire(url, timeout: 0))
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { held.unlock() }
        let got = await Task.detached { FileLock.acquire(url, timeout: 5) }.value
        #expect(got != nil)
    }

    @Test("a lock in a folder that cannot be created returns nil instead of crashing")
    func unusablePath() {
        #expect(FileLock.acquire(URL(fileURLWithPath: "/dev/null/x/y.lock"), timeout: 0) == nil)
    }
}

@Suite("Hashing")
struct HashingTests {
    @Test("sha256 matches known vectors and a one-shot hash of a multi-chunk file")
    func vectors() throws {
        let dir = Temp.makeDir("hash")
        defer { try? FileManager.default.removeItem(at: dir) }
        let abc = dir.appendingPathComponent("abc")
        try Data("abc".utf8).write(to: abc)
        #expect(try Hashing.sha256(of: abc) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let empty = dir.appendingPathComponent("empty")
        try Data().write(to: empty)
        #expect(try Hashing.sha256(of: empty) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        // 2.5 chunks of 1 MiB.
        var big = Data(count: (5 << 20) / 2)
        for i in stride(from: 0, to: big.count, by: 4093) { big[i] = UInt8(truncatingIfNeeded: i) }
        let bigURL = dir.appendingPathComponent("big")
        try big.write(to: bigURL)
        #expect(try Hashing.sha256(of: bigURL) == sha256Hex(big))
        #expect(throws: (any Error).self) { try Hashing.sha256(of: dir.appendingPathComponent("missing")) }
    }
}

@Suite("Fetcher")
struct FetcherTests {
    @Test("only https and file URLs are allowed")
    func allowed() throws {
        #expect(Fetcher.isAllowed(try #require(URL(string: "https://example.com/r.json"))))
        #expect(Fetcher.isAllowed(URL(fileURLWithPath: "/tmp/r.json")))
        for text in ["http://example.com/r.json", "ftp://example.com/r.json", "data:,hi", "example.com/r.json"] {
            #expect(!Fetcher.isAllowed(try #require(URL(string: text))), "\(text)")
        }
    }

    @Test("http is refused before any request is made")
    func refusesHTTP() async throws {
        let dir = Temp.makeDir("fetch")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fetcher = Fetcher(cacheDir: dir)
        let url = try #require(URL(string: "http://127.0.0.1:9/registry.json"))
        await #expect(throws: HubError.self) { try await fetcher.fetch(url) { $0 } }
        await #expect(throws: HubError.self) {
            try await fetcher.download(url, to: dir.appendingPathComponent("x.zip")) { _ in }
        }
    }

    @Test("file URLs are read directly; parse errors pass through and read errors become network errors")
    func fileURLs() async throws {
        let dir = Temp.makeDir("fetch")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fetcher = Fetcher(cacheDir: dir.appendingPathComponent("cache"))
        let file = dir.appendingPathComponent("r.json")
        try Data("hello".utf8).write(to: file)
        #expect(try await fetcher.fetch(file) { String(decoding: $0, as: UTF8.self) } == "hello")
        await #expect(throws: HubError.invalidRegistry("x")) {
            try await fetcher.fetch(file) { _ -> Int in throw HubError.invalidRegistry("x") }
        }
        await #expect(throws: HubError.self) {
            try await fetcher.fetch(dir.appendingPathComponent("missing.json")) { $0 }
        }
        // Download copies, replaces an existing file and reports completion.
        let target = dir.appendingPathComponent("downloads/x.bin")
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("old".utf8).write(to: target)
        let progress = ProgressLog()
        try await fetcher.download(file, to: target) { progress.add($0) }
        #expect(try Data(contentsOf: target) == Data("hello".utf8))
        #expect(progress.values.last == 1)
        await #expect(throws: HubError.self) {
            try await fetcher.download(dir.appendingPathComponent("missing.zip"), to: target) { _ in }
        }
    }
}

final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _values: [Double] = []
    var values: [Double] { lock.withLock { _values } }
    func add(_ value: Double) { lock.withLock { _values.append(value) } }
}
