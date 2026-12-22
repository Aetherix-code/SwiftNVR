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

    // Live camera pipelines
    var liveFrames: [String: VideoFrame] = [:]
    var liveTracks: [String: [TrackedDetection]] = [:]
    var cameraStatus: [String: PipelineStatus] = [:]
    /// Camera currently being edited in the editor sheet, if any.
    var editingCameraID: String?

    @ObservationIgnored private var pipelines: [String: PipelineHandle] = [:]
    @ObservationIgnored private var openEvents: [String: [Int: OpenEvent]] = [:]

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

        if let editID = env["SWIFTNVR_EDIT_CAMERA"] {
            editingCameraID = editID
        }

        // Start pipelines for cameras with an RTSP source (none for the sample fixtures).
        startLivePipelines()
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
            // Apply changes to running pipelines without restarting them.
            for camera in cameras {
                if let handle = pipelines[camera.id] {
                    handle.pipeline.settings.update(effectiveSettings(for: camera))
                }
            }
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

    // MARK: - Live cameras

    /// Starts a pipeline for every camera that has an RTSP URL.
    func startLivePipelines() {
        for camera in cameras where camera.isLive {
            startPipeline(for: camera)
        }
    }

    private func startPipeline(for camera: Camera) {
        stopPipeline(for: camera.id)
        guard let url = try? RTSPURL(camera.rtspURL) else {
            cameraStatus[camera.id] = .failed("Invalid RTSP URL")
            return
        }
        let pipeline = CameraPipeline(name: camera.name, url: url, settings: effectiveSettings(for: camera))
        let task = Task { [weak self] in
            for await update in pipeline.updates() {
                guard let self else { break }
                self.handlePipelineUpdate(update, cameraID: camera.id)
            }
        }
        pipelines[camera.id] = PipelineHandle(pipeline: pipeline, task: task)
    }

    /// Stops a running pipeline and closes any events it still has open.
    func stopPipeline(for cameraID: String) {
        pipelines.removeValue(forKey: cameraID)?.task.cancel()
        finalizeOpenEvents(for: cameraID)
        liveFrames[cameraID] = nil
        liveTracks[cameraID] = nil
        cameraStatus[cameraID] = .idle
    }

    /// Adds a live RTSP camera, persists it and starts its pipeline. Throws if the URL is invalid.
    @discardableResult
    func addCamera(name: String, rtspURL: String) throws -> Camera {
        let trimmedURL = rtspURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed = try RTSPURL(trimmedURL)
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmedName.isEmpty ? "RTSP Camera \(cameras.count + 1)" : trimmedName
        let camera = Camera(
            id: "cam-" + UUID().uuidString.prefix(8).lowercased(),
            name: finalName,
            model: "RTSP camera",
            host: parsed.host,
            scene: .porch,
            codec: "H.264",
            resolution: "Live",
            isRecording: false,
            isDetecting: true,
            notify: true,
            recordMode: .motion,
            eventsToday: 0,
            boxes: [],
            sortOrder: (cameras.map(\.sortOrder).max() ?? -1) + 1,
            rtspURL: trimmedURL
        )
        try database.saveCamera(camera)
        reload()
        startPipeline(for: camera)
        return camera
    }

    /// Global detection settings with per-camera overrides applied.
    private func effectiveSettings(for camera: Camera) -> AppSettings {
        var effective = settings
        if let override = camera.detectionConfidenceOverride {
            effective.confidence = override
        }
        if !camera.isDetecting {
            effective.enabledObjects = []
        }
        return effective
    }

    // MARK: - Editing cameras

    func beginEditingCamera(_ id: String) {
        editingCameraID = id
    }

    /// Restarts the pipeline for a live camera (e.g. after changing its URL or to retry).
    func reconnectCamera(_ id: String) {
        guard let camera = camera(withID: id), camera.isLive else { return }
        liveFrames[id] = nil
        liveTracks[id] = []
        startPipeline(for: camera)
    }

    /// Saves edits to a camera and applies them live. Throws when the name or URL is invalid.
    func updateCamera(
        _ id: String,
        name: String,
        rtspURL: String,
        isDetecting: Bool,
        isRecording: Bool,
        notify: Bool,
        recordMode: RecordMode,
        confidenceOverride: Double?
    ) throws {
        guard let index = cameras.firstIndex(where: { $0.id == id }) else { return }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { throw CameraEditError.emptyName }

        let previous = cameras[index]
        var newURL = previous.rtspURL
        var newHost = previous.host
        if previous.isLive {
            let trimmedURL = rtspURL.trimmingCharacters(in: .whitespacesAndNewlines)
            let parsed = try RTSPURL(trimmedURL)
            newURL = trimmedURL
            newHost = parsed.host
        }

        cameras[index].name = trimmedName
        cameras[index].rtspURL = newURL
        cameras[index].host = newHost
        cameras[index].isDetecting = isDetecting
        cameras[index].isRecording = isRecording
        cameras[index].notify = notify
        cameras[index].recordMode = recordMode
        cameras[index].detectionConfidenceOverride = confidenceOverride

        let updated = cameras[index]
        try database.saveCamera(updated)

        if previous.name != trimmedName {
            for eventIndex in events.indices where events[eventIndex].cameraName == previous.name {
                events[eventIndex].cameraName = trimmedName
                try? database.saveEvent(events[eventIndex])
            }
        }

        if previous.rtspURL != newURL {
            startPipeline(for: updated)
        } else if let handle = pipelines[id] {
            handle.pipeline.settings.update(effectiveSettings(for: updated))
        }
    }

    /// Removes a camera, stops its pipeline and deletes its events.
    func removeCamera(_ id: String) {
        guard let camera = camera(withID: id) else { return }
        stopPipeline(for: id)
        cameras.removeAll { $0.id == id }
        let removedEventIDs = Set(events.filter { $0.cameraName == camera.name }.map(\.id))
        events.removeAll { $0.cameraName == camera.name }
        try? database.deleteCamera(id: id)
        try? database.deleteEvents(cameraName: camera.name)
        if editingCameraID == id {
            editingCameraID = nil
        }
        if case .camera(let routeID) = route, routeID == id {
            route = .live
        }
        if let selected = selectedEventID, removedEventIDs.contains(selected) || !events.contains(where: { $0.id == selected }) {
            selectedEventID = events.first?.id
        }
    }

    private func handlePipelineUpdate(_ update: PipelineUpdate, cameraID: String) {
        cameraStatus[cameraID] = update.status
        if let frame = update.frame {
            liveFrames[cameraID] = frame
        }
        liveTracks[cameraID] = update.activeTracks

        for event in update.trackerEvents {
            switch event.kind {
            case .started:
                createLiveEvent(from: event.track, cameraID: cameraID, at: event.timestamp)
            case .ended:
                finishLiveEvent(trackID: event.track.id, cameraID: cameraID, at: event.timestamp)
            case .updated:
                break
            }
        }

        switch update.status {
        case .idle, .failed:
            finalizeOpenEvents(for: cameraID)
            liveTracks[cameraID] = []
        default:
            break
        }
    }

    private func createLiveEvent(from track: TrackedDetection, cameraID: String, at date: Date) {
        guard let camera = camera(withID: cameraID) else { return }
        if openEvents[cameraID]?[track.id] != nil { return }

        let time = Self.timeFormatter.string(from: date)
        let eventID = "evt-" + UUID().uuidString
        let summary: String
        if track.objectClass == .text, let text = track.text, !text.isEmpty {
            summary = "Apple Vision recognized the text “\(text)” on \(camera.name)."
        } else {
            summary = "Apple Vision detected a \(track.objectClass.identifier) on \(camera.name)."
        }
        let event = DetectionEvent(
            id: eventID,
            title: "\(track.objectClass.title) at \(camera.name)",
            objectClass: track.objectClass,
            confidence: track.confidence,
            cameraName: camera.name,
            scene: camera.scene,
            boxes: [track.asBoundingBox()],
            timeLabel: time,
            metaText: "Today \(time) · live · \(camera.name)",
            durationLabel: "0:00",
            zone: "Live",
            reviewed: false,
            summary: summary,
            sortOrder: (events.map(\.sortOrder).min() ?? 0) - 1
        )
        events.insert(event, at: 0)
        openEvents[cameraID, default: [:]][track.id] = OpenEvent(eventID: eventID, startedAt: date)
        do {
            try database.saveEvent(event)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func finishLiveEvent(trackID: Int, cameraID: String, at date: Date) {
        guard let handle = openEvents[cameraID]?[trackID] else { return }
        openEvents[cameraID]?[trackID] = nil
        guard let index = events.firstIndex(where: { $0.id == handle.eventID }) else { return }
        let duration = max(0, date.timeIntervalSince(handle.startedAt))
        events[index].durationLabel = Self.durationLabel(duration)
        do {
            try database.saveEvent(events[index])
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func finalizeOpenEvents(for cameraID: String) {
        guard let open = openEvents[cameraID], !open.isEmpty else { return }
        let now = Date()
        for (_, handle) in open {
            guard let index = events.firstIndex(where: { $0.id == handle.eventID }) else { continue }
            let duration = max(0, now.timeIntervalSince(handle.startedAt))
            events[index].durationLabel = Self.durationLabel(duration)
            try? database.saveEvent(events[index])
        }
        openEvents[cameraID] = [:]
    }

    // MARK: - Live display helpers

    func liveFrame(for cameraID: String) -> VideoFrame? {
        liveFrames[cameraID]
    }

    /// Boxes to draw on a camera feed: live tracked objects for RTSP cameras, fixture boxes otherwise.
    func displayBoxes(for camera: Camera) -> [BoundingBox] {
        guard camera.isLive else { return camera.boxes }
        return (liveTracks[camera.id] ?? []).map { $0.asBoundingBox() }
    }

    func statusText(for camera: Camera) -> String {
        guard camera.isLive else { return camera.statusLine }
        switch cameraStatus[camera.id] {
        case .streaming(let width, let height):
            return width > 0 && height > 0 ? "Live · \(width)×\(height) · Apple Vision" : "Live · Apple Vision"
        case .connecting:
            return "Connecting to camera…"
        case .failed(let message):
            return "Offline · \(message)"
        case .idle:
            return "Stream ended"
        case .none:
            return "Starting…"
        }
    }

    func statusDotColor(for camera: Camera) -> Color {
        guard camera.isLive else {
            return camera.isRecording ? Theme.red : Theme.text3
        }
        switch cameraStatus[camera.id] {
        case .streaming: return Theme.green
        case .connecting: return Theme.amber
        default: return Theme.text3
        }
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    private static func durationLabel(_ interval: TimeInterval) -> String {
        let total = Int(interval.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

enum CameraEditError: LocalizedError {
    case emptyName

    var errorDescription: String? {
        switch self {
        case .emptyName: "Give the camera a name."
        }
    }
}

private struct PipelineHandle {
    let pipeline: CameraPipeline
    let task: Task<Void, Never>
}

private struct OpenEvent {
    let eventID: String
    let startedAt: Date
}
