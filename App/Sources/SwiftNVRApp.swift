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

    /// The app icon rasterized at menu-bar size (18pt, 2x backing). A fresh
    /// `NSImage` with an explicit size is required — the bundle icon's
    /// intrinsic size is hundreds of points, and MenuBarExtra ignores
    /// SwiftUI sizing modifiers on its label.
    static let menuBarIcon: NSImage = {
        guard let source = NSApplication.shared.applicationIconImage,
              let cgImage = source.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return NSImage()
        }
        let pointSize: CGFloat = 18
        let pixelSize = Int(pointSize * 2)
        guard let context = CGContext(
            data: nil,
            width: pixelSize,
            height: pixelSize,
            bitsPerComponent: 8,
            bytesPerRow: pixelSize * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return source }
        context.interpolationQuality = .high
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
        guard let scaled = context.makeImage() else { return source }
        return NSImage(cgImage: scaled, size: NSSize(width: pointSize, height: pointSize))
    }()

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
            // Pre-scaled app icon: MenuBarExtra draws the label's image at its
            // intrinsic size, so `.resizable()`/`.frame()` are ignored there.
            Image(nsImage: Self.menuBarIcon)
                .accessibilityLabel("SwiftNVR")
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
        if case .available(let release) = model.updateStatus {
            Divider()
            Button {
                model.route = .settings
                model.settingsPanel = .general
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            } label: {
                Label("Update available — v\(release.version?.description ?? release.tagName)", systemImage: "arrow.down.circle")
            }
        }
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
