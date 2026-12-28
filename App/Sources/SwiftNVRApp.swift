import AppKit
import SwiftUI
import SwiftNVRKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Closing the window keeps cameras, detection and recording running in the background
    /// (accessible from the menu bar icon).
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag, let window = sender.windows.first(where: { $0.canBecomeMain }) {
            window.makeKeyAndOrderFront(nil)
        }
        return true
    }
}

@main
struct SwiftNVRApp: App {
    @State private var model = AppModel()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("SwiftNVR", id: "main") {
            RootView()
                .environment(model)
                .frame(minWidth: 1120, minHeight: 740)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1440, height: 900)
        .defaultLaunchBehavior(.presented)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }

        MenuBarExtra {
            MenuBarMenuView()
                .environment(model)
        } label: {
            Label("SwiftNVR", systemImage: "video.fill")
        }
        .menuBarExtraStyle(.menu)
    }
}

/// Menu shown from the SwiftNVR icon in the system menu bar.
struct MenuBarMenuView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text("\(model.liveCameraCount) of \(model.cameras.count) cameras live")
        Text("\(model.eventsTodayCount) event\(model.eventsTodayCount == 1 ? "" : "s") today")
        Text("CPU \(model.menuBarCPU ?? "—") · RAM \(model.menuBarMemory ?? "—")")
        Divider()
        Button("Open SwiftNVR") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Divider()
        Toggle("Launch at login", isOn: Binding(
            get: { model.launchAtLogin },
            set: { model.setLaunchAtLogin($0) }
        ))
        Divider()
        Button("Quit SwiftNVR") {
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q")
    }
}
