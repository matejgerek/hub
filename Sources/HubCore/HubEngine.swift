import Foundation

/// The interface between the window and the engine. `LiveHubEngine` is the real one;
/// the window can also run against a fake that implements this protocol.
///
/// The engine owns all state. The UI subscribes to `snapshots()` and renders what arrives;
/// commands return when the work is finished and throw `HubError` on failure. Progress and
/// results also show up in the snapshot stream (`AppEntry.activity`, `status`, `lastError`).
public protocol HubEngine: AnyObject, Sendable {
    /// Yields the current snapshot immediately, then a new one after every change.
    func snapshots() async -> AsyncStream<HubSnapshot>

    /// Fetch registries and manifests and reconcile with what is on disk ("Check now").
    func refresh() async

    /// Install the app, or update it when it is already installed.
    @discardableResult
    func install(_ id: String, options: InstallOptions) async throws -> InstallOutcome

    /// Quit the app, move it to the Trash and reset its privacy grants.
    /// With `removeData` the manifest's `uninstall.data` paths go to the Trash too.
    func uninstall(_ id: String, removeData: Bool) async throws

    /// Per-app "Update automatically" switch.
    func setAutoUpdate(_ id: String, enabled: Bool) async

    /// Accept the registry's new signer for an app in `.signerChanged`.
    func confirmSigner(_ id: String) async

    /// Ask running apps to report their permissions again. New reports arrive through `snapshots()`.
    func requestStatusReports() async

    /// Launch the installed app.
    func open(_ id: String) async
}

public extension HubEngine {
    @discardableResult
    func install(_ id: String) async throws -> InstallOutcome {
        try await install(id, options: InstallOptions())
    }
}
