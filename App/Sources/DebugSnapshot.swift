import AppKit

/// Development helper: when `SWIFTNVR_SNAPSHOT` is set to a file path, the app renders its
/// window to that PNG shortly after launch and quits. Used for visual review and docs.
/// `SWIFTNVR_ROUTE` / `SWIFTNVR_SETTINGS_PANEL` choose which screen to open first.
@MainActor
enum DebugSnapshot {
    static var path: String? {
        ProcessInfo.processInfo.environment["SWIFTNVR_SNAPSHOT"]
    }

    static func captureWindow(to path: String) {
        // Prefer an attached sheet (e.g. the camera editor) when one is open.
        let sheet = NSApp.windows.compactMap(\.attachedSheet).first(where: { $0.contentView != nil })
        guard let window = sheet ?? NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }),
              let view = window.contentView else { return }
        let bounds = view.bounds
        guard let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else { return }
        view.cacheDisplay(in: bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: URL(fileURLWithPath: path))
    }

    static func runIfRequested() {
        guard let path = path else { return }
        let delay = Double(ProcessInfo.processInfo.environment["SWIFTNVR_SNAPSHOT_DELAY"] ?? "") ?? 1.4
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            captureWindow(to: path)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                NSApp.terminate(nil)
            }
        }
    }
}
