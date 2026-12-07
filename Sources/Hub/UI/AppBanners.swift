import AppKit
import HubCore
import SwiftUI

/// Plain-language explanations for the states that need the user's attention.
struct AppBanners: View {
    let app: AppEntry
    @Environment(HubModel.self) private var model

    private static let privacySettings = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles")!

    var body: some View {
        if let error = app.lastError {
            if error.isPermissionProblem {
                Banner(tone: .warning, symbol: "lock.trianglebadge.exclamationmark",
                       title: "macOS stopped Hub from changing \(app.name)",
                       message: "\(error.message)\n\nTurn on Hub under App Management in Privacy & Security, then try again.") {
                    Button("Open Privacy & Security") { NSWorkspace.shared.open(Self.privacySettings) }
                }
            } else {
                Banner(tone: .critical, symbol: "xmark.octagon.fill",
                       title: app.installed == nil ? "\(app.name) could not be installed" : "\(app.name) could not be updated",
                       message: error.message) {
                    Button("Try Again") { model.requestInstall(app) }
                        .disabled(app.isBusy)
                }
            }
        }

        switch app.status {
        case .signerChanged:
            Banner(tone: .warning, symbol: "exclamationmark.shield.fill",
                   title: "Updates are paused",
                   message: "The registry now names a different signer for \(app.name) than the one this copy was installed with. Hub will not update it until you confirm that you trust the new signer.") {
                Button("Trust New Signer") { model.confirmSigner(app.id) }
            }
        case .unsupported(let reason):
            Banner(tone: .info, symbol: "nosign", title: "Hub cannot install this app", message: reason)
        case .unavailable(let reason):
            Banner(tone: .warning, symbol: "exclamationmark.triangle.fill",
                   title: "This app is unavailable",
                   message: "Hub could not load its details from the registry. \(reason)")
        case .delisted:
            Banner(tone: .info, symbol: "archivebox",
                   title: "No longer in the registry",
                   message: "\(app.name) was removed from its registry, so Hub will not update it anymore. You can keep using this copy or uninstall it.") {
                if !app.isSelf {
                    Button("Uninstall…") { model.pendingUninstall = app }
                        .disabled(app.isBusy)
                }
            }
        default:
            EmptyView()
        }

        if let installed = app.installed, !installed.signerMatches, app.status == .updateAvailable {
            Banner(tone: .info, symbol: "signature",
                   title: "This copy was signed differently",
                   message: "After Hub updates \(app.name), it will ask for its permissions once more.")
        }
    }
}

struct Banner<Actions: View>: View {
    enum Tone { case critical, warning, info }

    let tone: Tone
    let symbol: String
    let title: String
    let message: String
    @ViewBuilder var actions: Actions
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var color: Color {
        switch tone {
        case .critical: return .red
        case .warning: return .orange
        case .info: return .accentColor
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(color)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(message)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if Actions.self != EmptyView.self {
                    HStack { actions }.padding(.top, 6)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(color.opacity(0.1), in: shape)
        .overlay(shape.strokeBorder(color.opacity(0.3)))
        .accessibilityElement(children: .contain)
        .transition(Motion.appear(reduceMotion: reduceMotion))
    }
}

extension Banner where Actions == EmptyView {
    init(tone: Tone, symbol: String, title: String, message: String) {
        self.init(tone: tone, symbol: symbol, title: title, message: message) { EmptyView() }
    }
}
