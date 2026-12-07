import AppKit
import HubCore
import SwiftUI

/// Sidebar, app list and the always-visible detail pane, plus the window's toolbar and dialogs.
struct ContentView: View {
    @Environment(HubModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 260)
        } content: {
            AppListView()
                .navigationSplitViewColumnWidth(min: 250, ideal: 290, max: 400)
        } detail: {
            Group {
                if let app = model.selectedApp {
                    // A fresh view per app: switching apps is instant, and the detail pane's
                    // animations only play for changes to the app already on screen.
                    AppDetailView(app: app)
                        .id(app.id)
                } else if model.hasSnapshot && !model.snapshot.apps.isEmpty {
                    ContentUnavailableView("No App Selected", systemImage: "square.grid.2x2")
                }
            }
            .navigationSplitViewColumnWidth(min: 420, ideal: 520)
        }
        .navigationTitle(model.listTitle)
        .navigationSubtitle(model.lastCheckText)
        .searchable(text: $model.searchText, prompt: "Search apps")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { model.refresh() } label: {
                    Label("Check Now", systemImage: "arrow.clockwise")
                        .symbolEffect(.rotate, options: .repeat(.continuous), isActive: model.snapshot.isChecking)
                }
                .help("Check for updates now")
                .disabled(model.snapshot.isChecking)
            }
        }
        .confirmationDialog(
            moveTitle, isPresented: model.isPresented(\.pendingMove), titleVisibility: .visible,
            presenting: model.pendingMove
        ) { app in
            Button("Install and Move Old Copy to Trash") { model.install(app.id, removeOldCopy: true) }
            Button("Install and Keep Old Copy") { model.install(app.id, removeOldCopy: false) }
            Button("Cancel", role: .cancel) {}
        } message: { app in
            let folder = app.installed?.path.deletingLastPathComponent().abbreviatedPath ?? "another folder"
            Text("\(app.name) is installed in \(folder). Hub will install it to /Applications and move the old copy to the Trash.")
        }
        .confirmationDialog(
            uninstallTitle, isPresented: model.isPresented(\.pendingUninstall), titleVisibility: .visible,
            presenting: model.pendingUninstall
        ) { app in
            if app.dataPaths.isEmpty {
                Button("Uninstall", role: .destructive) { model.uninstall(app, removeData: false) }
            } else {
                Button("Uninstall and Remove Data", role: .destructive) { model.uninstall(app, removeData: true) }
                Button("Uninstall and Keep Data") { model.uninstall(app, removeData: false) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { app in
            if app.dataPaths.isEmpty {
                Text("\(app.name) will quit and move to the Trash.")
            } else {
                Text("\(app.name) will quit and move to the Trash. Its data can go to the Trash too:\n\n"
                     + app.dataPaths.joined(separator: "\n"))
            }
        }
        .alert(model.alert?.title ?? "", isPresented: model.isPresented(\.alert), presenting: model.alert) { _ in
            Button("OK") {}
        } message: { alert in
            Text(alert.message)
        }
        .onAppear { model.windowAppeared() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.windowActivated()
        }
    }

    private var moveTitle: String {
        model.pendingMove.map { "Install \($0.name) in /Applications?" } ?? ""
    }

    private var uninstallTitle: String {
        model.pendingUninstall.map { "Uninstall \($0.name)?" } ?? ""
    }
}

struct SidebarView: View {
    @Environment(HubModel.self) private var model

    var body: some View {
        @Bindable var model = model
        List(selection: $model.sidebar) {
            Section("Library") {
                Label("All apps", systemImage: "square.grid.2x2")
                    .tag(SidebarItem.all)
                Label("Installed", systemImage: "tray.and.arrow.down")
                    .tag(SidebarItem.installed)
                Label("Updates", systemImage: "arrow.down.circle")
                    .badge(model.snapshot.updateCount)
                    .tag(SidebarItem.updates)
            }
            if !model.snapshot.registries.isEmpty {
                Section("Registries") {
                    ForEach(model.snapshot.registries) { registry in
                        RegistryRow(registry: registry)
                            .tag(SidebarItem.registry(registry.url))
                    }
                }
            }
        }
    }
}

private struct RegistryRow: View {
    let registry: RegistryInfo

    var body: some View {
        Label {
            HStack {
                Text(registry.name)
                Spacer(minLength: 4)
                if let error = registry.error {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityLabel("Problem: \(error)")
                }
            }
        } icon: {
            Image(systemName: "shippingbox")
        }
        .help(registry.error ?? registry.url.absoluteString)
    }
}
