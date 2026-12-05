import AppKit
import HubCore
import SwiftUI

/// The window. Started by `main.swift` through `HubApp.main()`.
struct HubApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    // A plain property rather than @State: the app value is created once, and with only the
    // Command Line Tools the SwiftUI macro plugin behind @State is not available.
    private let model = HubModel(engine: AppRuntime.shared.engine)

    var body: some Scene {
        Window("Hub", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 860, minHeight: 520)
        }
        .defaultSize(width: 1000, height: 640)
        .commands {
            SidebarCommands()
            CommandGroup(replacing: .newItem) {
                Button("Check for Updates") { model.refresh() }
                    .keyboardShortcut("r")
                    .disabled(model.snapshot.isChecking)
                Button("Update All") { model.updateAll() }
                    .keyboardShortcut("u", modifiers: [.command, .shift])
                    .disabled(!model.canUpdateAll)
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
