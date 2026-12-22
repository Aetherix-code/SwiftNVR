import Foundation
import Observation
import SwiftUI
import SwiftNVRKit

enum Route: Hashable {
    case live
    case camera(String)
    case inbox
    case history
    case ask
    case settings
    case onboarding
}

enum SettingsPanel: String, CaseIterable, Identifiable {
    case detection, cameras, recording, zones, access

    var id: String { rawValue }

    var title: String {
        switch self {
        case .detection: "Detection"
        case .cameras: "Cameras"
        case .recording: "Recording & Storage"
        case .zones: "Zones & Masks"
        case .access: "Access & Pairing"
        }
    }

    var icon: String {
        switch self {
        case .detection: "sparkles"
        case .cameras: "video"
        case .recording: "internaldrive"
        case .zones: "pentagon"
        case .access: "key"
        }
    }
}

/// The app's single source of truth. State lives in SQLite via `SwiftNVRKit`;
/// views read and mutate it through this model, and every change is persisted immediately.
@MainActor
@Observable
final class AppModel {
    private let database: AppDatabase

    var cameras: [Camera] = []
    var events: [DetectionEvent] = []
    var settings = AppSettings()

    var route: Route = .live
    var settingsPanel: SettingsPanel = .detection
    var inboxFilter: String = "All"
    var selectedEventID: String?
    var errorMessage: String?

    init() {
        var loaded: AppDatabase
        var loadError: String?
        do {
            if ProcessInfo.processInfo.environment["SWIFTNVR_IN_MEMORY"] == "1" {
                loaded = try AppDatabase(inMemory: true)
            } else {
                loaded = try AppDatabase(path: AppPaths.databaseURL().path)
            }
        } catch {
            loadError = "Couldn't open the local database, so sample data is shown: \(error.localizedDescription)"
            loaded = try! AppDatabase(inMemory: true)
        }
        self.database = loaded
        self.errorMessage = loadError
        reload()

        // Optional deep link for development, screenshots and UI tests.
        let env = ProcessInfo.processInfo.environment
        if let value = env["SWIFTNVR_ROUTE"] {
            switch value {
            case "inbox": route = .inbox
            case "history": route = .history
            case "ask": route = .ask
            case "settings": route = .settings
            case "onboarding": route = .onboarding
            default:
                if value.hasPrefix("camera:") {
                    route = .camera(String(value.dropFirst("camera:".count)))
                }
            }
        }
        if let panelValue = env["SWIFTNVR_SETTINGS_PANEL"], let panel = SettingsPanel(rawValue: panelValue) {
            settingsPanel = panel
        }
    }

    // MARK: - Loading

    func reload() {
        do {
            cameras = try database.fetchCameras()
            events = try database.fetchEvents()
            settings = try database.settings()
            if selectedEventID == nil {
                selectedEventID = events.first?.id
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Derived state

    var unreviewedCount: Int {
        events.filter { !$0.reviewed }.count
    }

    var selectedEvent: DetectionEvent? {
        events.first { $0.id == selectedEventID } ?? events.first
    }

    var filteredEvents: [DetectionEvent] {
        switch inboxFilter {
        case "People": events.filter { $0.objectClass == .person }
        case "Animals": events.filter { $0.objectClass == .animal }
        case "Faces": events.filter { $0.objectClass == .face }
        case "Text": events.filter { $0.objectClass == .text }
        default: events
        }
    }

    func events(forCamera name: String) -> [DetectionEvent] {
        events.filter { $0.cameraName == name }
    }

    func camera(withID id: String) -> Camera? {
        cameras.first { $0.id == id }
    }

    var recordingCameraCount: Int {
        cameras.filter { $0.isRecording }.count
    }

    // MARK: - Navigation

    func openCamera(_ id: String) {
        route = .camera(id)
    }

    func openSettings(_ panel: SettingsPanel) {
        settingsPanel = panel
        route = .settings
    }

    // MARK: - Camera mutations

    func toggleRecording(for id: String) {
        mutateCamera(id) { $0.isRecording.toggle() }
    }

    func toggleDetecting(for id: String) {
        mutateCamera(id) { $0.isDetecting.toggle() }
    }

    func toggleNotify(for id: String) {
        mutateCamera(id) { $0.notify.toggle() }
    }

    private func mutateCamera(_ id: String, _ change: (inout Camera) -> Void) {
        guard let index = cameras.firstIndex(where: { $0.id == id }) else { return }
        change(&cameras[index])
        persistCamera(at: index)
    }

    func setCameraNotify(_ id: String, _ value: Bool) {
        mutateCamera(id) { $0.notify = value }
    }

    func setCameraRecordMode(_ id: String, _ mode: RecordMode) {
        mutateCamera(id) { $0.recordMode = mode }
    }

    func cameraBinding<Value>(_ id: String, _ keyPath: WritableKeyPath<Camera, Value>) -> Binding<Value> {
        Binding(
            get: { self.camera(withID: id)?[keyPath: keyPath] ?? self.cameras[0][keyPath: keyPath] },
            set: { newValue in
                guard let index = self.cameras.firstIndex(where: { $0.id == id }) else { return }
                self.cameras[index][keyPath: keyPath] = newValue
                self.persistCamera(at: index)
            }
        )
    }

    private func persistCamera(at index: Int) {
        do {
            try database.saveCamera(cameras[index])
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Event mutations

    func toggleReviewed(_ eventID: String) {
        guard let index = events.firstIndex(where: { $0.id == eventID }) else { return }
        events[index].reviewed.toggle()
        do {
            try database.saveEvent(events[index])
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Settings

    func saveSettings() {
        do {
            try database.saveSettings(settings)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func toggleObject(_ object: ObjectClass) {
        settings.toggleObject(object)
        saveSettings()
    }

    func setDetectionFPS(_ fps: Int) {
        settings.detectionFPS = fps
        saveSettings()
    }

    func settingsBinding<Value>(_ keyPath: WritableKeyPath<AppSettings, Value>) -> Binding<Value> {
        Binding(
            get: { self.settings[keyPath: keyPath] },
            set: { newValue in
                self.settings[keyPath: keyPath] = newValue
                self.saveSettings()
            }
        )
    }
}
