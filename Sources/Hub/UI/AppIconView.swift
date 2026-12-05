import AppKit
import HubCore
import Observation
import SwiftUI

/// The installed bundle's icon, else the manifest's icon, else a lettered placeholder.
struct AppIconView: View {
    let app: AppEntry
    let size: CGFloat

    var body: some View {
        Group {
            if let image = IconStore.shared.icon(for: app) {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
            } else {
                placeholder
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .task(id: app.iconURL) {
            if let url = app.iconURL { await IconStore.shared.loadRemoteIcon(at: url) }
        }
    }

    /// Sized like the artwork inside a real macOS icon, which leaves a margin around the shape.
    private var placeholder: some View {
        let palette: [Color] = [.blue, .indigo, .purple, .pink, .orange, .teal, .green, .cyan]
        let tint = palette[app.id.unicodeScalars.reduce(0) { $0 + Int($1.value) } % palette.count]
        return RoundedRectangle(cornerRadius: size * 0.19, style: .continuous)
            .fill(tint.gradient)
            .overlay {
                Text(app.name.prefix(1).uppercased())
                    .font(.system(size: size * 0.42, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
            }
            .padding(size * 0.09)
    }
}

/// In-memory icon cache, keyed by file path or remote URL. Views redraw when a download lands.
@MainActor @Observable
final class IconStore {
    static let shared = IconStore()
    private var remote: [URL: NSImage] = [:]
    @ObservationIgnored private var installed: [URL: NSImage] = [:]
    @ObservationIgnored private var loading: Set<URL> = []

    func icon(for app: AppEntry) -> NSImage? {
        installedIcon(for: app) ?? app.iconURL.flatMap { remote[$0] }
    }

    private func installedIcon(for app: AppEntry) -> NSImage? {
        guard let path = app.installed?.path else { return nil }
        if let cached = installed[path] { return cached }
        guard FileManager.default.fileExists(atPath: path.path) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: path.path)
        installed[path] = icon
        return icon
    }

    func loadRemoteIcon(at url: URL) async {
        guard remote[url] == nil, loading.insert(url).inserted else { return }
        defer { loading.remove(url) }
        if let (data, _) = try? await URLSession.shared.data(from: url), let image = NSImage(data: data) {
            remote[url] = image
        }
    }
}
