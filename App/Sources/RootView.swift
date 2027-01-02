import AppKit
import SwiftUI
import SwiftNVRKit

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            if model.route == .onboarding {
                OnboardingScreen()
            } else {
                HStack(spacing: 0) {
                    SidebarView()
                    MainArea()
                }
            }

            if let cameraID = model.fullscreenCameraID, let camera = model.camera(withID: cameraID) {
                FullScreenCameraView(camera: camera)
                    .transition(.opacity)
                    .zIndex(10)
            }
        }
        .animation(.easeInOut(duration: 0.18), value: model.fullscreenCameraID)
        .preferredColorScheme(model.preferredColorScheme)
        .font(.system(size: 13))
        .foregroundStyle(Theme.text)
        .sheet(
            isPresented: Binding(
                get: { model.editingCameraID != nil },
                set: { if !$0 { model.editingCameraID = nil } }
            )
        ) {
            if let cameraID = model.editingCameraID {
                CameraEditorView(cameraID: cameraID)
                    .environment(model)
            }
        }
        .sheet(
            isPresented: Binding(
                get: { model.detailEventID != nil },
                set: { if !$0 { model.detailEventID = nil } }
            )
        ) {
            if let event = model.detailEvent {
                EventDetailSheet(event: event)
                    .environment(model)
            }
        }
        .onAppear {
            DebugSnapshot.runIfRequested()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            model.shutdown()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            model.windowVisible = true
            model.windowOnScreen = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            model.windowVisible = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            guard let window = note.object as? NSWindow, !window.isSheet, window.canBecomeMain else { return }
            model.windowVisible = false
            model.windowOnScreen = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didMiniaturizeNotification)) { note in
            guard let window = note.object as? NSWindow, !window.isSheet, window.canBecomeMain else { return }
            model.windowOnScreen = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didDeminiaturizeNotification)) { note in
            guard let window = note.object as? NSWindow, !window.isSheet, window.canBecomeMain else { return }
            model.windowOnScreen = !NSApp.isHidden
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didHideNotification)) { _ in
            model.windowOnScreen = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didUnhideNotification)) { _ in
            model.windowOnScreen = NSApp.windows.contains {
                $0.canBecomeMain && !$0.isSheet && $0.isVisible && !$0.isMiniaturized
            }
        }
    }
}

struct MainArea: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ZStack {
            Theme.window
            RadialGradient(
                colors: [Theme.blue.opacity(0.10), .clear],
                center: UnitPoint(x: 0.9, y: -0.05),
                startRadius: 0,
                endRadius: 560
            )
            switch model.route {
            case .live:
                LiveScreen()
            case .camera(let id):
                CameraScreen(cameraID: id)
                    // Give each camera its own viewer/player state. Without this, switching
                    // cameras reuses the previous camera's ViewerModel and its playback item.
                    .id(id)
            case .inbox:
                InboxScreen()
            case .history:
                HistoryScreen()
            case .settings:
                SettingsScreen()
            case .onboarding:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
