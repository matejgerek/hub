import Foundation
import HubCore

/// What the main button of an app does.
enum PrimaryAction {
    case install, update, open

    var title: String {
        switch self {
        case .install: return "Install"
        case .update: return "Update"
        case .open: return "Open"
        }
    }
}

/// Plain-language text for the list and the detail pane.
extension AppEntry {
    var primaryAction: PrimaryAction? {
        switch status {
        case .notInstalled: return .install
        case .updateAvailable: return .update
        default: return installed != nil && !isSelf ? .open : nil
        }
    }

    var isBusy: Bool { activity != nil }

    var activityText: String? {
        switch activity {
        case .downloading(let fraction): return "Downloading \(Int((fraction * 100).rounded()))%"
        case .verifying: return "Verifying…"
        case .installing: return installed == nil ? "Installing…" : "Updating…"
        case .uninstalling: return "Uninstalling…"
        case nil: return nil
        }
    }

    /// The second line of a list row.
    var statusLine: String {
        if let activityText { return activityText }
        if lastError != nil { return installed == nil ? "Install failed" : "Update failed" }
        switch status {
        case .notInstalled: return "Not installed"
        case .upToDate: return "Up to date · \(installed?.version ?? latestVersion ?? "")"
        case .updateAvailable: return "\(installed?.version ?? "?") → \(latestVersion ?? "?")"
        case .delisted: return installed.map { "Version \($0.version)" } ?? "Not in a registry"
        case .unsupported(let reason): return reason
        case .signerChanged: return "Updates paused · new signer"
        case .unavailable: return "Unavailable"
        }
    }

    /// Something is wrong that the user should look at.
    var needsAttention: Bool {
        if lastError != nil || status == .signerChanged { return true }
        if case .unavailable = status { return true }
        return false
    }

    /// A muted trailing label for entries Hub will not act on.
    var mutedLabel: String? {
        switch status {
        case .delisted: return "Delisted"
        case .unsupported: return "Unsupported"
        default: return nil
        }
    }

    var sourceText: String {
        let hosts = [registry?.host(), homepage?.host()].compactMap { $0 }
        if hosts.contains(where: { $0.contains("github") }) { return "GitHub Releases" }
        guard let host = homepage?.host() ?? registry?.host() else { return "Unknown" }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    var kindText: String { kind == Manifest.kindMacApp ? "Native macOS" : kind }

    /// Release notes as bullet lines: one per non-empty line, without a leading "- " or "* ".
    var noteLines: [String] {
        (notes ?? "").split(whereSeparator: \.isNewline).compactMap { raw in
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("- ") || line.hasPrefix("* ") { line.removeFirst(2) }
            return line.isEmpty ? nil : line
        }
    }
}

extension URL {
    /// The path with the home folder written as `~`.
    var abbreviatedPath: String { (path as NSString).abbreviatingWithTildeInPath }
}
