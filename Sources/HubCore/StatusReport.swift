import Foundation

/// What an app says about one of its privacy permissions.
public enum PermissionState: String, Sendable, Equatable {
    case granted
    case denied
    /// macOS has not asked the user yet.
    case undetermined
    /// The app cannot tell. macOS has no way to check some permissions, such as Local Network.
    case unknown
}

/// What an app reports about itself (schema hub-status/1). macOS tells only the app whether it
/// holds a permission, so the app writes this file and Hub reads it. Reporting is optional.
///
/// A report is a claim by whoever wrote the file. Hub shows it and never acts on it.
public struct StatusReport: Sendable, Equatable {
    public static let schemaPrefix = "hub-status/1"
    /// Hub posts this distributed notification to ask running apps to report again.
    public static let requestNotification = "com.matejgerek.hub.status.request"

    public var id: String
    public var reported: Date?
    /// Permission type (as in the manifest) -> state. A type that is left out counts as `unknown`.
    public var permissions: [String: PermissionState]

    public init(id: String, reported: Date? = Date(), permissions: [String: PermissionState]) {
        self.id = id; self.reported = reported; self.permissions = permissions
    }
}

extension StatusReport: Codable {
    private enum CodingKeys: String, CodingKey { case schema, id, reported, permissions }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let schema = try c.decode(String.self, forKey: .schema)
        guard schema == Self.schemaPrefix || schema.hasPrefix(Self.schemaPrefix + ".") else {
            throw DecodingError.dataCorruptedError(forKey: .schema, in: c, debugDescription: "unknown status format")
        }
        id = try c.decode(String.self, forKey: .id)
        reported = try? c.decodeIfPresent(Date.self, forKey: .reported)
        // A state this Hub does not know is dropped, not an error.
        permissions = (try c.decodeIfPresent([String: String].self, forKey: .permissions) ?? [:])
            .compactMapValues(PermissionState.init(rawValue:))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Self.schemaPrefix, forKey: .schema)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(reported, forKey: .reported)
        try c.encode(permissions.mapValues(\.rawValue), forKey: .permissions)
    }
}

/// The folder of status reports, one `<id>.json` per app.
public struct StatusReportStore: Sendable {
    static let maxSize = 16 * 1024

    public let directory: URL

    /// Creates the folder: its presence is how an app knows Hub is there to read a report.
    public init(directory: URL) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// The app's report, or nil when there is none or it is not a small, regular, valid file
    /// about that app.
    public func load(_ id: String) -> StatusReport? {
        guard let url = url(for: id),
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= Self.maxSize,
              let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let report = try? decoder.decode(StatusReport.self, from: data), report.id == id else { return nil }
        return report
    }

    public func write(_ report: StatusReport) throws {
        guard let url = url(for: report.id) else { throw HubError.fileOperation("\"\(report.id)\" is not a valid app id") }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(report).write(to: url, options: .atomic)
    }

    public func remove(_ id: String) {
        guard let url = url(for: id) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Ids are limited to reverse-DNS characters, so the file name cannot leave the folder.
    private func url(for id: String) -> URL? {
        guard CodeSignature.isValidIdentifier(id) else { return nil }
        return directory.appendingPathComponent(id + ".json", isDirectory: false)
    }
}

/// Calls `onChange` whenever an entry of a folder is added, replaced or removed.
final class DirectoryWatcher: Sendable {
    private let source: any DispatchSourceFileSystemObject

    init?(_ directory: URL, onChange: @escaping @Sendable () -> Void) {
        let fd = open(directory.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: .write, queue: DispatchQueue(label: "hub.status.watch"))
        source.setEventHandler(handler: onChange)
        source.setCancelHandler { close(fd) }
        source.resume()
    }

    deinit { source.cancel() }
}
