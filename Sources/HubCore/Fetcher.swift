import CryptoKit
import Foundation

/// All network access goes through here: small JSON fetches with an ETag cache that doubles as
/// the offline copy, and artifact downloads with progress. `file:` URLs are read directly.
public final class Fetcher: Sendable {
    private let cacheDir: URL
    private let session: URLSession

    public init(cacheDir: URL) {
        self.cacheDir = cacheDir.appendingPathComponent("http", isDirectory: true)
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 600
        config.httpAdditionalHeaders = ["User-Agent": "Hub"]
        session = URLSession(configuration: config)
    }

    public static func isAllowed(_ url: URL) -> Bool {
        url.scheme == "https" || url.isFileURL
    }

    /// Fetches `url` and decodes it with `parse`. Only a copy that parses is cached; when the
    /// network fails or the new copy does not parse, the last good copy is used instead.
    public func fetch<T>(_ url: URL, parse: (Data) throws -> T) async throws -> T {
        guard Self.isAllowed(url) else { throw HubError.network("Only https URLs are allowed: \(url.absoluteString)") }
        if url.isFileURL {
            do { return try parse(try Data(contentsOf: url)) } catch let error as HubError { throw error } catch {
                throw HubError.network(error.localizedDescription)
            }
        }
        let (bodyURL, etagURL) = cachePaths(for: url)
        let cachedBody = try? Data(contentsOf: bodyURL)
        let cachedETag = cachedBody == nil ? nil : try? String(contentsOf: etagURL, encoding: .utf8)
        func lastGood(orThrow error: Error) throws -> T {
            if let cachedBody, let value = try? parse(cachedBody) { return value }
            throw error
        }

        var request = URLRequest(url: url)
        if let cachedETag { request.setValue(cachedETag, forHTTPHeaderField: "If-None-Match") }
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            return try lastGood(orThrow: HubError.network(error.localizedDescription))
        }
        guard let http = response as? HTTPURLResponse else {
            return try lastGood(orThrow: HubError.network("No HTTP response"))
        }
        if http.statusCode == 304 {
            return try lastGood(orThrow: HubError.network("Cached copy is unusable"))
        }
        guard (200..<300).contains(http.statusCode) else {
            let message = http.statusCode == 404 ? "Not found (HTTP 404)" : "HTTP \(http.statusCode)"
            return try lastGood(orThrow: HubError.network(message))
        }
        do {
            let value = try parse(data)
            try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            try? data.write(to: bodyURL, options: .atomic)
            if let etag = http.value(forHTTPHeaderField: "ETag") {
                try? etag.write(to: etagURL, atomically: true, encoding: .utf8)
            } else {
                try? FileManager.default.removeItem(at: etagURL)
            }
            return value
        } catch {
            return try lastGood(orThrow: error)
        }
    }

    /// Downloads `url` to `destination` (replacing it), reporting progress as a fraction 0...1.
    public func download(_ url: URL, to destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        guard Self.isAllowed(url) else { throw HubError.network("Only https URLs are allowed: \(url.absoluteString)") }
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: destination)
        if url.isFileURL {
            do { try fm.copyItem(at: url, to: destination) } catch { throw HubError.network(error.localizedDescription) }
            progress(1)
            return
        }
        let box = ObservationBox()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let task = session.downloadTask(with: url) { temp, response, error in
                    box.observation = nil
                    if let error { return continuation.resume(throwing: HubError.network(error.localizedDescription)) }
                    guard let temp, let http = response as? HTTPURLResponse else {
                        return continuation.resume(throwing: HubError.network("No HTTP response"))
                    }
                    guard (200..<300).contains(http.statusCode) else {
                        return continuation.resume(throwing: HubError.network("HTTP \(http.statusCode)"))
                    }
                    do {
                        try FileManager.default.moveItem(at: temp, to: destination)
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: HubError.fileOperation(error.localizedDescription))
                    }
                }
                var last = -1
                box.observation = task.progress.observe(\.fractionCompleted) { p, _ in
                    let percent = Int(p.fractionCompleted * 100)
                    if percent != last { last = percent; progress(min(max(p.fractionCompleted, 0), 1)) }
                }
                box.task = task
                task.resume()
            }
        } onCancel: {
            box.task?.cancel()
        }
    }

    private func cachePaths(for url: URL) -> (body: URL, etag: URL) {
        let key = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        return (cacheDir.appendingPathComponent(key + ".body"), cacheDir.appendingPathComponent(key + ".etag"))
    }

    private final class ObservationBox: @unchecked Sendable {
        var observation: NSKeyValueObservation?
        var task: URLSessionDownloadTask?
    }
}

public enum Hashing {
    /// Streaming SHA-256 of a file, lowercase hex.
    public static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1 << 20) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
