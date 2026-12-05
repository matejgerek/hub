import AppKit
import HubCore
import Observation
import SwiftUI

enum SidebarItem: Hashable {
    case all, installed, updates
    case registry(URL)
}

struct AlertMessage: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

/// Window state: the latest engine snapshot plus what the user selected. Commands go to the engine.
@MainActor @Observable
final class HubModel {
    let engine: any HubEngine

    private(set) var snapshot = HubSnapshot()
    private(set) var hasSnapshot = false
    /// Ticks every 30 seconds so relative times ("Checked 2 min ago") stay current.
    private(set) var now = Date()
    private(set) var isUpdatingAll = false

    var sidebar: SidebarItem? = .all { didSet { ensureSelection() } }
    var searchText = "" { didSet { ensureSelection() } }
    var selection: String?
    var pendingMove: AppEntry?
    var pendingUninstall: AppEntry?
    var alert: AlertMessage?

    @ObservationIgnored private var lastRefreshRequest: Date?
    @ObservationIgnored private var didAppear = false

    init(engine: any HubEngine) {
        self.engine = engine
        Task { [weak self] in
            for await snapshot in await engine.snapshots() {
                guard let self else { return }
                self.apply(snapshot)
            }
        }
        Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(30))
                guard let self else { return }
                self.now = Date()
            }
        }
        refresh()
    }

    // MARK: Derived state

    /// The apps in the list: the sidebar filter plus the search text.
    var apps: [AppEntry] {
        let filtered: [AppEntry]
        switch sidebar ?? .all {
        case .all: filtered = snapshot.apps
        case .installed: filtered = snapshot.apps.filter { $0.installed != nil }
        case .updates: filtered = snapshot.apps.filter { $0.status == .updateAvailable }
        case .registry(let url): filtered = snapshot.apps.filter { $0.registry == url }
        }
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return filtered }
        return filtered.filter {
            $0.name.localizedCaseInsensitiveContains(query) || $0.summary.localizedCaseInsensitiveContains(query)
        }
    }

    var selectedApp: AppEntry? { selection.flatMap(app) }

    var listTitle: String {
        switch sidebar ?? .all {
        case .all: return "All apps"
        case .installed: return "Installed"
        case .updates: return "Updates"
        case .registry(let url): return snapshot.registries.first { $0.url == url }?.name ?? "Registry"
        }
    }

    var lastCheckText: String {
        if snapshot.isChecking { return "Checking…" }
        guard let last = snapshot.lastCheck else { return "Never checked" }
        let seconds = now.timeIntervalSince(last)
        switch seconds {
        case ..<60: return "Checked just now"
        case ..<3600: return "Checked \(Int(seconds / 60)) min ago"
        case ..<86_400: return "Checked \(Int(seconds / 3600)) hr ago"
        default: return "Checked " + last.formatted(date: .abbreviated, time: .shortened)
        }
    }

    /// Apps "Update All" handles: those that need no confirmation first.
    var updatableApps: [AppEntry] {
        snapshot.apps.filter { $0.status == .updateAvailable && $0.installed?.needsMove != true && $0.activity == nil }
    }

    var canUpdateAll: Bool { !isUpdatingAll && !updatableApps.isEmpty }

    func app(_ id: String) -> AppEntry? { snapshot.apps.first { $0.id == id } }

    /// A Bool binding that is true while an optional model property holds a value (for dialogs).
    func isPresented<T>(_ keyPath: ReferenceWritableKeyPath<HubModel, T?>) -> Binding<Bool> {
        Binding(get: { self[keyPath: keyPath] != nil }, set: { if !$0 { self[keyPath: keyPath] = nil } })
    }

    // MARK: Lifecycle

    func windowAppeared() {
        guard !didAppear else { return }
        didAppear = true
        AppRuntime.shared.windowDidAppear()
        requestStatusReports()
    }

    func refresh() {
        lastRefreshRequest = Date()
        Task { await engine.refresh() }
    }

    /// On activation: the user may be back from System Settings, so ask the apps for their
    /// permissions again. The background agent may have changed things too.
    func windowActivated() {
        requestStatusReports()
        refreshIfStale()
    }

    private func requestStatusReports() {
        Task { await engine.requestStatusReports() }
        AppRuntime.shared.reportOwnStatus()
    }

    private func refreshIfStale() {
        let last = [snapshot.lastCheck, lastRefreshRequest].compactMap { $0 }.max()
        guard !snapshot.isChecking, last.map({ Date().timeIntervalSince($0) > 600 }) ?? true else { return }
        refresh()
    }

    private func apply(_ snapshot: HubSnapshot) {
        self.snapshot = snapshot
        hasSnapshot = true
        now = Date()
        ensureSelection()
    }

    private func ensureSelection() {
        let visible = apps
        if let selection, visible.contains(where: { $0.id == selection }) { return }
        selection = visible.first?.id
    }

    // MARK: Commands

    /// Install or update, asking first when the old copy has to move to /Applications.
    func requestInstall(_ app: AppEntry) {
        if app.installed?.needsMove == true {
            pendingMove = app
        } else {
            install(app.id, removeOldCopy: true)
        }
    }

    func install(_ id: String, removeOldCopy: Bool) {
        Task {
            let outcome = await performInstall(id, options: InstallOptions(removeOldCopy: removeOldCopy))
            if outcome?.replacedSelf == true { AppRuntime.shared.relaunchAfterSelfUpdate() }
        }
    }

    /// Updates every app that needs no confirmation, one after another. Hub itself goes last,
    /// because replacing it ends with a relaunch.
    func updateAll() {
        guard canUpdateAll else { return }
        let apps = updatableApps
        let ids = (apps.filter { !$0.isSelf } + apps.filter(\.isSelf)).map(\.id)
        isUpdatingAll = true
        Task {
            var replacedSelf = false
            for id in ids where app(id)?.status == .updateAvailable {
                if let outcome = await performInstall(id, options: InstallOptions()), outcome.replacedSelf {
                    replacedSelf = true
                }
            }
            isUpdatingAll = false
            if replacedSelf { AppRuntime.shared.relaunchAfterSelfUpdate() }
        }
    }

    private func performInstall(_ id: String, options: InstallOptions) async -> InstallOutcome? {
        do {
            return try await engine.install(id, options: options)
        } catch {
            // The engine records install failures in `lastError`, which the detail pane shows as a
            // banner. Give that snapshot a moment to arrive, then alert only about failures it lacks.
            try? await Task.sleep(for: .milliseconds(300))
            if app(id)?.lastError == nil {
                let name = app(id)?.name ?? id
                alert = AlertMessage(title: "Could not install \(name)", message: error.localizedDescription)
            }
            return nil
        }
    }

    func uninstall(_ app: AppEntry, removeData: Bool) {
        Task {
            do {
                try await engine.uninstall(app.id, removeData: removeData)
            } catch {
                alert = AlertMessage(title: "Could not uninstall \(app.name)", message: error.localizedDescription)
            }
        }
    }

    func open(_ id: String) { Task { await engine.open(id) } }
    func setAutoUpdate(_ id: String, enabled: Bool) { Task { await engine.setAutoUpdate(id, enabled: enabled) } }
    func confirmSigner(_ id: String) { Task { await engine.confirmSigner(id) } }
}
