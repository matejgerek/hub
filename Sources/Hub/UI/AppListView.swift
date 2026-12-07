import HubCore
import SwiftUI

struct AppListView: View {
    @Environment(HubModel.self) private var model

    var body: some View {
        @Bindable var model = model
        List(model.apps, selection: $model.selection) { app in
            AppRow(app: app)
        }
        .overlay { emptyState }
        .toolbar {
            if !model.updatableApps.isEmpty {
                ToolbarItem {
                    Button("Update All") { model.updateAll() }
                        .disabled(!model.canUpdateAll)
                        .help("Update every app with an update available")
                }
            }
        }
    }

    @ViewBuilder private var emptyState: some View {
        if model.apps.isEmpty {
            if !model.searchText.isEmpty {
                ContentUnavailableView.search(text: model.searchText)
            } else if model.snapshot.apps.isEmpty && (model.snapshot.isChecking || !model.hasSnapshot) {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Looking for apps…").foregroundStyle(.secondary)
                }
            } else {
                switch model.sidebar ?? .all {
                case .updates:
                    ContentUnavailableView("No Updates", systemImage: "checkmark.circle",
                                           description: Text("Everything is up to date."))
                case .installed:
                    ContentUnavailableView("No Apps Installed", systemImage: "tray",
                                           description: Text("Nothing installed yet."))
                case .registry(let url):
                    if let error = model.snapshot.registries.first(where: { $0.url == url })?.error {
                        ContentUnavailableView("Registry Unavailable", systemImage: "exclamationmark.triangle",
                                               description: Text(error))
                    } else {
                        ContentUnavailableView("No Apps", systemImage: "shippingbox",
                                               description: Text("This registry lists no apps."))
                    }
                case .all:
                    ContentUnavailableView("No Apps", systemImage: "square.grid.2x2",
                                           description: Text("Your registries list no apps yet."))
                }
            }
        }
    }
}

private struct AppRow: View {
    let app: AppEntry

    var body: some View {
        HStack(spacing: 10) {
            AppIconView(app: app, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                Text(app.statusLine)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .monospacedDigit()
            }
            Spacer(minLength: 6)
            // Inserted and removed views fade by default, so animating the swap is enough.
            trailing
                .animation(Motion.easeOut(0.15), value: trailingKind)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    private enum TrailingKind { case progress, spinner, attention, update, label, none }

    /// Which indicator shows, so swapping one for another fades without animating the progress itself.
    private var trailingKind: TrailingKind {
        if let activity = app.activity {
            if case .downloading = activity { return .progress }
            return .spinner
        }
        if app.needsAttention { return .attention }
        if app.status == .updateAvailable { return .update }
        return app.mutedLabel == nil ? .none : .label
    }

    @ViewBuilder private var trailing: some View {
        if let activity = app.activity {
            if case .downloading(let fraction) = activity {
                ProgressView(value: fraction).progressViewStyle(.circular).controlSize(.small)
                    .animation(Motion.progress, value: fraction)
            } else {
                ProgressView().controlSize(.small)
            }
        } else if app.needsAttention {
            Image(systemName: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
                .accessibilityLabel("Needs attention")
        } else if app.status == .updateAvailable {
            // The white ring keeps the dot visible on a selected (accent-colored) row.
            Circle()
                .fill(.tint)
                .strokeBorder(.white, lineWidth: 1.5)
                .frame(width: 10, height: 10)
                .accessibilityLabel("Update available")
        } else if let label = app.mutedLabel {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
