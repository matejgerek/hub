import AppKit
import HubCore
import SwiftUI

/// The inspector for the selected app.
struct AppDetailView: View {
    let app: AppEntry
    @Environment(HubModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) {
                        title
                        Spacer(minLength: 12)
                        AppActions(app: app)
                    }
                    VStack(alignment: .leading, spacing: 14) {
                        title
                        AppActions(app: app)
                    }
                }
                AppBanners(app: app)
                FactsStrip(app: app)
                if !app.noteLines.isEmpty { releaseNotes }
                if !app.permissions.isEmpty { permissions }
                if app.installed != nil || app.homepage != nil { details }
            }
            .padding(28)
            .animation(Motion.easeOut(), value: BannerState(app))
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var title: some View {
        HStack(spacing: 16) {
            AppIconView(app: app, size: 72)
            VStack(alignment: .leading, spacing: 3) {
                Text(app.name)
                    .font(.title.weight(.semibold))
                    .lineLimit(2)
                if !app.summary.isEmpty {
                    Text(app.summary)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
    }

    private var releaseNotes: some View {
        DetailSection("Release Notes") {
            VStack(alignment: .leading, spacing: 8) {
                if let version = app.latestVersion {
                    let date = app.released.map { " · " + $0.formatted(date: .abbreviated, time: .omitted) } ?? ""
                    Text("\(Text("Version \(version)").fontWeight(.semibold))\(Text(date).foregroundStyle(.secondary))")
                }
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(app.noteLines.enumerated()), id: \.offset) { _, line in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("•").foregroundStyle(.secondary)
                            Text(line).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .textSelection(.enabled)
            }
        }
    }

    private var permissions: some View {
        DetailSection("Permissions",
                      footer: "Hub cannot grant these. \(app.name) asks for each one the first time it needs it.") {
            Card {
                ForEach(app.permissions, id: \.self) { permission in
                    CardRow {
                        Image(systemName: permission.symbolName)
                            .font(.title3)
                            .foregroundStyle(.secondary)
                            .frame(width: 24)
                            .padding(.trailing, 4)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(permission.title).fontWeight(.medium)
                            if let reason = permission.reason {
                                Text(reason)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 8)
                        if let state = app.permissionStates[permission.type] {
                            PermissionStateLabel(state: state)
                                .help(state == .unknown ? unknownHelp : reportedHelp)
                        }
                        if let url = permission.settingsURL {
                            Button("Open Settings") { NSWorkspace.shared.open(url) }
                                .controlSize(.small)
                        }
                    }
                }
            }
        }
    }

    private var reportedHelp: String {
        guard let date = app.statusReported else { return "Reported by \(app.name)" }
        return "Reported by \(app.name), \(date.formatted(date: .abbreviated, time: .shortened))"
    }

    private var unknownHelp: String {
        "\(app.name) cannot tell whether this is granted. System Settings shows it."
    }

    private var details: some View {
        DetailSection("Details") {
            Card {
                if app.installed != nil {
                    CardRow {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Update automatically")
                            Text("Hub installs new versions in the background.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 12)
                        Toggle("Update automatically", isOn: Binding(
                            get: { app.autoUpdate }, set: { model.setAutoUpdate(app.id, enabled: $0) }))
                            .toggleStyle(.switch)
                            .labelsHidden()
                    }
                }
                if let homepage = app.homepage {
                    CardRow {
                        Text("Homepage")
                        Spacer(minLength: 12)
                        Link(homepage.host().map { $0 + homepage.path } ?? homepage.absoluteString,
                             destination: homepage)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                if let installed = app.installed {
                    CardRow {
                        Text("Location")
                        Spacer(minLength: 12)
                        Text(installed.path.abbreviatedPath)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([installed.path])
                        } label: {
                            Image(systemName: "arrow.forward.circle.fill")
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .help("Show in Finder")
                        .accessibilityLabel("Show in Finder")
                    }
                }
            }
        }
    }
}

/// What decides which banners show, so they animate in and out without animating anything else.
private struct BannerState: Equatable {
    let error: HubFailure?
    let status: AppStatus
    let signerMatches: Bool?

    init(_ app: AppEntry) {
        error = app.lastError
        status = app.status
        signerMatches = app.installed?.signerMatches
    }
}

/// Uninstall, Open and the primary button, right-aligned in the header.
private struct AppActions: View {
    let app: AppEntry
    @Environment(HubModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 8) {
            if app.installed != nil && !app.isSelf {
                Button("Uninstall", role: .destructive) { model.pendingUninstall = app }
                    .disabled(app.isBusy)
            }
            if app.primaryAction == .update && !app.isSelf {
                Button("Open") { model.open(app.id) }
            }
            if let busyText = app.activityText {
                primaryButton(busyText, prominent: app.primaryAction != .open) {}
                    .disabled(true)
                    .monospacedDigit()
            } else if let action = app.primaryAction {
                primaryButton(action.title, prominent: action != .open) {
                    if action == .open { model.open(app.id) } else { model.requestInstall(app) }
                }
            }
        }
        .controlSize(.large)
        .fixedSize()
        .contentTransition(reduceMotion ? .opacity : .numericText())
        .animation(Motion.easeOut(), value: app.activityText ?? app.primaryAction?.title)
    }

    @ViewBuilder
    private func primaryButton(_ title: String, prominent: Bool, action: @escaping () -> Void) -> some View {
        if prominent {
            Button(title, action: action).buttonStyle(.borderedProminent)
        } else {
            Button(title, action: action)
        }
    }
}

/// Installed version, latest version, source and type, side by side.
private struct FactsStrip: View {
    let app: AppEntry

    var body: some View {
        // One row of four when it fits, else two rows of two.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                installed; Divider(); latest; Divider(); source; Divider(); type
            }
            Grid(horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow { installed; Divider(); latest }
                Divider().gridCellColumns(3)
                GridRow { source; Divider(); type }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .modifier(CardBackground())
    }

    private var installed: some View { fact("Installed", app.installed?.version ?? "Not installed") }
    private var latest: some View { fact("Latest", app.latestVersion ?? "Unknown") }
    private var source: some View { fact("Source", app.sourceText) }
    private var type: some View { fact("Type", app.kindText) }

    private func fact(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .fontWeight(.semibold)
                .lineLimit(1)
                .fixedSize()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
    }
}

private struct DetailSection<Content: View>: View {
    let title: String
    var footer: String?
    @ViewBuilder var content: Content

    init(_ title: String, footer: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.footer = footer
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            content
            if let footer {
                Text(footer)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Grouped rows separated by dividers, like a System Settings group.
private struct Card<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            Group(subviews: content) { rows in
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    if index > 0 { Divider().padding(.leading, 14) }
                    row
                }
            }
        }
        .modifier(CardBackground())
    }
}

private struct CardRow<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 8) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
    }
}

struct CardBackground: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        content
            .background(.fill.quinary, in: shape)
            .overlay(shape.strokeBorder(.separator))
    }
}

/// Granted, not granted, not asked yet or impossible to check, as the app reported it.
private struct PermissionStateLabel: View {
    let state: PermissionState

    var body: some View {
        Label(title, systemImage: symbol)
            .font(.callout)
            .foregroundStyle(color)
            .padding(.trailing, 4)
    }

    private var title: String {
        switch state {
        case .granted: return "Granted"
        case .denied: return "Not granted"
        case .undetermined: return "Not asked yet"
        case .unknown: return "Can't check"
        }
    }

    private var symbol: String {
        switch state {
        case .granted: return "checkmark.circle.fill"
        case .denied: return "exclamationmark.triangle.fill"
        case .undetermined: return "circle.dashed"
        case .unknown: return "questionmark.circle"
        }
    }

    private var color: Color {
        switch state {
        case .granted: return .green
        case .denied: return .orange
        case .undetermined, .unknown: return .secondary
        }
    }
}

private extension Permission {
    var symbolName: String {
        switch type {
        case "accessibility": return "accessibility"
        case "audio-capture": return "waveform"
        case "local-network": return "network"
        case "microphone": return "mic"
        case "camera": return "camera"
        case "screen-recording": return "rectangle.dashed.badge.record"
        case "input-monitoring": return "keyboard"
        case "full-disk-access": return "internaldrive"
        case "automation": return "gearshape.2"
        case "bluetooth": return "dot.radiowaves.left.and.right"
        case "notifications": return "bell.badge"
        default: return "lock.shield"
        }
    }
}
