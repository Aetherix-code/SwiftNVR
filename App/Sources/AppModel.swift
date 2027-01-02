import AppKit
import AVFoundation
import CryptoKit
import ServiceManagement
import Foundation
import Observation
import os
import SwiftUI
import SwiftNVRKit

enum Route: Hashable {
    case live
    case camera(String)
    case inbox
    case history
    case settings
    case onboarding
}

enum SettingsPanel: String, CaseIterable, Identifiable {
    case general, detection, cameras, zones, recording, backup, homeKit

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: "General"
        case .detection: "Detection"
        case .cameras: "Cameras"
        case .zones: "Zones & Masks"
        case .recording: "Recording"
        case .backup: "Backup & Restore"
        case .homeKit: "HomeKit"
        }
    }

    var icon: String {
        switch self {
        case .general: "gearshape"
        case .detection: "sparkles"
        case .cameras: "video"
        case .zones: "pentagon"
        case .recording: "record.circle"
        case .backup: "externaldrive.badge.checkmark"
        case .homeKit: "homekit"
        }
    }
}

enum HomeKitBridgeRuntime: Equatable {
    case stopped
    case starting
    case running(port: Int)
    case failed(String)

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }
}

/// One armed HomeKit Secure Video recording pipeline and the configuration it was built for.
private struct HomeKitRecordingHandle {
    let pipeline: HKSVRecordingPipeline
    let configuration: HKSVRecordingPipelineConfiguration
    /// Encoded frame count at the last stall check.
    var checkedFrameCount: Int?
    var checkedDropCount = 0
}

/// A recorded MP4 clip on disk.
struct CameraRecording: Identifiable, Hashable, Sendable {
    let id: String
    let url: URL
    let cameraID: String
    let startedAt: Date
    let sizeBytes: Int64
    /// Recording length in seconds (creation-to-modification duration on disk).
    let duration: TimeInterval

    init(
        id: String,
        url: URL,
        cameraID: String,
        startedAt: Date,
        sizeBytes: Int64,
        duration: TimeInterval = 0
    ) {
        self.id = id
        self.url = url
        self.cameraID = cameraID
        self.startedAt = startedAt
        self.sizeBytes = sizeBytes
        self.duration = duration
    }

    var sizeText: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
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

private struct RecordingMetadata {
    let duration: TimeInterval
    let sizeBytes: Int64
    let modifiedAt: Date
}

/// Raw file-system metadata for one recorded MP4, gathered off the main actor.
private struct RecordingFileInfo: Sendable {
    let url: URL
    let cameraID: String
    let sizeBytes: Int64
    let creationDate: Date
    let modificationDate: Date
}

private struct ONVIFMonitorHandle {
    let monitor: ONVIFMotionMonitor
    let task: Task<Void, Never>
}

private struct OpenEvent {
    let eventID: String
    let startedAt: Date
    /// Index into the event's `boxes` owned by this track, so live updates replace the
    /// right box when several tracks share one event.
    var boxIndex: Int
}

/// The app's single source of truth. Cameras, events, regions and settings live in SQLite via
/// `SwiftNVRKit`; views read and mutate them through this model and every change is persisted.
private let homeKitLog = Logger(subsystem: "com.swiftnvr.SwiftNVR", category: "HomeKit")

/// Per-camera live preview state observed independently from `AppModel`. Views that display a
/// camera frame track only this slot, so 25 fps preview updates do not invalidate the sidebar,
/// menus or unrelated screens (which read other `AppModel` properties).
@MainActor
@Observable
final class CameraFrameSlot {
    /// Low-rate (~1 fps) preview used by small sidebar/list thumbnails.
    var sidebarFrame: VideoFrame?
    /// Whether a live frame is available. Changes only on stream start/stop, so overlays that
    /// read it don't re-render at frame rate.
    var hasFrame: Bool = false
    /// Current full-rate preview frame. Deliberately not observed: live image views subscribe to
    /// frame callbacks and update their CALayer directly without SwiftUI view-graph churn.
    @ObservationIgnored var frame: VideoFrame?
    @ObservationIgnored var frameObservers: [UUID: (VideoFrame?) -> Void] = [:]
}

/// Fine-grained store for high-frequency live preview frames. Each camera has its own observable
/// slot; only views displaying that camera's frame re-render when a new frame arrives.
@MainActor
final class LiveFrameStore {
    private var slots: [String: CameraFrameSlot] = [:]

    func slot(for cameraID: String) -> CameraFrameSlot {
        if let existing = slots[cameraID] { return existing }
        let created = CameraFrameSlot()
        slots[cameraID] = created
        return created
    }

    func frame(for cameraID: String) -> VideoFrame? {
        slots[cameraID]?.frame
    }

    func hasFrame(for cameraID: String) -> Bool {
        slots[cameraID]?.hasFrame ?? false
    }

    func sidebarFrame(for cameraID: String) -> VideoFrame? {
        slots[cameraID]?.sidebarFrame
    }

    func setFrame(_ frame: VideoFrame, for cameraID: String) {
        let target = slot(for: cameraID)
        target.frame = frame
        if !target.hasFrame {
            target.hasFrame = true
        }
        for observer in Array(target.frameObservers.values) {
            observer(frame)
        }
    }

    func setSidebarFrame(_ frame: VideoFrame, for cameraID: String) {
        slot(for: cameraID).sidebarFrame = frame
    }

    @discardableResult
    func addFrameObserver(for cameraID: String, _ observer: @escaping (VideoFrame?) -> Void) -> UUID {
        let target = slot(for: cameraID)
        let token = UUID()
        target.frameObservers[token] = observer
        return token
    }

    func removeFrameObserver(_ token: UUID, for cameraID: String) {
        slots[cameraID]?.frameObservers.removeValue(forKey: token)
    }

    func latestImage(for cameraID: String) -> CGImage? {
        latestFrame(for: cameraID)?.image
    }

    func latestFrame(for cameraID: String) -> VideoFrame? {
        guard let slot = slots[cameraID] else { return nil }
        return slot.frame ?? slot.sidebarFrame
    }

    func remove(_ cameraID: String) {
        guard let target = slots[cameraID] else { return }
        target.frame = nil
        if target.hasFrame {
            target.hasFrame = false
        }
        if target.sidebarFrame != nil {
            target.sidebarFrame = nil
        }
        for observer in Array(target.frameObservers.values) {
            observer(nil)
        }
    }
}

@MainActor
@Observable
final class AppModel {
    private var database: AppDatabase
    /// On-disk path of `database`, or nil when running against an in-memory database.
    private var databasePath: String?

    var cameras: [Camera] = []
    var events: [DetectionEvent] = []
    var regions: [CameraRegion] = []
    var recordings: [CameraRecording] = []
    var settings = AppSettings()

    /// Whether the main window is the key (active) window. When it is on screen but the app
    /// is in the background, previews throttle to one a second instead of stopping.
    var windowVisible = true {
        didSet {
            if oldValue != windowVisible { updatePreviewIntervals() }
        }
    }

    /// Whether the main window is actually on screen (not closed, minimised or hidden).
    /// SwiftUI keeps a closed window's view graph alive, so the UI must stop doing periodic
    /// work while it is off screen or the hidden view still re-renders every tick.
    var windowOnScreen = true {
        didSet {
            if oldValue != windowOnScreen { updatePreviewIntervals() }
        }
    }

    var route: Route = .live {
        didSet {
            if oldValue != route {
                refreshAudioPlayback()
                updatePreviewIntervals()
            }
        }
    }
    var settingsPanel: SettingsPanel = .general
    var inboxFilter: String = "All"
    var selectedEventID: String?
    /// Event shown in the event-detail modal (set by History, cleared when dismissed).
    var detailEventID: String?

    var detailEvent: DetectionEvent? {
        guard let detailEventID else { return nil }
        return events.first { $0.id == detailEventID }
    }
    /// Event that the camera timeline should scroll to and highlight on its next appearance
    /// (set when jumping to an event from Recent events on the Live screen).
    var pendingTimelineEventID: String?
    var errorMessage: String?

    // Live pipeline state. High-frequency preview images live in the fine-grained frame store
    // rather than in observed AppModel state to avoid invalidating every SwiftUI view per frame.
    @ObservationIgnored let frameStore = LiveFrameStore()
    var liveTracks: [String: [TrackedDetection]] = [:]
    var cameraStatus: [String: PipelineStatus] = [:]
    /// ONVIF motion-trigger connection state per camera (for the camera editor).
    var onvifTriggerStatuses: [String: ONVIFTriggerState] = [:]
    /// Rolling average of Apple Vision detection time measured from live pipelines, in ms.
    var detectionLatencyMs: Double?
    /// Camera currently open in the editor sheet.
    var editingCameraID: String?
    /// Camera currently shown in the Zones & Masks editor.
    var zonesCameraID: String?
    /// Camera currently shown in the full-window live view, if any.
    var fullscreenCameraID: String? {
        didSet {
            if oldValue != fullscreenCameraID {
                refreshAudioPlayback()
                updatePreviewIntervals()
            }
        }
    }
    /// Live audio is muted per camera; volume is shared and applies immediately.
    var mutedCameraIDs: Set<String> = []
    var liveVolume: Double = 0.8
    /// HomeKit bridge identity/configuration and paired controllers.
    var homeKitBridge: HomeKitBridgeState = HomeKitBridgeState.makeIdentity()
    var homeKitPairings: [HomeKitPairingRecord] = []
    var homeKitRuntime: HomeKitBridgeRuntime = .stopped
    var homeKitAddresses: [String] = []
    /// Mirrors SMAppService.mainApp registration for launch at login.
    var launchAtLogin: Bool = false
    /// Why the last launch-at-login change failed (e.g. the app is not in /Applications,
    /// or macOS needs approval in System Settings → General → Login Items).
    var launchAtLoginError: String?
    /// Updated by the sidebar's resource monitor for the menu bar.
    var menuBarCPU: String?
    var menuBarMemory: String?

    @ObservationIgnored private var pipelines: [String: PipelineHandle] = [:]
    @ObservationIgnored private var detectionPipelines: [String: PipelineHandle] = [:]
    @ObservationIgnored private var openEvents: [String: [Int: OpenEvent]] = [:]
    @ObservationIgnored private var snapshotCache: [String: CGImage] = [:]
    @ObservationIgnored private var snapshotCacheOrder: [String] = []
    @ObservationIgnored private var recordingsTask: Task<Void, Never>?
    @ObservationIgnored private var recordingsScanTask: Task<Void, Never>?
    @ObservationIgnored private var storageLimitTask: Task<Void, Never>?
    @ObservationIgnored private var scannedRecordingFiles: [RecordingFileInfo] = []
    @ObservationIgnored private var hasLoadedRecordingsOnce = false
    @ObservationIgnored private var streamingSince: [String: Date] = [:]
    @ObservationIgnored private var pipelineGeneration: [String: Int] = [:]
    @ObservationIgnored private var reconnectAttempts: [String: Int] = [:]
    @ObservationIgnored private var reconnectTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var recordingMetadata: [String: RecordingMetadata] = [:]
    @ObservationIgnored private var recordingMetadataInFlight: Set<String> = []
    @ObservationIgnored private var pendingMetadataCandidates: [RecordingFileInfo] = []
    @ObservationIgnored private var snapshotRepairTask: Task<Void, Never>?
    @ObservationIgnored private var audioPlayers: [String: LiveAudioPlayer] = [:]
    @ObservationIgnored private var viewerPlaybackCameraID: String?
    @ObservationIgnored private var suppressedMotionTracks: [String: Set<Int>] = [:]
    @ObservationIgnored private var lastSidebarFrameUpdate: [String: Date] = [:]
    @ObservationIgnored private var liveGridColumns = 3
    @ObservationIgnored private var lastReconciledTracks: [String: [TrackedDetection]] = [:]
    @ObservationIgnored private var smoothedDetectionLatencyMs: Double?
    @ObservationIgnored private var lastLatencyPublish = Date.distantPast
    @ObservationIgnored private var eventIndexByID: [String: Int] = [:]
    /// Last JPEG per camera and requested size. Thumbnails are insensitive to a
    /// second of staleness, so entries live for a short TTL instead of being tied
    /// to one preview frame (which replaced them every ~333 ms).
    @ObservationIgnored private var homeKitSnapshotCache: [String: [Int: (generatedAt: Date, data: Data)]] = [:]
    private static let homeKitSnapshotCacheTTL: TimeInterval = 1.0
    @ObservationIgnored private var recordingScanTick = 0
    @ObservationIgnored private var snapshotRepairUnavailable: Set<String> = []
    @ObservationIgnored private var homeKitResolutionRestartTask: Task<Void, Never>?
    @ObservationIgnored private var separateDetectionCache: [String: Bool] = [:]
    @ObservationIgnored private var cachedTodayStart = Date.distantPast
    @ObservationIgnored private var cachedTodayEnd = Date.distantPast
    @ObservationIgnored private var onvifMonitors: [String: ONVIFMonitorHandle] = [:]
    @ObservationIgnored private var doorbellMonitors: [String: ONVIFMonitorHandle] = [:]
    /// Connection state of each doorbell camera's ONVIF visitor-event monitor.
    var doorbellTriggerStatuses: [String: ONVIFTriggerState] = [:]
    @ObservationIgnored private var onvifMotionActive: [String: Bool] = [:]
    @ObservationIgnored private var onvifStopTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var homeKitServer: HAPServer?
    @ObservationIgnored private var homeKitDelegate: HomeKitBridgeDelegate?
    @ObservationIgnored private var homeKitTask: Task<Void, Never>?
    @ObservationIgnored private var homeKitMonitorTask: Task<Void, Never>?
    @ObservationIgnored private var homeKitGeneration = 0
    @ObservationIgnored private var homeKitMotionIIDs: [String: (aid: Int, iid: Int)] = [:]
    @ObservationIgnored private var homeKitMotionState: [String: Bool] = [:]
    /// Retained copy of the 17.99 handlers built for the delegate, so motion
    /// gating can fetch current zones without a delegate round-trip.
    @ObservationIgnored private var hksv1799Handlers: [String: HKSV1799RecordingHandler] = [:]
    /// Sensor size each retained 17.99 handler was built with (for zone vertex scaling).
    @ObservationIgnored private var hksv1799SensorSizes: [String: (width: Int, height: Int)] = [:]
    /// Cameras already logged once for a zone check with no detection centre.
    @ObservationIgnored private var motionZoneFailOpenLogged: Set<String> = []
    @ObservationIgnored private var homeKitDoorbellIIDs: [String: (aid: Int, iid: Int)] = [:]
    @ObservationIgnored private let homeKitMediaRouter = HomeKitMediaRouter()
    @ObservationIgnored private var homeKitDataStreamServer: HAPDataStreamServer?
    @ObservationIgnored private var homeKitDataStreamHandler: HKSVRecordingDataStreamHandler?
    @ObservationIgnored private var homeKitRecordingPipelines: [String: HomeKitRecordingHandle] = [:]
    @ObservationIgnored private var homeKitRecorderWatchdog: Task<Void, Never>?
    @ObservationIgnored private var homeKitHKSVStates: [String: HKSVCameraRecordingState] = [:]
    @ObservationIgnored private var backupTask: Task<Void, Never>?
    /// Valid automatic backups in `AppPaths.backupsDirectory()`, newest first.
    var automaticBackups: [BackupInfo] = []
    /// Result of the most recent manual backup / restore attempt.
    var backupStatus: String?
    var backupError: String?
    var backupBusy: Bool = false

    /// Current state of the built-in GitHub Releases update check.
    var updateStatus: UpdateStatus = .idle
    /// Stable or Beta release channel. Defaults to Beta when the installed
    /// version is itself a prerelease; an explicit user choice is persisted.
    var updateChannel: UpdateChannel = .stable
    @ObservationIgnored private var updateTask: Task<Void, Never>?
    @ObservationIgnored private let updateChecker = UpdateChecker()
    @ObservationIgnored private let updateInstaller = UpdateInstaller()

    init() {
        var loaded: AppDatabase
        var loadError: String?
        var loadedPath: String?
        do {
            let environment = ProcessInfo.processInfo.environment
            if let dbPath = environment["SWIFTNVR_DB_PATH"], !dbPath.isEmpty {
                loaded = try AppDatabase(path: dbPath)
                loadedPath = dbPath
            } else if environment["SWIFTNVR_IN_MEMORY"] == "1" {
                loaded = try AppDatabase(inMemory: true)
            } else {
                loaded = try AppDatabase(path: AppPaths.databaseURL().path)
                loadedPath = AppPaths.databaseURL().path
            }
        } catch {
            loadError = "Couldn't open the local database: \(error.localizedDescription)"
            loaded = try! AppDatabase(inMemory: true)
        }
        self.database = loaded
        self.databasePath = loadedPath
        self.errorMessage = loadError
        reload()
        loadHomeKit()
        applyAppearance()
        launchAtLogin = SMAppService.mainApp.status == .enabled

        // Optional deep links for development and UI tests.
        let env = ProcessInfo.processInfo.environment
        if let value = env["SWIFTNVR_ROUTE"] {
            switch value {
            case "inbox": route = .inbox
            case "history": route = .history
            case "settings": route = .settings
            case "onboarding": route = .onboarding
            default:
                if value.hasPrefix("camera:") {
                    let id = String(value.dropFirst("camera:".count))
                    if cameras.contains(where: { $0.id == id }) { route = .camera(id) }
                }
            }
        }
        if let focusEventID = env["SWIFTNVR_FOCUS_EVENT"],
           let event = events.first(where: { $0.id == focusEventID }) {
            pendingTimelineEventID = focusEventID
            route = .camera(event.cameraID)
        }
        if let panelValue = env["SWIFTNVR_SETTINGS_PANEL"], let panel = SettingsPanel(rawValue: panelValue) {
            settingsPanel = panel
        }
        if let editID = env["SWIFTNVR_EDIT_CAMERA"], cameras.contains(where: { $0.id == editID }) {
            editingCameraID = editID
        }
        if let zonesCamera = env["SWIFTNVR_ZONES_CAMERA"], cameras.contains(where: { $0.id == zonesCamera }) {
            zonesCameraID = zonesCamera
            if route == .settings { settingsPanel = .zones }
        }
        if let fullscreenID = env["SWIFTNVR_FULLSCREEN"], cameras.contains(where: { $0.id == fullscreenID }) {
            fullscreenCameraID = fullscreenID
        }

        refreshRecordings()
        startLivePipelines()
        startRecordingsLoop()
        refreshBackupList()
        startBackupLoop()
        restoreUpdateChannel()
        startUpdateLoop()
        if homeKitBridge.enabled {
            applyHomeKitBridge()
        }
    }

    /// Stops all pipelines and finalizes open recordings. Called when the app is about to quit
    /// so the last clip is written cleanly instead of being left unfinalized.
    func shutdown() {
        recordingsTask?.cancel()
        recordingsScanTask?.cancel()
        storageLimitTask?.cancel()
        snapshotRepairTask?.cancel()
        backupTask?.cancel()
        updateTask?.cancel()
        for player in audioPlayers.values { player.reset() }
        audioPlayers.removeAll()
        let handles = pipelines
        pipelines.removeAll()
        for handle in handles.values {
            handle.pipeline.recorder?.finish()
            handle.task.cancel()
        }
        let detectionHandles = detectionPipelines
        detectionPipelines.removeAll()
        for handle in detectionHandles.values {
            handle.task.cancel()
        }
        for handle in onvifMonitors.values {
            handle.monitor.stop()
            handle.task.cancel()
        }
        onvifMonitors.removeAll()
        for handle in doorbellMonitors.values {
            handle.monitor.stop()
            handle.task.cancel()
        }
        doorbellMonitors.removeAll()
        doorbellTriggerStatuses = [:]
        for task in onvifStopTasks.values { task.cancel() }
        onvifStopTasks.removeAll()
        for task in reconnectTasks.values { task.cancel() }
        reconnectTasks.removeAll()
        homeKitTask?.cancel()
        homeKitMonitorTask?.cancel()
        homeKitAddresses = []
        let recordingPipelines = homeKitRecordingPipelines
        homeKitRecordingPipelines.removeAll()
        for handle in recordingPipelines.values {
            Task { await handle.pipeline.stop() }
        }
        if let handler = homeKitDataStreamHandler {
            homeKitDataStreamHandler = nil
            Task { await handler.closeAll() }
        }
        homeKitDelegate?.shutdown()
        if let hds = homeKitDataStreamServer {
            homeKitDataStreamServer = nil
            Task { await hds.stop() }
        }
        if let server = homeKitServer {
            homeKitServer = nil
            homeKitDelegate = nil
            Task { await server.stop() }
        }
        hksv1799Handlers = [:]
        hksv1799SensorSizes = [:]
    }

    // MARK: - Loading

    func reload() {
        do {
            cameras = try database.fetchCameras()
            events = try database.fetchEvents()
            regions = try database.fetchRegions()
            settings = try database.settings()
            if selectedEventID == nil || !inboxEvents.contains(where: { $0.id == selectedEventID }) {
                selectedEventID = inboxEvents.first?.id
            }
            if zonesCameraID == nil || !cameras.contains(where: { $0.id == zonesCameraID }) {
                zonesCameraID = cameras.first?.id
            }
            cleanupOrphanSnapshots()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Backup & restore

    private var appVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.1.0"
    }

    func refreshBackupList() {
        automaticBackups = BackupStore.list(in: AppPaths.backupsDirectory())
    }

    /// Writes a manual backup to the user-chosen `url`. Backups contain the whole database
    /// (cameras, events, zones, settings, HomeKit identity/pairings) but not recordings.
    func createManualBackup(to url: URL) {
        backupBusy = true
        backupError = nil
        defer { backupBusy = false }
        do {
            try database.backup(to: url, appVersion: appVersion)
            backupStatus = "Backup saved to \(url.lastPathComponent) · \(formatBytesFileSize(url))"
            refreshBackupList()
        } catch {
            backupError = error.localizedDescription
        }
    }

    /// Creates an automatic backup when the configured interval has elapsed since the
    /// newest automatic backup, then prunes to the retention count. No-op when disabled.
    func createAutomaticBackupIfDue() {
        guard settings.backupEnabled, databasePath != nil else { return }
        let directory = AppPaths.backupsDirectory()
        let existing = BackupStore.list(in: directory)
        if let newest = existing.first,
           Date().timeIntervalSince(newest.modifiedAt) < settings.backupInterval.timeInterval {
            return
        }
        let destination = directory.appendingPathComponent(BackupStore.automaticFilename())
        do {
            try database.backup(to: destination, appVersion: appVersion)
            BackupStore.prune(in: directory, keep: max(1, settings.backupRetentionCount))
            refreshBackupList()
        } catch {
            backupError = "Automatic backup failed: \(error.localizedDescription)"
        }
    }

    private func startBackupLoop() {
        backupTask?.cancel()
        backupTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard let self, !Task.isCancelled else { break }
                self.createAutomaticBackupIfDue()
            }
        }
    }

    func deleteAutomaticBackup(_ info: BackupInfo) {
        try? FileManager.default.removeItem(at: info.url)
        refreshBackupList()
    }

    /// Replaces the live database with a validated backup. The current database is first
    /// copied to a safety backup in the backups directory, pipelines and the HomeKit bridge
    /// are stopped, and if the restored database fails to open the safety copy is put back.
    func restoreBackup(from url: URL) {
        guard let livePath = databasePath else {
            backupError = "Restore is unavailable while SwiftNVR is using an in-memory database."
            return
        }
        do {
            _ = try BackupStore.inspect(url)
        } catch {
            backupError = error.localizedDescription
            return
        }
        backupBusy = true
        backupError = nil
        defer { backupBusy = false }
        let fm = FileManager.default
        let backupsDir = AppPaths.backupsDirectory()
        let safetyURL = backupsDir.appendingPathComponent(BackupStore.automaticFilename())
        do {
            try database.backup(to: safetyURL, appVersion: appVersion)
        } catch {
            backupError = "Couldn't back up the current database before restoring: \(error.localizedDescription)"
            return
        }
        shutdown()
        // Releasing the old connection checkpoints the WAL into the main file.
        database = try! AppDatabase(inMemory: true)
        let preRestoreURL = URL(fileURLWithPath: livePath + ".pre-restore-\(Int(Date().timeIntervalSince1970))")
        do {
            try fm.moveItem(atPath: livePath, toPath: preRestoreURL.path)
            try fm.copyItem(at: url, to: URL(fileURLWithPath: livePath))
            database = try AppDatabase(path: livePath)
            try? fm.removeItem(at: preRestoreURL)
        } catch {
            // Roll back to the pre-restore file and report the failure.
            try? fm.removeItem(atPath: livePath)
            try? fm.moveItem(atPath: preRestoreURL.path, toPath: livePath)
            do {
                database = try AppDatabase(path: livePath)
                backupError = "Restore failed and the previous database was restored: \(error.localizedDescription)"
            } catch {
                backupError = "Restore failed and the previous database could not be reopened: \(error.localizedDescription)"
            }
            return
        }
        // Reset runtime state that was derived from the old database.
        liveTracks = [:]
        cameraStatus = [:]
        snapshotCache = [:]
        snapshotCacheOrder = []
        homeKitMotionState = [:]
        reload()
        loadHomeKit()
        applyAppearance()
        refreshRecordings()
        startLivePipelines()
        startRecordingsLoop()
        refreshBackupList()
        startBackupLoop()
        if homeKitBridge.enabled {
            applyHomeKitBridge()
        }
        backupStatus = "Restored backup from \(url.lastPathComponent). Previous data was saved to \(safetyURL.lastPathComponent)."
    }

    private func formatBytesFileSize(_ url: URL) -> String {
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// Removes snapshot files that no event references (e.g. left over from dropped events).
    /// Never runs against an in-memory fallback database: with no events loaded it would
    /// delete every snapshot on disk.
    private func cleanupOrphanSnapshots() {
        guard databasePath != nil else { return }
        let directory = AppPaths.snapshotsDirectory()
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        let referenced = Set(events.compactMap(\.snapshotPath))
        for file in files where !referenced.contains(file.path) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Events whose snapshot file is missing (for example deleted outside the app) get a fresh
    /// thumbnail extracted from the recording that covers them, when one exists.
    private func repairMissingSnapshots() {
        // File existence checks run off the main actor; events whose covering clip does not
        // exist are remembered so they are not re-probed every minute forever.
        let entries = events.map { (id: $0.id, path: $0.snapshotPath) }
        snapshotRepairTask?.cancel()
        snapshotRepairTask = Task { [weak self] in
            let missingIDs = await Task.detached(priority: .utility) { () -> Set<String> in
                var missing = Set<String>()
                for entry in entries {
                    guard let path = entry.path, !path.isEmpty else { continue }
                    if !FileManager.default.fileExists(atPath: path) {
                        missing.insert(entry.id)
                    }
                }
                return missing
            }.value
            guard let self, !Task.isCancelled else { return }
            let clips = self.recordings
            let missing = self.events.filter { event in
                !self.snapshotRepairUnavailable.contains(event.id)
                    && (missingIDs.contains(event.id) || (event.snapshotPath ?? "").isEmpty)
            }
            guard !missing.isEmpty else { return }
            var repaired = 0
            for event in missing {
                guard !Task.isCancelled else { break }
                guard let clip = self.coveringClip(for: event, in: clips) else {
                    self.snapshotRepairUnavailable.insert(event.id)
                    continue
                }
                let offset = max(0, min(event.startedAt.timeIntervalSince(clip.startedAt), 55))
                let eventID = event.id
                let clipURL = clip.url
                // Decode and encode on a utility task so the main actor stays responsive and
                // only one frame is alive at a time. Do not keep repaired frames in the
                // thumbnail cache: it is bounded and populated lazily when they are displayed.
                let savedPath = await Task.detached(priority: .utility) { () -> String? in
                    guard let image = await Self.frame(from: clipURL, at: offset, maximumPixelSize: 960) else {
                        return nil
                    }
                    return SnapshotStore.save(image, eventID: eventID)
                }.value
                guard !Task.isCancelled else { break }
                guard let savedPath else { continue }
                guard let index = self.eventIndex(for: eventID) else { continue }
                self.events[index].snapshotPath = savedPath
                try? self.database.saveEvent(self.events[index])
                repaired += 1
                if repaired % 8 == 0 {
                    try? await Task.sleep(for: .milliseconds(25))
                }
            }
        }
    }

    /// End time of a recording based on its real duration, extending to "now" while the file
    /// is still actively being written (modified within the last few seconds).
    private func recordingEnd(for clip: CameraRecording) -> Date {
        let end = clip.startedAt.addingTimeInterval(max(clip.duration, 1))
        if Date().timeIntervalSince(end) < 3 {
            return max(end, Date())
        }
        return end
    }

    private func coveringClip(for event: DetectionEvent, in clips: [CameraRecording]) -> CameraRecording? {
        let eventStart = event.startedAt
        let eventEnd = eventStart.addingTimeInterval(max(event.duration, 1))
        return clips
            .filter { clip in
                guard clip.cameraID == event.cameraID else { return false }
                return clip.startedAt < eventEnd && recordingEnd(for: clip) > eventStart
            }
            .min { a, b in
                abs(a.startedAt.timeIntervalSince(eventStart)) < abs(b.startedAt.timeIntervalSince(eventStart))
            }
    }

    nonisolated private static func frame(from url: URL, at seconds: TimeInterval, maximumPixelSize: CGFloat? = nil) async -> CGImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        if let maximumPixelSize {
            generator.maximumSize = CGSize(width: maximumPixelSize, height: maximumPixelSize)
        }
        let time = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        return try? await generator.image(at: time).image
    }

    // MARK: - HomeKit bridge

    private func loadHomeKit() {
        do {
            homeKitBridge = try database.homeKitBridge()
            // One-time configuration bump for the native-resolution live streaming profile,
            // multi-slot CameraRTPStreamManagement services and stable service IIDs for cached
            // HomeKit controllers (motion sensor / HKSV subscriptions). v5: HKSV recording
            // resolutions are now advertised per camera in its native aspect, so non-16:9
            // cameras (e.g. 4:3 doorbells) no longer letterbox into a 16:9 recording canvas.
            if homeKitBridge.liveProfileVersion < 5 {
                homeKitBridge.liveProfileVersion = 5
                homeKitBridge.configNumber += 1
                try database.saveHomeKitBridge(homeKitBridge)
            }
            // v6: Doorbell cameras expose the Doorbell and Speaker services and advertise the
            // doorbell HKSV trigger; controllers must re-read the accessory database to pick up
            // the Speaker service (Home app Talk control).
            if homeKitBridge.liveProfileVersion < 6 {
                homeKitBridge.liveProfileVersion = 6
                homeKitBridge.configNumber += 1
                try database.saveHomeKitBridge(homeKitBridge)
            }
            // v7: Speaker and Doorbell services carry the required Name characteristic and the
            // Doorbell service is marked primary (Video Doorbell profile), so HomeKit recognises
            // the two-way audio and doorbell services.
            if homeKitBridge.liveProfileVersion < 7 {
                homeKitBridge.liveProfileVersion = 7
                homeKitBridge.configNumber += 1
                try database.saveHomeKitBridge(homeKitBridge)
            }
            // v8: Doorbell ProgrammableSwitchEvent is null in the attribute database (HAP 9.75)
            // and the Doorbell service is no longer linked to the stream service, so HomeKit can
            // save accessory settings (rename/room) for doorbell cameras.
            if homeKitBridge.liveProfileVersion < 8 {
                homeKitBridge.liveProfileVersion = 8
                homeKitBridge.configNumber += 1
                try database.saveHomeKitBridge(homeKitBridge)
            }
            // v9: HKSV prebuffer is advertised as 15 s instead of 4 s, so HomeKit
            // can include motion that began before SwiftNVR detection confirmed it.
            if homeKitBridge.liveProfileVersion < 9 {
                homeKitBridge.liveProfileVersion = 9
                homeKitBridge.configNumber += 1
                try database.saveHomeKitBridge(homeKitBridge)
            }
            // v10: On 17.99 cameras the multi-tier (8031) and WebRTC (8033) services
            // now precede the classic CameraRTPStreamManagement slots, so the hub
            // uses the H.265 tiers for live view. Service IIDs changed, so
            // controllers must refetch the accessory database.
            if homeKitBridge.liveProfileVersion < 10 {
                homeKitBridge.liveProfileVersion = 10
                homeKitBridge.configNumber += 1
                try database.saveHomeKitBridge(homeKitBridge)
            }
            // v11: Multi-tier/WebRTC services are created first so their IIDs
            // are lower than the classic RTP slots; viewers pick the stream
            // service by instance ID, not list order.
            if homeKitBridge.liveProfileVersion < 11 {
                homeKitBridge.liveProfileVersion = 11
                homeKitBridge.configNumber += 1
                try database.saveHomeKitBridge(homeKitBridge)
            }
            // v12: 17.99 compliance fixes — Camera Motion Zones gains its
            // required Version characteristic, classic recording management
            // (204) is dropped, and Camera Capabilities sensors nest as a
            // type-1 list inside type 2.
            if homeKitBridge.liveProfileVersion < 12 {
                homeKitBridge.liveProfileVersion = 12
                homeKitBridge.configNumber += 1
                try database.saveHomeKitBridge(homeKitBridge)
            }
            // v13: Align 17.99 characteristic permissions with the HAP spec
            // (readable command characteristics, timed writes for key and
            // certificate install, notify on tier/contributing-sensors).
            if homeKitBridge.liveProfileVersion < 13 {
                homeKitBridge.liveProfileVersion = 13
                homeKitBridge.configNumber += 1
                try database.saveHomeKitBridge(homeKitBridge)
            }
            // v14: 17.99 cameras gain Data Stream Transport and Recording Management.
            if homeKitBridge.liveProfileVersion < 14 {
                homeKitBridge.liveProfileVersion = 14
                homeKitBridge.configNumber += 1
                try database.saveHomeKitBridge(homeKitBridge)
            }
            // v15: 17.99 recording was rebuilt; have the hub provision it again.
            if homeKitBridge.liveProfileVersion < 15 {
                homeKitBridge.liveProfileVersion = 15
                homeKitBridge.configNumber += 1
                try database.saveHomeKitBridge(homeKitBridge)
            }
            homeKitPairings = try database.homeKitPairings()
            homeKitHKSVStates = try database.homeKitCameraRecordingStates()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Enables or disables the HomeKit bridge accessory server.
    func setHomeKitEnabled(_ enabled: Bool) {
        homeKitBridge.enabled = enabled
        persistHomeKitBridge()
        if !enabled { homeKitRuntime = .stopped }
        applyHomeKitBridge()
    }

    func setHomeKitBridgeName(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != homeKitBridge.name else { return }
        homeKitBridge.name = trimmed
        homeKitBridge.configNumber += 1
        persistHomeKitBridge()
        applyHomeKitBridge()
    }

    /// Exposes or hides one camera in Apple Home and updates the published bridge accessories.
    func setCameraHomeKitEnabled(_ cameraID: String, _ enabled: Bool) {
        guard let index = cameras.firstIndex(where: { $0.id == cameraID }),
              cameras[index].homeKitEnabled != enabled else { return }
        cameras[index].homeKitEnabled = enabled
        do {
            try database.saveCamera(cameras[index])
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        homeKitBridge.configNumber += 1
        persistHomeKitBridge()
        applyHomeKitBridge()
    }

    /// Removes one paired controller (if it was the last admin, HAP removes all pairings).
    func removeHomeKitPairing(_ identifier: String) {
        guard let server = homeKitServer else {
            do {
                try database.deleteHomeKitPairing(id: identifier)
                reloadHomeKitFromDatabase()
            } catch {
                errorMessage = error.localizedDescription
            }
            return
        }
        Task { [weak self] in
            do {
                try await server.removePairing(identifier: identifier)
            } catch {
                self?.errorMessage = error.localizedDescription
            }
            self?.reloadHomeKitFromDatabase()
        }
    }

    /// Clears all HomeKit pairings and rotates the bridge identity/setup code.
    func resetHomeKitPairing() {
        do {
            try database.deleteAllHomeKitPairings()
        } catch {
            errorMessage = error.localizedDescription
        }
        let old = homeKitBridge
        var fresh = HomeKitBridgeState.makeIdentity(
            enabled: old.enabled,
            name: old.name,
            port: old.port
        )
        fresh.configNumber = old.configNumber + 1
        fresh.stateNumber = old.stateNumber + 1
        homeKitBridge = fresh
        homeKitPairings = []
        persistHomeKitBridge()
        applyHomeKitBridge()
    }

    private func persistHomeKitBridge() {
        do {
            try database.saveHomeKitBridge(homeKitBridge)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Starts, stops or refreshes the HomeKit bridge server to match current settings.
    private func applyHomeKitBridge() {
        homeKitResolutionRestartTask?.cancel()
        homeKitResolutionRestartTask = nil
        homeKitTask?.cancel()
        homeKitMonitorTask?.cancel()
        homeKitGeneration += 1
        let generation = homeKitGeneration
        homeKitTask = Task { [weak self] in
            await self?.configureHomeKitBridge(generation: generation)
        }
    }

    private func configureHomeKitBridge(generation: Int) async {
        guard generation == homeKitGeneration, !Task.isCancelled else { return }
        homeKitDelegate?.shutdown()
        if let handler = homeKitDataStreamHandler {
            homeKitDataStreamHandler = nil
            await handler.closeAll()
        }
        clearHomeKitRecordingPipelines()
        if let hds = homeKitDataStreamServer {
            homeKitDataStreamServer = nil
            await hds.stop()
        }
        if let server = homeKitServer {
            await server.stop()
            homeKitServer = nil
        }
        homeKitDelegate = nil
        homeKitMotionIIDs = [:]
        homeKitMotionState = [:]
        homeKitDoorbellIIDs = [:]
        hksv1799Handlers = [:]
        hksv1799SensorSizes = [:]
        homeKitMediaRouter.removeAll()
        guard generation == homeKitGeneration, homeKitBridge.enabled else {
            if generation == homeKitGeneration {
                homeKitRuntime = .stopped
                homeKitAddresses = []
            }
            return
        }
        homeKitRuntime = .starting
        do {
            let store = HAPSQLitePairingStore(database: database)
            let loaded = try await store.loadIdentity()
            let identity = loaded ?? homeKitBridge.hapIdentity
            if generation != homeKitGeneration || Task.isCancelled { return }

            let accessoryDatabase = makeHomeKitAccessoryDatabase(identity: identity)
            let cameraIDs = Self.cameraIDByAID(in: accessoryDatabase)
            var hksv1799Handlers: [String: HKSV1799RecordingHandler] = [:]
            var multiTierHandlers: [String: HAPMultiTierHandler] = [:]
            var webRTCHandlers: [String: HAPWebRTCHandler] = [:]
            var hksv1799SensorSizes: [String: (width: Int, height: Int)] = [:]
            for camera in cameras where camera.homeKitEnabled && camera.hksvVersion == .new17_99 {
                let size = HAPLegacyStreamingProfile.parseResolution(camera.resolution)
                let width = size?.width ?? 1920
                let height = size?.height ?? 1080
                let sensorUUID = HAPCameraAccessoryBuilder.sensorUUID(forCameraID: camera.id)
                let stored = homeKitHKSVStates[camera.id]
                hksv1799Handlers[camera.id] = HKSV1799RecordingHandler(
                    cameraID: camera.id,
                    credentials: SQLiteHKSVIngestCredentialsStore(database: database),
                    sensorUUID: sensorUUID,
                    videoWidth: width,
                    videoHeight: height,
                    homeKitCameraActive: stored?.homeKitCameraActive ?? true,
                    recordingActive: stored?.recordingActive ?? false,
                    recordingAudioActive: stored?.recordingAudioActive ?? true,
                    // The firmware field matches the accessory's Firmware Revision.
                    userAgent: "HKSV/3.0 SwiftNVR-1.0 (SwiftNVR; RTSP Camera; \((Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.1.0"))"
                )
                let spec = HAPCameraAccessorySpec(
                    id: camera.id,
                    name: camera.name,
                    manufacturer: "SwiftNVR",
                    model: camera.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "RTSP Camera" : camera.model,
                    streaming: .live(resolution: camera.resolution),
                    hksvVersion: .new17_99,
                    codec: camera.codec
                )
                multiTierHandlers[camera.id] = HAPMultiTierHandler(spec: spec, sensorUUID: sensorUUID)
                webRTCHandlers[camera.id] = HAPWebRTCHandler(
                    spec: spec,
                    sensorUUID: sensorUUID,
                    localAddressProvider: { HAPNetwork.localIPv4Addresses().first ?? "127.0.0.1" }
                )
                hksv1799SensorSizes[camera.id] = (width: width, height: height)
            }
            let mediaRouter = homeKitMediaRouter
            let hdsServer = HAPDataStreamServer()
            let dataStreamHandler = HKSVRecordingDataStreamHandler()
            await hdsServer.setRequestHandler(protocolName: HDSProtocolName.dataSend, topic: HDSTopic.open) { [weak self] connection, message in
                await dataStreamHandler.handleOpenRequest(
                    connection: connection,
                    message: message,
                    snapshotProvider: { [weak self] cameraID, width, height in
                        if let handler = await self?.hksv1799Handlers[cameraID],
                           await !handler.isHomeKitCameraActive { return nil }
                        return await self?.homeKitSnapshotJPEG(cameraID: cameraID, width: width, height: height)
                    }
                ) { [weak self] cameraID in
                    if let handler = await self?.hksv1799Handlers[cameraID] {
                        return await handler.recordingSource()
                    }
                    return await self?.homeKitRecordingPipelines[cameraID]?.pipeline
                }
            }
            await hdsServer.setEventHandler(protocolName: HDSProtocolName.dataSend, topic: HDSTopic.close) { connection, message in
                await dataStreamHandler.handleCloseEvent(connection: connection, message: message)
            }
            await hdsServer.setEventHandler(protocolName: HDSProtocolName.dataSend, topic: HDSTopic.ack) { connection, message in
                await dataStreamHandler.handleAckEvent(connection: connection, message: message)
            }
            await hdsServer.setConnectionCloseHandler { connectionID in
                Task { await dataStreamHandler.connectionClosed(connectionID: connectionID) }
            }
            homeKitDataStreamServer = hdsServer
            homeKitDataStreamHandler = dataStreamHandler
            let exposedIDs = Set(cameras.filter(\.homeKitEnabled).map(\.id))
            let initialStates = homeKitHKSVStates.filter { exposedIDs.contains($0.key) }
            let delegate = HomeKitBridgeDelegate(
                database: accessoryDatabase,
                cameraIDByAID: cameraIDs,
                mediaRouter: mediaRouter,
                dataStreamServer: hdsServer,
                nativeVideoSize: { [weak self] cameraID in
                    guard let self, let camera = self.cameras.first(where: { $0.id == cameraID }) else {
                        return nil
                    }
                    // Classic HAP live is H.264-only: never pass an HEVC source through as H.264.
                    if let actual = self.pipelines[cameraID]?.pipeline.videoCodecInfo {
                        if actual == .hevc { return nil }
                    } else {
                        let codec = camera.codec.lowercased()
                        if codec.contains("265") || codec.contains("hevc") { return nil }
                    }
                    return HAPLegacyStreamingProfile.parseResolution(camera.resolution)
                },
                hksvStates: initialStates,
                snapshotProvider: { [weak self] cameraID, width, height in
                    guard let self else { return nil }
                    return await self.homeKitSnapshotJPEG(cameraID: cameraID, width: width, height: height)
                },
                notifyCallback: { [weak self] aid, iid, value in
                    guard let self, let server = self.homeKitServer else { return }
                    Task {
                        await server.notify(aid: aid, iid: iid, value: value)
                    }
                },
                onHKSVStateChange: { [weak self] cameraID, state in
                    self?.handleHKSVStateChange(cameraID, state)
                },
                keyFrameRequest: { [weak self] cameraID in
                    self?.requestCameraKeyFrame(cameraID: cameraID)
                },
                talkbackURL: { [weak self] cameraID in
                    guard let self,
                          let camera = self.cameras.first(where: { $0.id == cameraID }),
                          camera.isDoorbell,
                          let url = try? RTSPURL(camera.rtspURL) else { return nil }
                    return url
                },
                hksv1799Handlers: hksv1799Handlers,
                multiTierHandlers: multiTierHandlers,
                webRTCHandlers: webRTCHandlers
            )
            let port = UInt16(clamping: homeKitBridge.port)
            let configuration = HAPServerConfiguration(name: homeKitBridge.name, port: port, maxPairings: 16)
            var server = HAPServer(store: store, configuration: configuration, delegate: delegate)
            do {
                try await server.start()
            } catch HAPServerError.listenerFailed {
                // Port busy: let the system choose a free port; Bonjour still advertises it.
                server = HAPServer(
                    store: store,
                    configuration: HAPServerConfiguration(name: homeKitBridge.name, port: 0, maxPairings: 16),
                    delegate: delegate
                )
                try await server.start()
            }
            if generation != homeKitGeneration || Task.isCancelled {
                await server.stop()
                return
            }
            homeKitServer = server
            homeKitDelegate = delegate
            self.hksv1799Handlers = hksv1799Handlers
            self.hksv1799SensorSizes = hksv1799SensorSizes
            homeKitMotionIIDs = Self.motionCharacteristicIndex(in: accessoryDatabase)
            homeKitDoorbellIIDs = Self.doorbellCharacteristicIndex(in: accessoryDatabase)
            reconcileHomeKitRecordingPipelines()
            reloadHomeKitFromDatabase()
            let status = await server.currentStatus()
            if generation == homeKitGeneration {
                homeKitRuntime = .running(port: Int(status.port ?? 0))
                homeKitAddresses = status.connectionAddresses
            }
            startHomeKitMonitor(server: server, generation: generation)
        } catch {
            if generation == homeKitGeneration {
                homeKitRuntime = .failed(error.localizedDescription)
            }
        }
    }

    private func startHomeKitMonitor(server: HAPServer, generation: Int) {
        homeKitMonitorTask?.cancel()
        homeKitMonitorTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, let self, self.homeKitGeneration == generation else { break }
                let status = await server.currentStatus()
                guard self.homeKitGeneration == generation else { break }
                let runtime: HomeKitBridgeRuntime = status.isRunning
                    ? .running(port: Int(status.port ?? 0))
                    : .stopped
                if self.homeKitRuntime != runtime {
                    self.homeKitRuntime = runtime
                }
                if self.homeKitAddresses != status.connectionAddresses {
                    self.homeKitAddresses = status.connectionAddresses
                }
                self.reloadHomeKitFromDatabase()
            }
        }
    }

    private func reloadHomeKitFromDatabase() {
        if let bridge = try? database.homeKitBridge(), bridge != homeKitBridge {
            homeKitBridge = bridge
        }
        if let pairings = try? database.homeKitPairings(), pairings != homeKitPairings {
            homeKitPairings = pairings
        }
    }

    /// Smallest unused HAP accessory ID (≥ 2; aid 1 is the bridge). AIDs of
    /// disabled cameras stay reserved so re-enabling never renumbers anyone.
    private func allocateHomeKitAID() -> Int {
        var aid = 2
        let used = Set(cameras.compactMap(\.homeKitAID))
        while used.contains(aid) { aid += 1 }
        return aid
    }

    private func makeHomeKitAccessoryDatabase(identity: HAPBridgeIdentity) -> HAPAccessoryDatabase {
        let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.1.0"
        let specs: [HAPCameraAccessorySpec] = cameras.compactMap { camera in
            guard camera.homeKitEnabled else { return nil }
            // Persist a stable aid on first exposure; never renumber afterwards.
            var camera = camera
            if camera.homeKitAID == nil {
                camera.homeKitAID = allocateHomeKitAID()
                if let index = cameras.firstIndex(where: { $0.id == camera.id }) {
                    cameras[index].homeKitAID = camera.homeKitAID
                }
                try? database.saveCamera(camera)
            }
            let model = camera.model.trimmingCharacters(in: .whitespacesAndNewlines)
            return HAPCameraAccessorySpec(
                id: camera.id,
                name: camera.name,
                manufacturer: "SwiftNVR",
                model: model.isEmpty ? "RTSP Camera" : model,
                firmwareRevision: version,
                serialNumber: camera.id,
                streaming: .live(resolution: camera.resolution),
                aid: camera.homeKitAID,
                isDoorbell: camera.isDoorbell,
                hksvVersion: camera.hksvVersion,
                codec: camera.codec
            )
        }
        return HAPCameraAccessoryBuilder.bridgeDatabase(
            identity: identity,
            cameras: specs,
            firmwareRevision: version
        )
    }

    private static func motionCharacteristicIndex(in database: HAPAccessoryDatabase) -> [String: (aid: Int, iid: Int)] {
        var result: [String: (aid: Int, iid: Int)] = [:]
        for accessory in database.accessories where accessory.aid != 1 {
            let serial = accessory.services
                .flatMap(\.characteristics)
                .first { $0.type == HAPCharacteristicType.serialNumber }?
                .value?
                .stringValue
            guard let cameraID = serial,
                  let motionService = accessory.services.first(where: { $0.type == HAPServiceType.motionSensor }),
                  let motion = motionService.characteristics.first(where: { $0.type == HAPCharacteristicType.motionDetected }) else {
                continue
            }
            result[cameraID] = (accessory.aid, motion.iid)
        }
        return result
    }

    private static func doorbellCharacteristicIndex(in database: HAPAccessoryDatabase) -> [String: (aid: Int, iid: Int)] {
        var result: [String: (aid: Int, iid: Int)] = [:]
        for accessory in database.accessories where accessory.aid != 1 {
            let serial = accessory.services
                .flatMap(\.characteristics)
                .first { $0.type == HAPCharacteristicType.serialNumber }?
                .value?
                .stringValue
            guard let cameraID = serial,
                  let doorbell = accessory.services.first(where: { $0.type == HAPServiceType.doorbell }),
                  let switchEvent = doorbell.characteristics.first(where: { $0.type == HAPCharacteristicType.programmableSwitchEvent }) else {
                continue
            }
            result[cameraID] = (accessory.aid, switchEvent.iid)
        }
        return result
    }

    private static func cameraIDByAID(in database: HAPAccessoryDatabase) -> [Int: String] {
        var result: [Int: String] = [:]
        for accessory in database.accessories where accessory.aid != 1 {
            let serial = accessory.services
                .flatMap(\.characteristics)
                .first { $0.type == HAPCharacteristicType.serialNumber }?
                .value?
                .stringValue
            if let cameraID = serial, !cameraID.isEmpty {
                result[accessory.aid] = cameraID
            }
        }
        return result
    }

    private func homeKitSnapshotJPEG(cameraID: String, width: Int, height: Int) async -> Data? {
        guard camera(withID: cameraID) != nil else { return nil }
        let requested = max(width, height)
        let maxPixelSize = min(max(requested, 320), 1920)
        if let cached = homeKitSnapshotCache[cameraID]?[maxPixelSize],
           Date().timeIntervalSince(cached.generatedAt) < Self.homeKitSnapshotCacheTTL {
            return cached.data
        }
        // UI previews are off while the window is closed; ask the camera pipeline for one
        // fresh frame on demand so HomeKit snapshots still work after a camera reconnect.
        var frame = frameStore.latestFrame(for: cameraID)
        if let pipeline = pipelines[cameraID]?.pipeline {
            let stale = frame.map { Date().timeIntervalSince($0.timestamp) > 2.0 } ?? true
            if stale {
                pipeline.requestPreview()
                let waitStart = Date()
                for _ in 0..<20 {
                    try? await Task.sleep(for: .milliseconds(50))
                    if let latest = frameStore.latestFrame(for: cameraID),
                       latest.timestamp >= waitStart.addingTimeInterval(-0.1) {
                        frame = latest
                        break
                    }
                    if frame == nil { frame = frameStore.latestFrame(for: cameraID) }
                }
            }
        }
        guard let frame else { return nil }
        let image = frame.image
        // Resize + JPEG encode can take milliseconds per snapshot; keep it off the main actor
        // so HomeKit snapshot bursts don't stall UI/event updates.
        let data = await Task.detached(priority: .userInitiated) {
            SnapshotStore.jpegData(from: image, maxPixelSize: maxPixelSize, quality: 0.8)
        }.value
        if let data {
            var bySize = homeKitSnapshotCache[cameraID] ?? [:]
            bySize[maxPixelSize] = (generatedAt: Date(), data: data)
            // Keep at most three sizes per camera; drop the stalest.
            while bySize.count > 3, let stalest = bySize.min(by: { $0.value.generatedAt < $1.value.generatedAt })?.key {
                bySize.removeValue(forKey: stalest)
            }
            homeKitSnapshotCache[cameraID] = bySize
        }
        return data
    }

    private func handleHKSVStateChange(_ cameraID: String, _ state: HKSVCameraRecordingState) {
        homeKitHKSVStates[cameraID] = state
        do {
            try database.saveHomeKitCameraRecordingState(state, cameraID: cameraID)
        } catch {
            errorMessage = error.localizedDescription
        }
        reconcileHomeKitRecordingPipelines()
    }

    private func reconcileHomeKitRecordingPipelines() {
        // 17.99 cameras record through their HKSV1799RecordingHandler's CMAF buffer,
        // never through the classic HKSVRecordingPipeline.
        let exposed = Set(cameras.filter { $0.homeKitEnabled && $0.isLive && $0.hksvVersion == .classic }.map(\.id))
        var desired: [String: HKSVRecordingPipelineConfiguration] = [:]
        if homeKitBridge.enabled, let delegate = homeKitDelegate {
            for cameraID in exposed {
                guard let request = delegate.recordingPipelineRequest(for: cameraID),
                      let configuration = HKSVRecordingPipelineConfiguration(
                          selected: request.selected,
                          audioEnabled: request.audioEnabled
                      ) else { continue }
                desired[cameraID] = configuration
            }
        }
        for (cameraID, handle) in homeKitRecordingPipelines {
            guard desired[cameraID] != handle.configuration else { continue }
            homeKitLog.notice("HKSV pipeline removed camera=\(cameraID, privacy: .public) desired=\(desired[cameraID] != nil, privacy: .public)")
            removeHomeKitRecordingPipeline(cameraID: cameraID, reason: .notAllowed)
        }
        for (cameraID, configuration) in desired where homeKitRecordingPipelines[cameraID] == nil {
            guard let pipeline = try? HKSVRecordingPipeline(configuration: configuration) else {
                homeKitLog.error("HKSV pipeline create failed camera=\(cameraID, privacy: .public) \(configuration.videoWidth, privacy: .public)x\(configuration.videoHeight, privacy: .public)")
                continue
            }
            homeKitLog.notice("HKSV pipeline created camera=\(cameraID, privacy: .public) \(configuration.videoWidth, privacy: .public)x\(configuration.videoHeight, privacy: .public) audio=\(configuration.audioEnabled, privacy: .public) hardware=\(pipeline.isHardwareAccelerated, privacy: .public)")
            homeKitRecordingPipelines[cameraID] = HomeKitRecordingHandle(
                pipeline: pipeline,
                configuration: configuration
            )
        }
        // Keep HomeKit taps installed only for cameras that are actually exposed (or recording)
        // so unexposed cameras pay zero per-frame tap overhead.
        for (cameraID, handle) in pipelines {
            installHomeKitTaps(on: handle.pipeline, cameraID: cameraID)
        }
        if homeKitRecorderWatchdog == nil, !homeKitRecordingPipelines.isEmpty {
            homeKitRecorderWatchdog = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(30))
                    await self?.rebuildStalledHomeKitRecorders()
                }
            }
        }
    }

    private func removeHomeKitRecordingPipeline(cameraID: String, reason: HDSCloseReason) {
        guard let handle = homeKitRecordingPipelines.removeValue(forKey: cameraID) else { return }
        Task { await handle.pipeline.stop() }
        if let handler = homeKitDataStreamHandler {
            Task { await handler.closeStream(cameraID: cameraID, reason: reason) }
        }
        if let cameraPipeline = pipelines[cameraID]?.pipeline {
            installHomeKitTaps(on: cameraPipeline, cameraID: cameraID)
        }
    }

    /// A recorder that stops encoding while its camera streams keeps serving the hub the same
    /// old prebuffer, so replace it.
    private func rebuildStalledHomeKitRecorders() async {
        var stalled = false
        for (cameraID, handle) in homeKitRecordingPipelines {
            let frames = await handle.pipeline.encodedVideoFrameCount
            let error = await handle.pipeline.lastErrorDescription
            // The recorder may have been replaced while we were awaiting it.
            guard homeKitRecordingPipelines[cameraID]?.pipeline === handle.pipeline else { continue }
            let dropped = handle.pipeline.droppedVideoFrameCount
            if dropped > handle.checkedDropCount {
                homeKitLog.notice("HKSV encoder falling behind camera=\(cameraID, privacy: .public) dropped=\(dropped - handle.checkedDropCount, privacy: .public) encoded=\(frames - (handle.checkedFrameCount ?? 0), privacy: .public)")
                homeKitRecordingPipelines[cameraID]?.checkedDropCount = dropped
            }
            guard cameraStatus[cameraID]?.isStreaming == true else {
                homeKitRecordingPipelines[cameraID]?.checkedFrameCount = nil
                continue
            }
            guard handle.checkedFrameCount == frames else {
                homeKitRecordingPipelines[cameraID]?.checkedFrameCount = frames
                continue
            }
            homeKitLog.error("HKSV pipeline stalled, rebuilding camera=\(cameraID, privacy: .public) frames=\(frames, privacy: .public) error=\(error ?? "none", privacy: .public)")
            removeHomeKitRecordingPipeline(cameraID: cameraID, reason: .unexpectedFailure)
            stalled = true
        }
        if stalled {
            reconcileHomeKitRecordingPipelines()
        }
    }

    private func clearHomeKitRecordingPipelines() {
        let existing = homeKitRecordingPipelines
        homeKitRecordingPipelines.removeAll()
        for (cameraID, handle) in existing {
            Task { await handle.pipeline.stop() }
            if let handler = homeKitDataStreamHandler {
                Task { await handler.closeStream(cameraID: cameraID, reason: .cancelled) }
            }
        }
        for (cameraID, handle) in pipelines {
            installHomeKitTaps(on: handle.pipeline, cameraID: cameraID)
        }
    }

    private func installHomeKitTaps(on pipeline: CameraPipeline, cameraID: String) {
        let router = homeKitMediaRouter
        let delegate = homeKitDelegate
        let recorder = homeKitRecordingPipelines[cameraID]?.pipeline
        let exposed = homeKitBridge.enabled && (cameras.first(where: { $0.id == cameraID })?.homeKitEnabled ?? false)
        guard exposed || recorder != nil else {
            pipeline.setVideoTap(nil)
            pipeline.setDecodedFrameTap(nil)
            pipeline.setAudioTap(nil)
            pipeline.setEncodedAudioTap(nil)
            pipeline.setDecodedAudioDemand(nil)
            return
        }
        // Raw encoded audio: 17.99 cameras feed their CMAF buffer; classic cameras pass AAC
        // straight into the classic HKSV recorder when the hub profile matches the camera.
        let handler1799 = hksv1799Handlers[cameraID]
        let recordingConfiguration = homeKitRecordingPipelines[cameraID]?.configuration
        if let handler1799 {
            pipeline.setEncodedAudioTap { frame in
                handler1799.enqueueEncodedAudio(frame)
            }
        } else if let recorder {
            pipeline.setEncodedAudioTap { frame in
                recorder.feed(encodedAudio: frame)
            }
        } else {
            pipeline.setEncodedAudioTap(nil)
        }
        // PCM audio is only decoded when a live HomeKit stream, UI audio preview (checked in
        // the pipeline) or a recorder that must re-encode it needs it. Compatible AAC cameras
        // go through the encoded tap above instead.
        let is1799 = handler1799 != nil
        pipeline.setDecodedAudioDemand { [weak pipeline, weak router] in
            if is1799 { return true }
            if router?.hasAudioConsumers(cameraID: cameraID) == true { return true }
            if let recordingConfiguration, recordingConfiguration.audioEnabled {
                guard let info = pipeline?.audioCodecInfo,
                      HKSVRecordingPipeline.supportsAACPassThrough(audio: info, configuration: recordingConfiguration) else {
                    return true
                }
            }
            return false
        }
        pipeline.setVideoTap { frame in
            router.handleVideo(cameraID: cameraID, frame: frame)
            delegate?.feed1799Video(cameraID: cameraID, frame: frame)
            delegate?.feedMultiTierVideo(cameraID: cameraID, frame: frame)
        }
        // Decoded frames feed the live-view transcoder (when a HomeKit live stream is active)
        // and the HKSV recording pipeline (when recording is armed), sharing one scaled frame
        // when both target the same output size.
        pipeline.setDecodedFrameTap { pixelBuffer, timestamp in
            router.handleDecodedVideo(
                cameraID: cameraID,
                pixelBuffer: pixelBuffer,
                timestamp: timestamp,
                hksv: recorder
            )
            delegate?.feedMultiTierDecoded(cameraID: cameraID, frame: DecodedVideoFrame(pixelBuffer: pixelBuffer, timestamp: timestamp))
            delegate?.feedWebRTCDecoded(cameraID: cameraID, frame: DecodedVideoFrame(pixelBuffer: pixelBuffer, timestamp: timestamp))
        }
        pipeline.setAudioTap { tap in
            router.handleAudio(cameraID: cameraID, tap: tap)
            recorder?.feed(audio: tap.chunk, timestamp: tap.timestamp)
            delegate?.feed1799Audio(cameraID: cameraID, tap: tap)
            delegate?.feedMultiTierAudio(cameraID: cameraID, tap: tap)
            delegate?.feedWebRTCAudio(cameraID: cameraID, tap: tap)
        }
    }

    /// Forwards detection-driven motion to HomeKit. Classic cameras are
    /// unaffected. For 17.99 cameras, `active: true` is gated by the hub's
    /// Camera Zones: the motion notify and the HKSV1799 buffer motion event
    /// both flow through `setMotion1799`, so dropping the call suppresses
    /// both. Zones are fetched at event time (`currentMotionZones()`) rather
    /// than cached, so hub zone writes apply immediately; the cost is one
    /// actor hop and a small zones copy per motion transition (callers only
    /// reach here when the visible track list changes), for 17.99 cameras only.
    /// `centers` are the normalised bounding-box centres of the visible
    /// detections; any passing centre allows the motion. With no centre
    /// (e.g. camera-forwarded ONVIF motion) the check fails open, logged once.
    private func notifyHomeKitMotion(cameraID: String, active: Bool, centers: [CGPoint] = []) {
        if let handler = hksv1799Handlers[cameraID] {
            if !active {
                // Turning motion off is never zone-gated: it must clear any
                // state set by an earlier, allowed detection.
                Task { await homeKitDelegate?.setMotion1799(cameraID: cameraID, active: false) }
                return
            }
            let sensorSize = hksv1799SensorSizes[cameraID] ?? (width: 1920, height: 1080)
            Task { [weak self] in
                guard let self, let delegate = self.homeKitDelegate else { return }
                let current = await handler.currentMotionZones()
                let filter = MotionZoneFilter(
                    active: current.active,
                    zones: current.zones,
                    sensorWidth: sensorSize.width,
                    sensorHeight: sensorSize.height
                )
                guard filter.isFiltering else {
                    await delegate.setMotion1799(cameraID: cameraID, active: true)
                    return
                }
                guard !centers.isEmpty else {
                    if self.motionZoneFailOpenLogged.insert(cameraID).inserted {
                        homeKitLog.notice("motion zone check skipped (no detection centre, failing open) camera=\(cameraID, privacy: .public)")
                    }
                    await delegate.setMotion1799(cameraID: cameraID, active: true)
                    return
                }
                if centers.contains(where: filter.allows) {
                    await delegate.setMotion1799(cameraID: cameraID, active: true)
                } else {
                    homeKitLog.notice("motion suppressed by HomeKit zones camera=\(cameraID, privacy: .public)")
                    // Clear any state set by an earlier, allowed detection.
                    await delegate.setMotion1799(cameraID: cameraID, active: false)
                }
            }
            return
        }
        if let delegate = homeKitDelegate, delegate.has1799Handler(cameraID: cameraID) {
            // Defensive fallback if a handler exists but was not retained
            // here: preserve the previous ungated behaviour.
            Task { await delegate.setMotion1799(cameraID: cameraID, active: active) }
            return
        }
        guard let server = homeKitServer,
              let target = homeKitMotionIIDs[cameraID],
              homeKitMotionState[cameraID] != active else { return }
        homeKitMotionState[cameraID] = active
        homeKitLog.notice("motion notify camera=\(cameraID, privacy: .public) aid=\(target.aid, privacy: .public) iid=\(target.iid, privacy: .public) active=\(active, privacy: .public)")
        homeKitDelegate?.setValue(.bool(active), aid: target.aid, iid: target.iid)
        Task {
            await server.notify(aid: target.aid, iid: target.iid, value: .bool(active))
        }
    }

    /// Fires the HomeKit Doorbell service's ProgrammableSwitchEvent (0 = single press) so the
    /// Home app shows a doorbell notification and the hub pulls an HKSV doorbell clip.
    private func notifyHomeKitDoorbellPress(cameraID: String) {
        guard let server = homeKitServer,
              let target = homeKitDoorbellIIDs[cameraID] else { return }
        homeKitLog.notice("doorbell notify camera=\(cameraID, privacy: .public) aid=\(target.aid, privacy: .public) iid=\(target.iid, privacy: .public)")
        Task {
            await server.notify(aid: target.aid, iid: target.iid, value: .int(0))
        }
    }

    // MARK: - Derived state

    var inboxEvents: [DetectionEvent] {
        events.filter(\.inInbox)
    }

    var unreviewedCount: Int {
        var count = 0
        for event in events where event.inInbox && !event.reviewed {
            count += 1
        }
        return count
    }

    var selectedEvent: DetectionEvent? {
        inboxEvents.first { $0.id == selectedEventID } ?? inboxEvents.first
    }

    var filteredEvents: [DetectionEvent] {
        let inbox = inboxEvents
        switch inboxFilter {
        case "People": return inbox.filter { $0.contains(.person) }
        case "Animals": return inbox.filter { $0.contains(.animal) }
        case "Text": return inbox.filter { $0.contains(.text) }
        case "Vehicles": return inbox.filter { $0.contains(.vehicle) }
        case "Motion": return inbox.filter { $0.contains(.motion) }
        default: return inbox
        }
    }

    /// Marks every unreviewed event currently shown in the Inbox as reviewed.
    func markAllInboxReviewed() {
        let visibleIDs = Set(filteredEvents.map(\.id))
        guard !visibleIDs.isEmpty else { return }
        for index in events.indices where visibleIDs.contains(events[index].id) && !events[index].reviewed {
            events[index].reviewed = true
            try? database.saveEvent(events[index])
        }
    }

    /// Manually sends one event to the Inbox (useful when a camera's auto-send is off).
    func sendEventToInbox(_ eventID: String) {
        guard let index = events.firstIndex(where: { $0.id == eventID }) else { return }
        events[index].inInbox = true
        try? database.saveEvent(events[index])
        selectedEventID = eventID
    }

    func camera(withID id: String) -> Camera? {
        cameras.first { $0.id == id }
    }

    func events(forCamera cameraID: String) -> [DetectionEvent] {
        events.filter { $0.cameraID == cameraID }
    }

    func eventsToday(forCamera cameraID: String) -> [DetectionEvent] {
        let calendar = Calendar.current
        return events.filter { $0.cameraID == cameraID && calendar.isDateInToday($0.startedAt) }
    }

    var eventsTodayCount: Int {
        let now = Date()
        let start: Date
        let end: Date
        if now >= cachedTodayStart, now < cachedTodayEnd {
            start = cachedTodayStart
            end = cachedTodayEnd
        } else {
            let calendar = Calendar.autoupdatingCurrent
            start = calendar.startOfDay(for: now)
            end = calendar.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)
            cachedTodayStart = start
            cachedTodayEnd = end
        }
        var count = 0
        for event in events where event.startedAt >= start && event.startedAt < end {
            count += 1
        }
        return count
    }

    var liveCameraCount: Int {
        cameras.filter { cameraStatus[$0.id]?.isStreaming == true }.count
    }

    func regions(forCamera cameraID: String) -> [CameraRegion] {
        regions
            .filter { $0.cameraID == cameraID }
            .sorted { $0.sortOrder < $1.sortOrder }
    }

    // MARK: - Formatting

    nonisolated(unsafe) private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    nonisolated(unsafe) private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "d MMM"
        return formatter
    }()

    nonisolated(unsafe) private static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    func timeText(for date: Date) -> String {
        Self.timeFormatter.string(from: date)
    }

    func clockText(for date: Date) -> String {
        Self.clockFormatter.string(from: date)
    }

    static func durationLabel(_ interval: TimeInterval) -> String {
        let total = Int(max(0, interval).rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func openEvent(for event: DetectionEvent) -> OpenEvent? {
        openEvents[event.cameraID]?.values.first { $0.eventID == event.id }
    }

    /// Seconds the event has been running (or ran for, once finished).
    func durationText(for event: DetectionEvent) -> String {
        if let open = openEvent(for: event) {
            return Self.durationLabel(Date().timeIntervalSince(open.startedAt))
        }
        return Self.durationLabel(event.duration)
    }

    func metaText(for event: DetectionEvent) -> String {
        let day = Calendar.current.isDateInToday(event.startedAt) ? "Today" : Self.dayFormatter.string(from: event.startedAt)
        return "\(day) \(Self.timeFormatter.string(from: event.startedAt)) · \(durationText(for: event)) · \(event.cameraName)"
    }

    /// Snapshot for an event, loaded from disk and kept in a small bounded LRU cache.
    func snapshotImage(for event: DetectionEvent) -> CGImage? {
        if let cached = snapshotCache[event.id] {
            touchSnapshotCache(event.id)
            return cached
        }
        guard let path = event.snapshotPath,
              let image = SnapshotStore.load(path: path, maxPixelSize: 1280) else { return nil }
        storeSnapshotImage(image, for: event.id)
        return image
    }

    private static let snapshotCacheLimit = 48

    private func storeSnapshotImage(_ image: CGImage, for id: String) {
        snapshotCache[id] = image
        snapshotCacheOrder.removeAll { $0 == id }
        snapshotCacheOrder.append(id)
        while snapshotCacheOrder.count > Self.snapshotCacheLimit {
            let evicted = snapshotCacheOrder.removeFirst()
            snapshotCache.removeValue(forKey: evicted)
        }
    }

    private func touchSnapshotCache(_ id: String) {
        snapshotCacheOrder.removeAll { $0 == id }
        snapshotCacheOrder.append(id)
    }

    private func removeSnapshotCache(_ id: String) {
        snapshotCache.removeValue(forKey: id)
        snapshotCacheOrder.removeAll { $0 == id }
    }

    // MARK: - Navigation

    func openCamera(_ id: String) {
        route = .camera(id)
    }

    /// Opens the event's camera and asks its timeline to scroll to that event.
    func openEventInCamera(_ event: DetectionEvent) {
        pendingTimelineEventID = event.id
        route = .camera(event.cameraID)
    }

    func openSettings(_ panel: SettingsPanel, cameraID: String? = nil) {
        settingsPanel = panel
        if let cameraID {
            zonesCameraID = cameraID
        } else if panel == .zones, zonesCameraID == nil {
            zonesCameraID = cameras.first?.id
        }
        route = .settings
    }

    // MARK: - Event mutations

    /// Deletes an event, its snapshot, and any linked recording clips that no other event uses.
    func deleteEvent(_ eventID: String) {
        guard let index = events.firstIndex(where: { $0.id == eventID }) else { return }
        let event = events[index]
        let linkedClips = recordings(forEvent: event)

        if let path = event.snapshotPath {
            SnapshotStore.delete(path: path)
        }
        removeSnapshotCache(eventID)
        events.remove(at: index)
        for (cameraID, handles) in openEvents {
            openEvents[cameraID] = handles.filter { $0.value.eventID != eventID }
        }
        try? database.deleteEvent(id: eventID)

        // Clips are part of events; remove a clip if no remaining event overlaps it.
        for clip in linkedClips {
            let stillUsed = events.contains { clipOverlapsEvent(clip, event: $0) }
            if !stillUsed {
                try? FileManager.default.removeItem(at: clip.url)
            }
        }
        refreshRecordings()

        if selectedEventID == eventID {
            selectedEventID = inboxEvents.first?.id
        }
        if detailEventID == eventID {
            detailEventID = nil
        }
    }

    private func clipOverlapsEvent(_ clip: CameraRecording, event: DetectionEvent) -> Bool {
        guard clip.cameraID == event.cameraID else { return false }
        let eventStart = event.startedAt
        let eventEnd = eventStart.addingTimeInterval(max(event.duration, 1))
        return clip.startedAt < eventEnd && recordingEnd(for: clip) > eventStart
    }

    /// Registers or unregisters the app as a login item (System Settings → General → Login Items).
    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLoginError = SMAppService.mainApp.status == .requiresApproval
                ? "Registered, but approve SwiftNVR in System Settings → General → Login Items to finish enabling launch at login."
                : nil
        } catch {
            launchAtLoginError = "Couldn't update Launch at Login: \(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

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

    /// SwiftUI color scheme derived from the Appearance setting (nil = follow the system).
    var preferredColorScheme: ColorScheme? {
        switch settings.appearance {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    /// Applies the appearance to the whole app (windows, sheets and dynamic Theme colors).
    private func applyAppearance() {
        let appearance: NSAppearance?
        switch settings.appearance {
        case .system: appearance = nil
        case .light: appearance = NSAppearance(named: .aqua)
        case .dark: appearance = NSAppearance(named: .darkAqua)
        }
        NSApplication.shared.appearance = appearance
    }

    func saveSettings() {
        do {
            try database.saveSettings(settings)
            applyAppearance()
            for camera in cameras {
                if let handle = pipelines[camera.id] {
                    handle.pipeline.settings.update(effectiveSettings(for: camera, detecting: !hasSeparateDetection(for: camera)))
                    handle.pipeline.recorder?.setSegmentDuration(TimeInterval(max(1, settings.recordingSegmentMinutes)) * 60)
                }
                if let detection = detectionPipelines[camera.id] {
                    detection.pipeline.settings.update(effectiveSettings(for: camera, detecting: true))
                }
            }
            enforceRetention()
            enforceStorageLimit()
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

    // MARK: - Live pipelines

    /// Global detection settings with per-camera overrides applied.
    private func effectiveSettings(for camera: Camera, detecting: Bool = true) -> AppSettings {
        var effective = settings
        let objects = camera.detectionObjectsOverride ?? settings.enabledObjects
        effective.enabledObjects = Camera.normalizedObjects(objects)
        if let classConfidences = camera.detectionClassConfidences {
            effective.classConfidences.merge(classConfidences) { _, cameraValue in cameraValue }
        }
        if let minSize = camera.detectionMinObjectSizeOverride {
            effective.minObjectSize = minSize
        }
        if let fps = camera.detectionFPSOverride {
            effective.detectionFPS = fps
        }
        if !detecting || !camera.runsDetection {
            effective.enabledObjects = []
        }
        return effective
    }

    /// True when the camera has a separate (lower-resolution) RTSP stream dedicated to detection.
    private func hasSeparateDetection(for camera: Camera) -> Bool {
        camera.hasSeparateDetectionStream && (try? RTSPURL(camera.detectionURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")) != nil
    }

    func startLivePipelines() {
        for camera in cameras where camera.isLive {
            startPipeline(for: camera)
        }
    }

    /// The camera's ONVIF motion events are needed to wake a separate detection stream, or to
    /// stand in for detection when it is off. Without a separate stream detection runs anyway.
    private func needsONVIFMonitor(for camera: Camera) -> Bool {
        camera.detectionTrigger == .onvif && (!camera.isDetecting || hasSeparateDetection(for: camera))
    }

    /// Starts whatever produces detections and motion for a camera whose main pipeline is running.
    private func startDetectionTrigger(for camera: Camera) {
        if needsONVIFMonitor(for: camera) {
            // A separate detection stream stays stopped until the camera reports motion.
            startONVIFMonitor(for: camera)
        } else if camera.runsDetection, hasSeparateDetection(for: camera) {
            startDetectionPipeline(for: camera)
        }
    }

    /// Applies a changed detection setting without reconnecting the main stream.
    private func restartDetectionTrigger(for camera: Camera) {
        guard let handle = pipelines[camera.id] else { return }
        stopONVIFMonitor(for: camera.id)
        stopDetectionPipeline(for: camera.id, finalize: true)
        notifyHomeKitMotion(cameraID: camera.id, active: false)
        let separateDetection = hasSeparateDetection(for: camera)
        separateDetectionCache[camera.id] = separateDetection
        handle.pipeline.settings.update(effectiveSettings(for: camera, detecting: !separateDetection))
        startDetectionTrigger(for: camera)
    }

    private func startPipeline(for camera: Camera) {
        stopPipeline(for: camera.id)
        pipelineGeneration[camera.id, default: 0] += 1
        guard let url = try? RTSPURL(camera.rtspURL) else {
            cameraStatus[camera.id] = .failed("Invalid RTSP URL")
            return
        }
        let recorder: StreamRecorder? = camera.recordingMode == .off
            ? nil
            : StreamRecorder(
                cameraID: camera.id,
                mode: camera.recordingMode,
                directory: recordingsDirectory,
                segmentDuration: TimeInterval(max(1, settings.recordingSegmentMinutes)) * 60
            )
        let separateDetection = hasSeparateDetection(for: camera)
        separateDetectionCache[camera.id] = separateDetection
        let pipeline = CameraPipeline(
            name: camera.name,
            url: url,
            settings: effectiveSettings(for: camera, detecting: !separateDetection),
            regions: regions(forCamera: camera.id),
            recorder: recorder,
            enableDetection: !separateDetection,
            generatePreview: true,
            includeAudio: true,
            tlsTrustPolicy: camera.usesTLS ? camera.rtspTLSTrust : .system
        )
        installHomeKitTaps(on: pipeline, cameraID: camera.id)
        let task = Task { [weak self] in
            for await update in pipeline.updates() {
                guard !Task.isCancelled, let self else { break }
                self.handlePipelineUpdate(update, cameraID: camera.id)
            }
        }
        pipeline.setPreviewInterval(previewInterval(for: camera.id))
        pipeline.setPreviewMaxDimension(previewMaxDimension(for: camera.id))
        pipeline.setAudioPreviewActive(isAudioPreviewCamera(camera.id))
        pipelines[camera.id] = PipelineHandle(pipeline: pipeline, task: task)
        if camera.isDoorbell {
            startDoorbellMonitor(for: camera)
        }
        // A camera that came online after the bridge started (or reconnected) needs its HKSV
        // recording pipeline armed and its decoded frames tapped.
        if homeKitDelegate != nil {
            reconcileHomeKitRecordingPipelines()
        }

        startDetectionTrigger(for: camera)
    }

    // MARK: - ONVIF motion trigger

    /// Subscribes to the camera's ONVIF events for the Reolink-style `Visitor` doorbell topic.
    /// Runs for every doorbell camera independently of local detection/recording settings so a
    /// button press fires the HomeKit Doorbell service (and HKSV doorbell recording) even when
    /// SwiftNVR only acts as a HomeKit bridge.
    private func startDoorbellMonitor(for camera: Camera) {
        stopDoorbellMonitor(for: camera.id)
        guard camera.isDoorbell,
              let connection = camera.resolvedONVIFConnection else { return }
        let cameraID = camera.id
        let monitor = ONVIFMotionMonitor(
            connection: connection,
            onState: { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self, self.camera(withID: cameraID) != nil else { return }
                    homeKitLog.notice("doorbell ONVIF state camera=\(cameraID, privacy: .public) state=\(String(describing: state), privacy: .public)")
                    self.doorbellTriggerStatuses[cameraID] = state
                }
            },
            onMotion: { _ in },
            onDoorbell: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, let camera = self.camera(withID: cameraID), camera.isDoorbell else { return }
                    homeKitLog.notice("doorbell press camera=\(cameraID, privacy: .public)")
                    self.notifyHomeKitDoorbellPress(cameraID: cameraID)
                }
            }
        )
        doorbellTriggerStatuses[cameraID] = .connecting
        let task = Task { await monitor.run() }
        doorbellMonitors[cameraID] = ONVIFMonitorHandle(monitor: monitor, task: task)
    }

    private func stopDoorbellMonitor(for cameraID: String) {
        if let handle = doorbellMonitors.removeValue(forKey: cameraID) {
            handle.monitor.stop()
            handle.task.cancel()
        }
        doorbellTriggerStatuses[cameraID] = nil
    }

    private func startONVIFMonitor(for camera: Camera) {
        stopONVIFMonitor(for: camera.id)
        guard needsONVIFMonitor(for: camera),
              let connection = camera.resolvedONVIFConnection else { return }
        let cameraID = camera.id
        let monitor = ONVIFMotionMonitor(
            connection: connection,
            onState: { [weak self] state in
                Task { @MainActor [weak self] in
                    self?.handleONVIFState(state, cameraID: cameraID)
                }
            },
            onMotion: { [weak self] active in
                Task { @MainActor [weak self] in
                    self?.handleONVIFMotion(active, cameraID: cameraID)
                }
            }
        )
        onvifTriggerStatuses[cameraID] = .connecting
        let task = Task { await monitor.run() }
        onvifMonitors[cameraID] = ONVIFMonitorHandle(monitor: monitor, task: task)
    }

    private func stopONVIFMonitor(for cameraID: String) {
        onvifStopTasks[cameraID]?.cancel()
        onvifStopTasks[cameraID] = nil
        if let handle = onvifMonitors.removeValue(forKey: cameraID) {
            handle.monitor.stop()
            handle.task.cancel()
        }
        onvifMotionActive[cameraID] = nil
        onvifTriggerStatuses[cameraID] = nil
    }

    private func handleONVIFState(_ state: ONVIFTriggerState, cameraID: String) {
        guard let camera = camera(withID: cameraID) else { return }
        onvifTriggerStatuses[cameraID] = state
        if case .unavailable = state {
            if let handle = onvifMonitors.removeValue(forKey: cameraID) {
                handle.monitor.stop()
                handle.task.cancel()
            }
            onvifMotionActive[cameraID] = false
            onvifStopTasks[cameraID]?.cancel()
            onvifStopTasks[cameraID] = nil
            if camera.forwardsCameraMotion {
                // Nothing else can trigger HomeKit for this camera, so keep trying.
                notifyHomeKitMotion(cameraID: cameraID, active: false)
                onvifStopTasks[cameraID] = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(60))
                    guard let self, !Task.isCancelled, let camera = self.camera(withID: cameraID) else { return }
                    self.startONVIFMonitor(for: camera)
                }
            } else if camera.runsDetection, detectionPipelines[cameraID] == nil {
                // Unsupported/unreachable ONVIF must never leave a camera without detection:
                // fall back to always-on detection for this camera.
                startDetectionPipeline(for: camera)
            }
            if !camera.forwardsCameraMotion, (liveTracks[cameraID] ?? []).isEmpty {
                notifyHomeKitMotion(cameraID: cameraID, active: false)
            }
        }
    }

    private func handleONVIFMotion(_ active: Bool, cameraID: String) {
        guard let camera = camera(withID: cameraID), needsONVIFMonitor(for: camera) else { return }
        if active {
            onvifMotionActive[cameraID] = true
            onvifStopTasks[cameraID]?.cancel()
            // Tell HomeKit straight away, like Scrypted does: waiting for the
            // detection pipeline to connect and confirm an object meant HKSV
            // started seconds after the motion (or missed short events). SwiftNVR
            // events still only come from confirmed detections below.
            notifyHomeKitMotion(cameraID: cameraID, active: true)
            if !camera.forwardsCameraMotion, detectionPipelines[cameraID] == nil {
                startDetectionPipeline(for: camera)
            }
            // Safety net for cameras that report motion=true without a matching false.
            onvifStopTasks[cameraID] = Task { [weak self] in
                try? await Task.sleep(for: .seconds(90))
                guard let self, !Task.isCancelled else { return }
                self.onvifMotionActive[cameraID] = false
                if camera.forwardsCameraMotion {
                    self.notifyHomeKitMotion(cameraID: cameraID, active: false)
                } else {
                    self.stopDetectionIfONVIFIdle(cameraID: cameraID)
                }
            }
        } else {
            guard onvifMotionActive[cameraID] == true else { return }
            onvifMotionActive[cameraID] = false
            if camera.forwardsCameraMotion {
                onvifStopTasks[cameraID]?.cancel()
                onvifStopTasks[cameraID] = nil
                notifyHomeKitMotion(cameraID: cameraID, active: false)
            } else {
                scheduleONVIFStop(cameraID: cameraID, delay: 10)
            }
        }
    }

    private func scheduleONVIFStop(cameraID: String, delay: TimeInterval) {
        onvifStopTasks[cameraID]?.cancel()
        onvifStopTasks[cameraID] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            self.stopDetectionIfONVIFIdle(cameraID: cameraID)
        }
    }

    private func stopDetectionIfONVIFIdle(cameraID: String) {
        guard let camera = camera(withID: cameraID), needsONVIFMonitor(for: camera) else { return }
        guard onvifMotionActive[cameraID] != true else { return }
        // Keep detection running while a track/event is still open; check again shortly.
        if !(liveTracks[cameraID] ?? []).isEmpty || !(openEvents[cameraID] ?? [:]).isEmpty {
            scheduleONVIFStop(cameraID: cameraID, delay: 5)
            return
        }
        onvifStopTasks[cameraID] = nil
        if detectionPipelines[cameraID] != nil {
            stopDetectionPipeline(for: cameraID, finalize: true)
        }
        // Reconciling only notifies when the track list changes, so motion reported by the
        // camera with no (or no new) track would otherwise stay on in HomeKit forever.
        notifyHomeKitMotion(cameraID: cameraID, active: false)
    }

    /// Starts a second pipeline on the camera's low-resolution detection stream. It runs Vision
    /// and tracking only; live preview, audio and recording stay on the main stream.
    private func startDetectionPipeline(for camera: Camera) {
        stopDetectionPipeline(for: camera.id, finalize: true)
        pipelines[camera.id]?.pipeline.setExternalObjectsActive(false)
        guard camera.runsDetection,
              let raw = camera.detectionURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = try? RTSPURL(raw) else { return }

        let pipeline = CameraPipeline(
            name: "\(camera.name) (detection)",
            url: url,
            settings: effectiveSettings(for: camera, detecting: true),
            regions: regions(forCamera: camera.id),
            recorder: nil,
            enableDetection: true,
            generatePreview: false,
            includeAudio: false,
            tlsTrustPolicy: raw.lowercased().hasPrefix("rtsps://") ? camera.rtspTLSTrust : .system
        )
        let task = Task { [weak self] in
            for await update in pipeline.updates() {
                guard !Task.isCancelled, let self else { break }
                self.handleDetectionUpdate(update, cameraID: camera.id)
            }
        }
        detectionPipelines[camera.id] = PipelineHandle(pipeline: pipeline, task: task)
    }

    private func stopDetectionPipeline(for cameraID: String, finalize: Bool) {
        detectionPipelines.removeValue(forKey: cameraID)?.task.cancel()
        pipelines[cameraID]?.pipeline.setExternalObjectsActive(false)
        lastReconciledTracks.removeValue(forKey: cameraID)
        separateDetectionCache.removeValue(forKey: cameraID)
        if finalize {
            finalizeOpenEvents(for: cameraID)
            liveTracks[cameraID] = nil
        }
    }

    func stopPipeline(for cameraID: String) {
        homeKitDelegate?.stopStreams(forPipelineCameraID: cameraID)
        pipelines.removeValue(forKey: cameraID)?.task.cancel()
        stopDetectionPipeline(for: cameraID, finalize: false)
        stopONVIFMonitor(for: cameraID)
        // The restarted monitor does not remember this one reported motion, so end it here.
        notifyHomeKitMotion(cameraID: cameraID, active: false)
        stopDoorbellMonitor(for: cameraID)
        audioPlayers.removeValue(forKey: cameraID)?.reset()
        finalizeOpenEvents(for: cameraID)
        frameStore.remove(cameraID)
        lastSidebarFrameUpdate[cameraID] = nil
        liveTracks[cameraID] = nil
        cameraStatus[cameraID] = .idle
    }

    /// Restarts the pipeline for a live camera (e.g. after changing its URL or to retry).
    func reconnectCamera(_ id: String) {
        guard let camera = camera(withID: id) else { return }
        frameStore.remove(id)
        liveTracks[id] = []
        lastReconciledTracks.removeValue(forKey: id)
        startPipeline(for: camera)
    }

    private func recordDetectionLatency(_ latency: Double) {
        smoothedDetectionLatencyMs = smoothedDetectionLatencyMs.map { $0 * 0.8 + latency * 0.2 } ?? latency
        let now = Date()
        // Publish to observers at most once per second instead of at detection rate (up to
        // 60 Hz across 12 cameras), avoiding constant SwiftUI re-evaluation.
        if detectionLatencyMs == nil || now.timeIntervalSince(lastLatencyPublish) >= 1.0 {
            lastLatencyPublish = now
            detectionLatencyMs = smoothedDetectionLatencyMs
        }
    }

    private func eventIndex(for eventID: String) -> Int? {
        if let index = eventIndexByID[eventID], index < events.count, events[index].id == eventID {
            return index
        }
        rebuildEventIndex()
        if let index = eventIndexByID[eventID], index < events.count, events[index].id == eventID {
            return index
        }
        return events.firstIndex(where: { $0.id == eventID })
    }

    private func rebuildEventIndex() {
        eventIndexByID.removeAll(keepingCapacity: true)
        eventIndexByID.reserveCapacity(events.count)
        for (index, event) in events.enumerated() {
            eventIndexByID[event.id] = index
        }
    }

    private func handlePipelineUpdate(_ update: PipelineUpdate, cameraID: String) {
        if let audio = update.audio, isAudioActive(for: cameraID) {
            if audioPlayers[cameraID] == nil {
                audioPlayers[cameraID] = LiveAudioPlayer(
                    muted: mutedCameraIDs.contains(cameraID),
                    volume: Float(liveVolume)
                )
            }
            audioPlayers[cameraID]?.enqueue(audio)
        }
        let statusChanged = cameraStatus[cameraID] != update.status
        if statusChanged {
            cameraStatus[cameraID] = update.status
        }
        if let frame = update.frame {
            frameStore.setFrame(frame, for: cameraID)
            if windowOnScreen {
                let now = Date()
                if now.timeIntervalSince(lastSidebarFrameUpdate[cameraID] ?? .distantPast) >= 1.0 {
                    lastSidebarFrameUpdate[cameraID] = now
                    frameStore.setSidebarFrame(frame, for: cameraID)
                }
            }
        }
        let separateDetection = separateDetectionCache[cameraID] ?? false

        // Track streaming health: reset retry backoff on real video and retry dropped or
        // failed cameras (including connection failures at startup) with increasing delays.
        if update.status.isStreaming, update.frameIndex > 0 {
            if streamingSince[cameraID] == nil {
                streamingSince[cameraID] = Date()
            }
            if reconnectAttempts[cameraID] != nil || reconnectTasks[cameraID] != nil {
                reconnectAttempts[cameraID] = nil
                reconnectTasks[cameraID]?.cancel()
                reconnectTasks[cameraID] = nil
            }
        } else if case .idle = update.status {
            scheduleReconnectIfNeeded(cameraID: cameraID)
        } else if case .failed = update.status {
            scheduleReconnectIfNeeded(cameraID: cameraID)
        }
        if let latency = update.detectionLatencyMs {
            recordDetectionLatency(latency)
        }

        if statusChanged, case .streaming(let width, let height) = update.status, width > 0, height > 0 {
            let resolution = "\(width)×\(height)"
            if let index = cameras.firstIndex(where: { $0.id == cameraID }) {
                var profileChanged = false
                if cameras[index].resolution != resolution {
                    let hadResolution = !cameras[index].resolution.isEmpty
                    cameras[index].resolution = resolution
                    if hadResolution { profileChanged = true }
                }
                if let detected = pipelines[cameraID]?.pipeline.videoCodecInfo {
                    let codec = detected == .hevc ? "H.265" : "H.264"
                    if cameras[index].codec != codec {
                        cameras[index].codec = codec
                        // The 17.99 live handlers bake the source codec hint in when the
                        // bridge starts; a classic live stream reads the pipeline directly.
                        if cameras[index].hksvVersion == .new17_99 { profileChanged = true }
                    }
                }
                try? database.saveCamera(cameras[index])
                if profileChanged && cameras[index].homeKitEnabled {
                    // A camera reconnect/reconfiguration can report a new resolution or codec.
                    // Debounce the bridge restart so a burst of changes doesn't tear down
                    // HomeKit streams and HKSV pipelines once per camera.
                    scheduleHomeKitResolutionRestart()
                }
            }
        }

        if !separateDetection {
            applyTrackerEvents(update.trackerEvents, cameraID: cameraID)
            // Preview updates repeat the tracker's last snapshot; only detection runs may advance
            // event state, otherwise a late preview frame could resurrect a just-ended track.
            if update.detectionLatencyMs != nil {
                reconcileTracks(update.activeTracks, cameraID: cameraID)
            }
        }

        switch update.status {
        case .idle, .failed:
            finalizeOpenEvents(for: cameraID)
            if !separateDetection {
                liveTracks[cameraID] = []
                lastReconciledTracks.removeValue(forKey: cameraID)
                notifyHomeKitMotion(cameraID: cameraID, active: false)
            }
        default:
            break
        }
    }

    private func scheduleHomeKitResolutionRestart() {
        homeKitResolutionRestartTask?.cancel()
        homeKitResolutionRestartTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard let self, !Task.isCancelled, self.homeKitBridge.enabled else { return }
            self.homeKitResolutionRestartTask = nil
            self.homeKitBridge.configNumber += 1
            self.persistHomeKitBridge()
            self.applyHomeKitBridge()
        }
    }

    private func handleDetectionUpdate(_ update: PipelineUpdate, cameraID: String) {
        guard camera(withID: cameraID) != nil else { return }
        if let latency = update.detectionLatencyMs {
            recordDetectionLatency(latency)
        }
        applyTrackerEvents(update.trackerEvents, cameraID: cameraID)
        reconcileTracks(update.activeTracks, cameraID: cameraID)
        // Forward detection activity to the main pipeline's event-mode recorder so recordings
        // still happen when detection runs on the separate substream.
        pipelines[cameraID]?.pipeline.setExternalObjectsActive(!update.activeTracks.isEmpty)
        switch update.status {
        case .idle, .failed:
            pipelines[cameraID]?.pipeline.setExternalObjectsActive(false)
            finalizeOpenEvents(for: cameraID)
            liveTracks[cameraID] = []
            lastReconciledTracks.removeValue(forKey: cameraID)
            notifyHomeKitMotion(cameraID: cameraID, active: false)
        default:
            break
        }
    }

    private func applyTrackerEvents(_ trackerEvents: [TrackerEvent], cameraID: String) {
        for event in trackerEvents {
            switch event.kind {
            case .started:
                createLiveEvent(from: event.track, cameraID: cameraID, at: event.timestamp)
            case .ended:
                finishLiveEvent(trackID: event.track.id, cameraID: cameraID, at: event.timestamp)
            case .updated:
                updateLiveEventBox(track: event.track, cameraID: cameraID)
            }
        }
    }

    /// Refreshes one track's box (and tags, e.g. a face becoming visible) inside its open
    /// event. In-memory only: the event is persisted when its last track ends.
    private func updateLiveEventBox(track: TrackedDetection, cameraID: String) {
        guard let handle = openEvents[cameraID]?[track.id],
              let index = eventIndex(for: handle.eventID) else { return }
        if handle.boxIndex < events[index].boxes.count {
            events[index].boxes[handle.boxIndex] = track.asBoundingBox()
        }
        for tag in track.tags where !events[index].tags.contains(tag) {
            events[index].tags.append(tag)
        }
    }

    /// Keeps event state and the live overlay in sync with the tracker's active tracks.
    ///
    /// A track that was suppressed (e.g. Motion while a Person event is open) or whose event was
    /// ended by a higher-priority object used to leave its box on screen with no event behind it.
    /// Reconciling from the active list guarantees every visible box has an open event and that
    /// Motion starts a fresh event once a higher-priority object leaves if movement continues.
    private func reconcileTracks(_ active: [TrackedDetection], cameraID: String) {
        // Detection runs at up to 5 fps per camera; when the active track list did not change
        // there is nothing to reconcile.
        if lastReconciledTracks[cameraID] == active { return }
        lastReconciledTracks[cameraID] = active
        let now = Date()
        let activeIDs = Set(active.map(\.id))

        // Close events for tracks that are no longer active (fallback if an .ended event was missed).
        if let open = openEvents[cameraID] {
            for trackID in open.keys where !activeIDs.contains(trackID) {
                finishLiveEvent(trackID: trackID, cameraID: cameraID, at: now)
            }
        }
        if var suppressed = suppressedMotionTracks[cameraID] {
            suppressed.formIntersection(activeIDs)
            suppressedMotionTracks[cameraID] = suppressed.isEmpty ? nil : suppressed
        }

        // Process real objects first so Motion always yields to Person/Animal/Vehicle.
        let objects = active.filter { $0.objectClass != .motion }
        let motions = active.filter { $0.objectClass == .motion }
        for track in objects {
            if openEvents[cameraID]?[track.id] == nil {
                createLiveEvent(from: track, cameraID: cameraID, at: now)
            }
        }
        for track in motions {
            if hasOpenObjectEvent(cameraID: cameraID) {
                suppressedMotionTracks[cameraID, default: []].insert(track.id)
                continue
            }
            suppressedMotionTracks[cameraID]?.remove(track.id)
            if openEvents[cameraID]?[track.id] == nil {
                createLiveEvent(from: track, cameraID: cameraID, at: now)
            }
        }

        // Only show boxes that belong to an open, non-suppressed event.
        let open = openEvents[cameraID] ?? [:]
        let suppressed = suppressedMotionTracks[cameraID] ?? []
        let visible = active.filter { open[$0.id] != nil && !suppressed.contains($0.id) }
        if liveTracks[cameraID] != visible {
            liveTracks[cameraID] = visible
        }
        // Don't let an idle detector overwrite motion forwarded from the camera.
        // While the camera itself reports motion, keep HomeKit active even if
        // detection hasn't confirmed an object yet (see handleONVIFMotion).
        if camera(withID: cameraID)?.forwardsCameraMotion != true {
            notifyHomeKitMotion(
                cameraID: cameraID,
                active: !visible.isEmpty || onvifMotionActive[cameraID] == true,
                centers: visible.map { CGPoint(x: $0.boundingBox.midX, y: $0.boundingBox.midY) }
            )
        }
    }

    /// Reconnects a camera whose stream dropped or failed to connect, with capped backoff.
    /// Startup failures are retried too, so a camera that was rebooting or temporarily
    /// unreachable when the app launched recovers on its own.
    private func scheduleReconnectIfNeeded(cameraID: String) {
        streamingSince.removeValue(forKey: cameraID)
        guard camera(withID: cameraID) != nil else { return }
        let generation = pipelineGeneration[cameraID] ?? 0
        reconnectTasks[cameraID]?.cancel()
        let attempt = (reconnectAttempts[cameraID] ?? 0) + 1
        reconnectAttempts[cameraID] = attempt
        let delay: TimeInterval
        switch attempt {
        case 1...3: delay = 3
        case 4...6: delay = 10
        case 7...10: delay = 30
        default: delay = 60
        }
        reconnectTasks[cameraID] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            guard self.camera(withID: cameraID) != nil, self.pipelineGeneration[cameraID] == generation else { return }
            self.reconnectCamera(cameraID)
        }
    }

    private func createLiveEvent(from track: TrackedDetection, cameraID: String, at date: Date) {
        guard let camera = camera(withID: cameraID), openEvents[cameraID]?[track.id] == nil else { return }

        if track.objectClass == .motion {
            // Person/Animal/Vehicle take precedence: while an object event is open, ignore
            // Motion tracks entirely so a passing person is classified as Person only.
            if hasOpenObjectEvent(cameraID: cameraID) {
                suppressedMotionTracks[cameraID, default: []].insert(track.id)
                return
            }
        } else {
            // A real object is now present; end any open Motion event so the two don't overlap.
            finishOpenMotionEvents(cameraID: cameraID, at: date)
            // Several objects at once (a person and an animal, two people, …) share one
            // event: attach this track to the already-open object event instead of
            // starting a parallel event for the same moment.
            if let open = openObjectEvent(cameraID: cameraID) {
                attach(track, to: open.eventID, cameraID: cameraID)
                return
            }
        }

        let eventID = "evt-" + UUID().uuidString
        let center = NormalizedPoint(x: Double(track.boundingBox.midX), y: Double(track.boundingBox.midY))
        let zone = RegionFilter(regions: regions(forCamera: cameraID)).zoneName(at: center) ?? "—"

        // Capture the frame synchronously, but encode/save the JPEG off the main actor so event
        // creation never blocks on image encoding and file I/O.
        let snapshotImage = frameStore.latestImage(for: cameraID)

        let event = DetectionEvent(
            id: eventID,
            title: "\(track.objectClass.title) at \(camera.name)",
            objectClass: track.objectClass,
            objectClasses: [track.objectClass],
            confidence: track.confidence,
            cameraID: cameraID,
            cameraName: camera.name,
            boxes: [track.asBoundingBox()],
            startedAt: date,
            duration: 0,
            zone: zone,
            reviewed: false,
            summary: Self.eventSummary(classes: [track.objectClass], tags: track.tags, text: track.text, cameraName: camera.name),
            snapshotPath: nil,
            tags: track.tags,
            inInbox: camera.sendToInbox
        )
        events.insert(event, at: 0)
        openEvents[cameraID, default: [:]][track.id] = OpenEvent(eventID: eventID, startedAt: date, boxIndex: 0)
        do {
            try database.saveEvent(event)
        } catch {
            errorMessage = error.localizedDescription
        }
        if let snapshotImage {
            saveEventSnapshot(snapshotImage, eventID: eventID)
        }
    }

    private func saveEventSnapshot(_ image: CGImage, eventID: String) {
        Task { [weak self] in
            let path = await Task.detached(priority: .utility) {
                SnapshotStore.save(image, eventID: eventID)
            }.value
            guard let self, let path else { return }
            guard let index = self.eventIndex(for: eventID) else {
                SnapshotStore.delete(path: path)
                return
            }
            self.events[index].snapshotPath = path
            try? self.database.saveEvent(self.events[index])
        }
    }

    /// The open event that currently holds object (non-Motion) tracks, if any.
    private func openObjectEvent(cameraID: String) -> OpenEvent? {
        openEvents[cameraID]?.values.first { handle in
            events.first(where: { $0.id == handle.eventID })?.objectClass != .motion
                && events.first(where: { $0.id == handle.eventID }) != nil
        }
    }

    /// Adds a newly confirmed track to an already-open event: its own box, its class
    /// (if new) and its tags. The event stays open until every attached track ends.
    private func attach(_ track: TrackedDetection, to eventID: String, cameraID: String) {
        guard let camera = camera(withID: cameraID),
              let index = events.firstIndex(where: { $0.id == eventID }) else { return }
        let isNewClass = !events[index].contains(track.objectClass)
        if isNewClass {
            events[index].objectClasses.append(track.objectClass)
        }
        for tag in track.tags where !events[index].tags.contains(tag) {
            events[index].tags.append(tag)
        }
        events[index].boxes.append(track.asBoundingBox())
        events[index].title = "\(events[index].classesLabel) at \(camera.name)"
        events[index].summary = Self.eventSummary(
            classes: events[index].objectClasses,
            tags: events[index].tags,
            text: track.objectClass == .text ? track.text : nil,
            cameraName: camera.name
        )
        openEvents[cameraID, default: [:]][track.id] = OpenEvent(
            eventID: eventID,
            startedAt: events[index].startedAt,
            boxIndex: events[index].boxes.count - 1
        )
        try? database.saveEvent(events[index])
        // A second class means the first snapshot may not show it yet; re-capture so the
        // stored frame contains both objects.
        if isNewClass, let image = frameStore.latestImage(for: cameraID) {
            saveEventSnapshot(image, eventID: eventID)
        }
    }

    private static func eventSummary(classes: [ObjectClass], tags: [String], text: String?, cameraName: String) -> String {
        if classes == [.text], let text, !text.isEmpty {
            return "Text recognized: “\(text)”."
        }
        let titles = classes.map(\.title)
        let joined: String
        if titles.count == 1 {
            joined = titles[0]
        } else if titles.count == 2 {
            joined = "\(titles[0]) and \(titles[1].lowercased())"
        } else {
            joined = titles.dropLast().joined(separator: ", ") + " and \(titles.last!.lowercased())"
        }
        var summary = "\(joined) detected on \(cameraName)."
        if classes.contains(.person), tags.contains("face") {
            summary = summary.replacingOccurrences(of: ".", with: " (face visible).")
        } else if classes == [.vehicle], let detail = tags.first {
            summary = summary.replacingOccurrences(of: ".", with: " (\(detail)).")
        }
        return summary
    }

    private func hasOpenObjectEvent(cameraID: String) -> Bool {
        guard let open = openEvents[cameraID] else { return false }
        return open.values.contains { handle in
            guard let event = events.first(where: { $0.id == handle.eventID }) else { return false }
            return event.objectClass != .motion
        }
    }

    private func finishOpenMotionEvents(cameraID: String, at date: Date) {
        guard let open = openEvents[cameraID] else { return }
        for (trackID, handle) in open {
            guard let event = events.first(where: { $0.id == handle.eventID }),
                  event.objectClass == .motion else { continue }
            finishLiveEvent(trackID: trackID, cameraID: cameraID, at: date)
        }
    }

    private func finishLiveEvent(trackID: Int, cameraID: String, at date: Date) {
        if suppressedMotionTracks[cameraID]?.remove(trackID) != nil { return }
        guard let handle = openEvents[cameraID]?.removeValue(forKey: trackID) else { return }
        // If another track was folded into this same event, keep it open until the last one ends.
        if let open = openEvents[cameraID], open.values.contains(where: { $0.eventID == handle.eventID }) {
            return
        }
        guard let index = events.firstIndex(where: { $0.id == handle.eventID }) else { return }
        // Duration spans from the event's first track, not the last one to end.
        events[index].duration = max(0, date.timeIntervalSince(events[index].startedAt))
        do {
            try database.saveEvent(events[index])
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func finalizeOpenEvents(for cameraID: String) {
        suppressedMotionTracks[cameraID] = nil
        guard let open = openEvents[cameraID], !open.isEmpty else { return }
        let now = Date()
        for (_, handle) in open {
            guard let index = events.firstIndex(where: { $0.id == handle.eventID }) else { continue }
            events[index].duration = max(0, now.timeIntervalSince(events[index].startedAt))
            try? database.saveEvent(events[index])
        }
        openEvents[cameraID] = [:]
    }

    // MARK: - Camera management

    /// Adds an RTSP camera, persists it and starts its pipeline. Throws if a URL is invalid.
    @discardableResult
    func addCamera(name: String, rtspURL: String, detectionURL: String? = nil) throws -> Camera {
        let trimmedURL = rtspURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed = try RTSPURL(trimmedURL)
        let trimmedDetection = detectionURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var finalDetectionURL: String?
        if !trimmedDetection.isEmpty {
            _ = try RTSPURL(trimmedDetection)
            finalDetectionURL = trimmedDetection
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmedName.isEmpty ? "Camera \(cameras.count + 1)" : trimmedName
        let camera = Camera(
            id: "cam-" + UUID().uuidString.prefix(8).lowercased(),
            name: finalName,
            model: "RTSP camera",
            host: parsed.host,
            codec: "H.264",
            resolution: "",
            isDetecting: true,
            sortOrder: (cameras.map(\.sortOrder).max() ?? -1) + 1,
            rtspURL: trimmedURL,
            detectionURL: finalDetectionURL
        )
        try database.saveCamera(camera)
        reload()
        startPipeline(for: camera)
        return camera
    }

    func beginEditingCamera(_ id: String) {
        editingCameraID = id
    }

    /// Controls whether new events from this camera are sent to the Inbox.
    func setCameraSendToInbox(_ id: String, _ value: Bool) {
        guard let index = cameras.firstIndex(where: { $0.id == id }) else { return }
        cameras[index].sendToInbox = value
        do {
            try database.saveCamera(cameras[index])
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Turns detection on or off for one camera and applies it to the running pipeline.
    func setCameraDetecting(_ id: String, _ value: Bool) {
        guard let index = cameras.firstIndex(where: { $0.id == id }) else { return }
        cameras[index].isDetecting = value
        // Turning detection on from the camera page has to actually start it.
        if value, cameras[index].detectionTrigger == .off {
            cameras[index].detectionTrigger = .swiftNVR
        }
        do {
            try database.saveCamera(cameras[index])
        } catch {
            errorMessage = error.localizedDescription
        }
        restartDetectionTrigger(for: cameras[index])
    }

    /// Saves edits to a camera and applies them live. Throws when the name or URL is invalid.
    func updateCamera(
        _ id: String,
        name: String,
        rtspURL: String,
        detectionURL: String?,
        isDetecting: Bool,
        detectionOverride: DetectionOverride?,
        recordingMode: RecordingMode,
        detectionTrigger: DetectionTrigger,
        onvifConnection: ONVIFConnection?,
        homeKitEnabled: Bool = false,
        rtspTLSTrust: RTSPTLSTrustPolicy = .system,
        isDoorbell: Bool = false,
        hksvVersion: HKSVVersion = .classic
    ) throws {
        guard let index = cameras.firstIndex(where: { $0.id == id }) else { return }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { throw CameraEditError.emptyName }

        let previous = cameras[index]
        let trimmedURL = rtspURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed = try RTSPURL(trimmedURL)
        let newURL = trimmedURL
        let newHost = parsed.host

        let trimmedDetection = detectionURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var newDetectionURL: String?
        if trimmedDetection.isEmpty {
            newDetectionURL = nil
        } else {
            _ = try RTSPURL(trimmedDetection)
            newDetectionURL = trimmedDetection
        }

        cameras[index].name = trimmedName
        cameras[index].rtspURL = newURL
        cameras[index].host = newHost
        cameras[index].detectionURL = newDetectionURL
        cameras[index].isDetecting = isDetecting
        cameras[index].detectionObjectsOverride = detectionOverride?.enabledObjects
        cameras[index].detectionClassConfidences = detectionOverride?.classConfidences
        cameras[index].detectionMinObjectSizeOverride = detectionOverride?.minObjectSize
        cameras[index].detectionFPSOverride = detectionOverride?.detectionFPS
        cameras[index].recordingMode = recordingMode
        cameras[index].detectionTrigger = detectionTrigger
        cameras[index].onvifConnection = onvifConnection
        cameras[index].homeKitEnabled = homeKitEnabled
        cameras[index].isDoorbell = isDoorbell
        cameras[index].hksvVersion = hksvVersion
        // Keep system trust unless the camera actually uses TLS, so a stray stored pin cannot
        // weaken an unencrypted stream's (non-existent) verification.
        cameras[index].rtspTLSTrust = cameras[index].usesTLS ? rtspTLSTrust : .system

        let updated = cameras[index]
        try database.saveCamera(updated)

        if previous.name != trimmedName {
            for eventIndex in events.indices where events[eventIndex].cameraID == id {
                events[eventIndex].cameraName = trimmedName
                try? database.saveEvent(events[eventIndex])
            }
        }

        if previous.rtspURL != newURL || previous.detectionURL != newDetectionURL
            || previous.recordingMode != recordingMode
            || previous.rtspTLSTrust != updated.rtspTLSTrust {
            startPipeline(for: updated)
        } else {
            if previous.isDetecting != updated.isDetecting
                || previous.detectionTrigger != updated.detectionTrigger
                || previous.onvifConnection != updated.onvifConnection {
                restartDetectionTrigger(for: updated)
            } else if hasSeparateDetection(for: updated) {
                detectionPipelines[id]?.pipeline.settings.update(effectiveSettings(for: updated, detecting: true))
                pipelines[id]?.pipeline.settings.update(effectiveSettings(for: updated, detecting: false))
            } else {
                pipelines[id]?.pipeline.settings.update(effectiveSettings(for: updated))
            }
            if previous.onvifConnection != updated.onvifConnection, updated.isDoorbell {
                startDoorbellMonitor(for: updated)
            }
        }

        if previous.homeKitEnabled != homeKitEnabled || previous.name != trimmedName
            || previous.isDoorbell != updated.isDoorbell || previous.hksvVersion != hksvVersion {
            homeKitBridge.configNumber += 1
            persistHomeKitBridge()
            applyHomeKitBridge()
        }
        if previous.isDoorbell != updated.isDoorbell {
            if updated.isDoorbell {
                startDoorbellMonitor(for: updated)
            } else {
                stopDoorbellMonitor(for: id)
            }
        }
    }

    /// Removes a camera, stops its pipeline and deletes its events, regions and snapshots.
    func removeCamera(_ id: String) {
        guard cameras.contains(where: { $0.id == id }) else { return }
        reconnectTasks.removeValue(forKey: id)?.cancel()
        reconnectAttempts[id] = nil
        streamingSince[id] = nil
        stopPipeline(for: id)
        if let handle = homeKitRecordingPipelines.removeValue(forKey: id) {
            Task { await handle.pipeline.stop() }
            if let handler = homeKitDataStreamHandler {
                Task { await handler.closeStream(cameraID: id, reason: .cancelled) }
            }
        }
        let hadHomeKit = cameras.first(where: { $0.id == id })?.homeKitEnabled ?? false
        homeKitHKSVStates.removeValue(forKey: id)
        homeKitMotionIIDs.removeValue(forKey: id)
        homeKitDoorbellIIDs.removeValue(forKey: id)
        try? database.deleteHomeKitCameraRecordingState(cameraID: id)
        for event in events where event.cameraID == id {
            if let path = event.snapshotPath { SnapshotStore.delete(path: path) }
            removeSnapshotCache(event.id)
        }
        cameras.removeAll { $0.id == id }
        events.removeAll { $0.cameraID == id }
        regions.removeAll { $0.cameraID == id }
        try? database.deleteCamera(id: id)
        try? database.deleteHKSVIngestCredentials(cameraID: id)
        try? database.deleteEvents(cameraID: id)
        try? database.deleteRegions(cameraID: id)
        try? FileManager.default.removeItem(at: recordingsDirectory.appendingPathComponent(id))
        refreshRecordings()

        if editingCameraID == id { editingCameraID = nil }
        if zonesCameraID == id { zonesCameraID = cameras.first?.id }
        if case .camera(let routeID) = route, routeID == id { route = .live }
        if selectedEventID == nil || !inboxEvents.contains(where: { $0.id == selectedEventID }) {
            selectedEventID = inboxEvents.first?.id
        }
        if hadHomeKit {
            homeKitBridge.configNumber += 1
            persistHomeKitBridge()
            applyHomeKitBridge()
        }
    }

    // MARK: - Zones & masks

    @discardableResult
    func addRegion(cameraID: String, kind: RegionKind, points: [NormalizedPoint], name: String? = nil) -> CameraRegion {
        let existing = regions(forCamera: cameraID)
        let defaultName = "\(kind.title) \(existing.filter { $0.kind == kind }.count + 1)"
        let region = CameraRegion(
            id: "reg-" + UUID().uuidString.prefix(8).lowercased(),
            cameraID: cameraID,
            name: name ?? defaultName,
            kind: kind,
            points: points,
            enabled: true,
            sortOrder: (existing.map(\.sortOrder).max() ?? -1) + 1
        )
        regions.append(region)
        persistRegionAndApply(region)
        return region
    }

    func updateRegion(_ region: CameraRegion) {
        guard let index = regions.firstIndex(where: { $0.id == region.id }) else { return }
        regions[index] = region
        persistRegionAndApply(region)
    }

    func deleteRegion(_ id: String) {
        guard let region = regions.first(where: { $0.id == id }) else { return }
        regions.removeAll { $0.id == id }
        try? database.deleteRegion(id: id)
        updatePipelineRegions(region.cameraID)
    }

    private func persistRegionAndApply(_ region: CameraRegion) {
        do {
            try database.saveRegion(region)
        } catch {
            errorMessage = error.localizedDescription
        }
        updatePipelineRegions(region.cameraID)
    }

    private func updatePipelineRegions(_ cameraID: String) {
        pipelines[cameraID]?.pipeline.regions.update(regions(forCamera: cameraID))
        detectionPipelines[cameraID]?.pipeline.regions.update(regions(forCamera: cameraID))
    }

    // MARK: - Recordings

    /// Current recordings root: the user-chosen folder, or the default
    /// Application Support location when no custom path is set.
    var recordingsDirectory: URL {
        AppPaths.recordingsDirectory(customPath: settings.recordingsDirectoryPath)
    }

    var isChangingRecordingsDirectory = false

    /// Moves the recordings root to `newDirectory` (or back to the default when
    /// `nil`), moving existing clips along. Pipelines are stopped first so no
    /// recorder holds an open file in the old location.
    func changeRecordingsDirectory(to newDirectory: URL?) async {
        let newPath = newDirectory?.standardizedFileURL.path
        guard newPath != settings.recordingsDirectoryPath else { return }
        let oldDirectory = recordingsDirectory
        let target = AppPaths.recordingsDirectory(customPath: newPath)
        guard target.standardizedFileURL.path != oldDirectory.standardizedFileURL.path else { return }
        isChangingRecordingsDirectory = true
        defer { isChangingRecordingsDirectory = false }
        for camera in cameras { stopPipeline(for: camera.id) }
        let moved = await Task.detached(priority: .utility) {
            Self.moveRecordings(from: oldDirectory, to: target)
        }.value
        guard moved else {
            errorMessage = "Could not move recordings to \(target.path). The storage location was left unchanged."
            startLivePipelines()
            return
        }
        settings.recordingsDirectoryPath = newPath
        saveSettings()
        startLivePipelines()
        refreshRecordings()
    }

    /// Moves every `*.mp4` from `from/<cameraID>/` into `to/<cameraID>/`, skipping
    /// files already present at the destination. Returns false if any file fails.
    nonisolated private static func moveRecordings(from source: URL, to destination: URL) -> Bool {
        let fm = FileManager.default
        var allSucceeded = true
        guard let cameraDirectories = try? fm.contentsOfDirectory(
            at: source, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return true }
        for cameraDirectory in cameraDirectories {
            guard (try? cameraDirectory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            guard let files = try? fm.contentsOfDirectory(at: cameraDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { continue }
            for file in files where file.pathExtension.lowercased() == "mp4" {
                let target = destination
                    .appendingPathComponent(cameraDirectory.lastPathComponent, isDirectory: true)
                    .appendingPathComponent(file.lastPathComponent)
                if fm.fileExists(atPath: target.path) { continue }
                do {
                    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(at: file, to: target)
                } catch {
                    allSucceeded = false
                }
            }
        }
        return allSucceeded
    }

    func recordings(forCamera cameraID: String) -> [CameraRecording] {
        recordings.filter { $0.cameraID == cameraID }
    }

    /// Clips recorded while an event was happening, using each clip's real duration.
    func recordings(forEvent event: DetectionEvent) -> [CameraRecording] {
        recordings.filter { clipOverlapsEvent($0, event: event) }
            .sorted { $0.startedAt < $1.startedAt }
    }

    /// Rescans the recordings directory off the main actor and applies the result back on it.
    /// Coalesces concurrent requests; UI callers can keep calling this on a timer without
    /// blocking rendering or live previews.
    func refreshRecordings() {
        guard recordingsScanTask == nil else { return }
        let base = recordingsDirectory
        recordingScanTick += 1
        let cached = scannedRecordingFiles
        // Files that stopped growing are reused from the previous scan; do a full re-stat
        // pass about once a minute to catch any external changes.
        let forceRefresh = recordingScanTick % 15 == 0
        recordingsScanTask = Task { [weak self] in
            let files = await Task.detached(priority: .utility) {
                Self.scanRecordingFiles(base: base, cached: cached, forceRefresh: forceRefresh)
            }.value
            guard let self else { return }
            self.recordingsScanTask = nil
            self.applyScannedRecordings(files)
        }
    }

    /// Refreshes recordings and waits for the directory scan to finish (used before building
    /// an export range so recently written files are included).
    func refreshRecordingsAndWait() async {
        refreshRecordings()
        await recordingsScanTask?.value
    }

    nonisolated private static func scanRecordingFiles(
        base: URL,
        cached: [RecordingFileInfo] = [],
        forceRefresh: Bool = false
    ) -> [RecordingFileInfo] {
        let fileManager = FileManager.default
        let now = Date()
        var cachedByPath: [String: RecordingFileInfo] = [:]
        cachedByPath.reserveCapacity(cached.count)
        for info in cached {
            cachedByPath[info.url.path] = info
        }
        var result: [RecordingFileInfo] = []
        guard let cameraDirectories = try? fileManager.contentsOfDirectory(
            at: base, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return result }
        for cameraDirectory in cameraDirectories {
            guard (try? cameraDirectory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            let cameraID = cameraDirectory.lastPathComponent
            // Enumerate names only; per-file stat calls are reserved for new or recently
            // modified files. Finished clips reuse the cached metadata from the prior scan.
            guard let files = try? fileManager.contentsOfDirectory(
                at: cameraDirectory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }
            for file in files where file.pathExtension.lowercased() == "mp4" {
                if !forceRefresh,
                   let existing = cachedByPath[file.path],
                   now.timeIntervalSince(existing.modificationDate) >= 15.0 {
                    result.append(existing)
                    continue
                }
                let values = try? file.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey, .fileSizeKey])
                let creationDate = values?.creationDate ?? values?.contentModificationDate ?? Date.distantPast
                let modificationDate = values?.contentModificationDate ?? creationDate
                let size = Int64(values?.fileSize ?? 0)
                guard size > 0 else { continue }
                result.append(RecordingFileInfo(
                    url: file,
                    cameraID: cameraID,
                    sizeBytes: size,
                    creationDate: creationDate,
                    modificationDate: modificationDate
                ))
            }
        }
        return result
    }

    private func applyScannedRecordings(_ files: [RecordingFileInfo]) {
        scannedRecordingFiles = files
        rebuildRecordingsFromScannedFiles()
        if !hasLoadedRecordingsOnce {
            hasLoadedRecordingsOnce = true
            repairMissingSnapshots()
            enforceRetention()
            enforceStorageLimit()
        }
    }

    private func rebuildRecordingsFromScannedFiles() {
        var found: [CameraRecording] = []
        found.reserveCapacity(scannedRecordingFiles.count)
        var metadataCandidates: [RecordingFileInfo] = []
        let now = Date()

        for file in scannedRecordingFiles {
            // The file's birth time is when the writer opened it. Do not derive the start
            // from modificationDate minus the container duration: some clips carry an
            // inflated header duration (audio timestamps offset from the video clock),
            // which would move the clip minutes earlier and break playback trimming.
            let startedAt = file.creationDate
            let wallDuration = max(0, file.modificationDate.timeIntervalSince(file.creationDate))
            var duration = wallDuration
            if let metadata = recordingMetadata[file.url.path],
               metadata.sizeBytes == file.sizeBytes,
               abs(metadata.modifiedAt.timeIntervalSince(file.modificationDate)) < 0.5,
               metadata.duration > 0.05 {
                // Trust the probed duration only if it fits inside the file's wall-clock
                // lifetime; an inflated one (audio clock offset) falls back to wall time.
                duration = min(metadata.duration, wallDuration + 2)
            } else if now.timeIntervalSince(file.modificationDate) >= 5.0 {
                // Only probe finished clips. Actively written files change size/mtime every few
                // seconds, which previously re-queued an AVURLAsset duration load for every
                // recording camera on every scan.
                metadataCandidates.append(file)
            }
            found.append(CameraRecording(
                id: file.url.path,
                url: file.url,
                cameraID: file.cameraID,
                startedAt: startedAt,
                sizeBytes: file.sizeBytes,
                duration: duration
            ))
        }

        if !recordingMetadata.isEmpty {
            let existing = Set(found.map(\.id))
            recordingMetadata = recordingMetadata.filter { existing.contains($0.key) }
        }
        found.sort { $0.startedAt > $1.startedAt }
        if found != recordings {
            recordings = found
        }
        scheduleMetadataLoads(from: metadataCandidates)
    }

    private func scheduleMetadataLoads(from candidates: [RecordingFileInfo]) {
        pendingMetadataCandidates = candidates.filter { candidate in
            let path = candidate.url.path
            if recordingMetadataInFlight.contains(path) { return false }
            if let metadata = recordingMetadata[path],
               metadata.sizeBytes == candidate.sizeBytes,
               abs(metadata.modifiedAt.timeIntervalSince(candidate.modificationDate)) < 0.5,
               metadata.duration > 0.05 {
                return false
            }
            return true
        }
        loadNextMetadataCandidates()
    }

    private func loadNextMetadataCandidates() {
        while recordingMetadataInFlight.count < 4, let candidate = pendingMetadataCandidates.popLast() {
            let path = candidate.url.path
            guard !recordingMetadataInFlight.contains(path) else { continue }
            if let metadata = recordingMetadata[path],
               metadata.sizeBytes == candidate.sizeBytes,
               abs(metadata.modifiedAt.timeIntervalSince(candidate.modificationDate)) < 0.5,
               metadata.duration > 0.05 {
                continue
            }
            recordingMetadataInFlight.insert(path)
            let url = candidate.url
            let size = candidate.sizeBytes
            let modifiedAt = candidate.modificationDate
            let cameraID = candidate.cameraID
            Task { [weak self] in
                let asset = AVURLAsset(url: url)
                let assetDuration = (try? await asset.load(.duration))?.seconds ?? 0
                guard let self else { return }
                self.recordingMetadataInFlight.remove(path)
                guard assetDuration > 0.05 else {
                    self.loadNextMetadataCandidates()
                    return
                }
                let previous = self.recordingMetadata[path]
                if previous == nil || previous?.sizeBytes != size || abs((previous?.modifiedAt.timeIntervalSince(modifiedAt)) ?? .greatestFiniteMagnitude) >= 0.5 {
                    self.recordingMetadata[path] = RecordingMetadata(duration: assetDuration, sizeBytes: size, modifiedAt: modifiedAt)
                    let updated = CameraRecording(
                        id: path,
                        url: url,
                        cameraID: cameraID,
                        startedAt: modifiedAt.addingTimeInterval(-assetDuration),
                        sizeBytes: size,
                        duration: assetDuration
                    )
                    if let index = self.recordings.firstIndex(where: { $0.id == path }) {
                        self.recordings[index] = updated
                        // Keep the newest-first ordering after the start time moved earlier.
                        self.recordings.sort { $0.startedAt > $1.startedAt }
                    }
                }
                self.loadNextMetadataCandidates()
            }
        }
    }

    func deleteRecording(_ recording: CameraRecording) {
        try? FileManager.default.removeItem(at: recording.url)
        refreshRecordings()
    }

    func deleteAllRecordings() {
        try? FileManager.default.removeItem(at: recordingsDirectory)
        refreshRecordings()
    }

    /// Deletes recordings older than the retention setting. File deletion runs off the main actor.
    func enforceRetention() {
        let cutoff = Date().addingTimeInterval(-TimeInterval(max(1, settings.recordingRetentionDays)) * 86_400)
        let stale = recordings.filter { $0.startedAt < cutoff }.map(\.url)
        guard !stale.isEmpty else { return }
        Task.detached(priority: .utility) { [weak self] in
            var removed = false
            for url in stale {
                do {
                    try FileManager.default.removeItem(at: url)
                    removed = true
                } catch {}
            }
            guard removed else { return }
            Task { @MainActor in self?.refreshRecordings() }
        }
    }

    /// Disk guard: when total SwiftNVR storage exceeds `storageLimitGB`, delete the oldest
    /// recordings (skipping clips currently being written), then the oldest snapshots, until
    /// usage is back under the limit. Disk-usage enumeration and file deletion run off the
    /// main actor so HomeKit request handling is never delayed by file I/O.
    func enforceStorageLimit() {
        guard storageLimitTask == nil else { return }
        storageLimitTask = Task { [weak self] in
            guard let self else { return }
            let directory = self.recordingsDirectory
            let total = await Task.detached(priority: .utility) {
                AppPaths.storageUsageBytes(recordingsDirectory: directory)
            }.value
            self.storageLimitTask = nil
            self.applyStorageLimit(total: total)
        }
    }

    private func applyStorageLimit(total initialTotal: Int64) {
        let limitBytes = Int64(max(5, settings.storageLimitGB)) * AppPaths.bytesPerGigabyte
        guard limitBytes > 0, initialTotal > limitBytes else { return }

        // Candidate recordings come from the in-memory index (no file I/O on the main actor).
        let recordingCandidates: [(url: URL, size: Int64)] = recordings
            .sorted { $0.startedAt < $1.startedAt }
            .map { ($0.url, max(0, $0.sizeBytes)) }

        Task.detached(priority: .utility) { [weak self] in
            let removed = Self.deleteOldestStorage(
                toFit: limitBytes,
                fromTotal: initialTotal,
                recordings: recordingCandidates,
                snapshotsDirectory: AppPaths.snapshotsDirectory()
            )
            guard removed else { return }
            Task { @MainActor in self?.refreshRecordings() }
        }
    }

    /// Deletes the oldest recordings, then the oldest snapshots, until `total` is under `limit`.
    /// Files modified in the last 3 seconds (still being written) are never touched. Snapshots
    /// count toward the measured total but were previously never pruned, so with the limit
    /// reached they would push recordings down to near-zero; now they age out the same way.
    private nonisolated static func deleteOldestStorage(
        toFit limitBytes: Int64,
        fromTotal initialTotal: Int64,
        recordings: [(url: URL, size: Int64)],
        snapshotsDirectory: URL
    ) -> Bool {
        var total = initialTotal
        var removed = false
        let fm = FileManager.default
        for entry in recordings {
            guard total > limitBytes else { break }
            // Do not delete a clip that is still being finalized by AVAssetWriter.
            if let modified = try? entry.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               Date().timeIntervalSince(modified) < 3 {
                continue
            }
            do {
                try fm.removeItem(at: entry.url)
                total -= entry.size
                removed = true
            } catch {}
        }
        if total > limitBytes,
           let enumerator = fm.enumerator(
               at: snapshotsDirectory,
               includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
               options: []
           ) {
            var files: [(url: URL, date: Date, size: Int64)] = []
            for case let url as URL in enumerator {
                let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                files.append((url, values?.contentModificationDate ?? .distantPast, Int64(values?.fileSize ?? 0)))
            }
            files.sort { $0.date < $1.date }
            for file in files {
                guard total > limitBytes else { break }
                guard Date().timeIntervalSince(file.date) >= 3 else { continue }
                do {
                    try fm.removeItem(at: file.url)
                    total -= file.size
                    removed = true
                } catch {}
            }
        }
        return removed
    }

    private func startRecordingsLoop() {
        recordingsTask?.cancel()
        recordingsTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                guard let self, !Task.isCancelled else { break }
                self.refreshRecordings()
                self.enforceRetention()
                tick += 1
                // Disk-usage enumeration walks every stored file; run it rarely (every 5
                // minutes) so it does not compete with recording writes on a busy box.
                if tick % 75 == 0 {
                    self.enforceStorageLimit()
                }
                // Re-extract snapshots for events that never got one (e.g. no frame was
                // available at detection time) once a covering recording exists.
                if tick % 15 == 0 {
                    self.repairMissingSnapshots()
                }
            }
        }
    }

    // MARK: - Software updates

    /// What the update check knows right now, surfaced in Settings → General
    /// and as an indicator in the menu bar.
    enum UpdateStatus: Equatable {
        case idle
        case checking
        case upToDate(Date)
        case available(GitHubRelease)
        case downloading(Double)
        case installing
        case failed(String)
    }

    var currentAppVersion: AppVersion? {
        guard let text = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String else {
            return nil
        }
        return AppVersion(parsing: text)
    }

    private static let updateChannelDefaultsKey = "swift-nvr.updateChannel"

    /// Beta installs start on the Beta channel so they keep receiving beta
    /// updates; stable installs start on Stable. A persisted explicit choice
    /// always wins.
    private func restoreUpdateChannel() {
        if let raw = UserDefaults.standard.string(forKey: Self.updateChannelDefaultsKey),
           let channel = UpdateChannel(rawValue: raw) {
            updateChannel = channel
        } else {
            updateChannel = currentAppVersion?.prerelease != nil ? .beta : .stable
        }
    }

    func setUpdateChannel(_ channel: UpdateChannel) {
        guard channel != updateChannel else { return }
        updateChannel = channel
        UserDefaults.standard.set(channel.rawValue, forKey: Self.updateChannelDefaultsKey)
        Task { await checkForUpdates(manual: true) }
    }

    /// Checks GitHub for a newer release. Automatic checks stay quiet on
    /// failure; manual checks surface the error.
    func checkForUpdates(manual: Bool = false) async {
        if case .checking = updateStatus { return }
        if case .downloading = updateStatus { return }
        if case .installing = updateStatus { return }
        guard let current = currentAppVersion else { return }
        updateStatus = .checking
        do {
            switch try await updateChecker.check(currentVersion: current, channel: updateChannel) {
            case .upToDate:
                updateStatus = .upToDate(Date())
            case .available(let release):
                updateStatus = .available(release)
            }
        } catch {
            updateStatus = manual ? .failed(error.localizedDescription) : .idle
        }
    }

    /// Downloads the pending release, verifies it and replaces the installed
    /// app. On success the app quits and the swap helper relaunches the new
    /// version; this function only returns when installation fails.
    func installAvailableUpdate() async {
        guard case .available(let release) = updateStatus else { return }
        do {
            try await updateInstaller.install(release: release) { fraction in
                self.updateStatus = .downloading(fraction)
            }
            updateStatus = .installing
        } catch {
            updateStatus = .failed(error.localizedDescription)
        }
    }

    /// First check shortly after launch, then every six hours.
    private func startUpdateLoop() {
        updateTask?.cancel()
        updateTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled else { return }
            await self?.checkForUpdates()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(6 * 3600))
                guard !Task.isCancelled else { break }
                await self?.checkForUpdates()
            }
        }
    }

    // MARK: - Live audio

    func isAudioMuted(for cameraID: String) -> Bool {
        mutedCameraIDs.contains(cameraID)
    }

    func setAudioMuted(_ muted: Bool, for cameraID: String) {
        if muted {
            mutedCameraIDs.insert(cameraID)
        } else {
            mutedCameraIDs.remove(cameraID)
        }
        audioPlayers[cameraID]?.setMuted(muted)
    }

    func setLiveVolume(_ volume: Double) {
        let clamped = min(max(volume, 0), 1)
        liveVolume = clamped
        for player in audioPlayers.values {
            player.setVolume(Float(clamped))
        }
    }

    /// Called by the camera page when its viewer switches between live and playback; live audio
    /// must be silenced while a recording is being played.
    func setViewerPlaybackActive(cameraID: String, _ active: Bool) {
        let previous = viewerPlaybackCameraID
        if active {
            viewerPlaybackCameraID = cameraID
        } else if viewerPlaybackCameraID == cameraID {
            viewerPlaybackCameraID = nil
        }
        if previous != viewerPlaybackCameraID {
            refreshAudioPlayback()
        }
    }

    /// Audio only plays for the camera currently on screen in live mode (camera page or
    /// full-screen view), never while the camera page is playing back a recording.
    private func isAudioActive(for cameraID: String) -> Bool {
        if viewerPlaybackCameraID == cameraID { return false }
        if fullscreenCameraID == cameraID { return true }
        if case .camera(let id) = route, id == cameraID { return true }
        return false
    }

    private func refreshAudioPlayback() {
        for (id, player) in audioPlayers where !isAudioActive(for: id) {
            player.reset()
        }
    }

    // MARK: - Preview rates

    /// Minimum interval between preview frames: 0 = every frame (camera page / fullscreen),
    /// 1/3 s = ~3 fps on the Live wall, 1 s = background sidebar thumbnails.
    private func previewInterval(for cameraID: String) -> TimeInterval {
        guard windowOnScreen else { return .greatestFiniteMagnitude }
        guard windowVisible else { return 1.0 }
        if let fullscreenCameraID {
            return fullscreenCameraID == cameraID ? 0 : 1.0
        }
        switch route {
        case .camera(let id):
            return id == cameraID ? 0 : 1.0
        case .live:
            return 1.0 / 3.0
        default:
            return 1.0
        }
    }

    /// Maximum preview-image dimension for a camera's current UI presentation. The active
    /// camera/fullscreen feed gets a crisp 2560px preview (native 1440p and 4K downscaled)
    /// while thumbnails/live-wall tiles stay sized to their actual grid layout.
    private func previewMaxDimension(for cameraID: String) -> Int {
        guard windowVisible else { return 1024 }
        if let fullscreenCameraID {
            return fullscreenCameraID == cameraID ? 2560 : 1024
        }
        switch route {
        case .camera(let id):
            return id == cameraID ? 2560 : 1024
        case .live:
            switch liveGridColumns {
            case 1: return 2560
            case 2: return 1280
            default: return 1024
            }
        default:
            return 1024
        }
    }

    /// Updates the Live wall preview sizes when the user changes the grid layout so 3×3 tiles
    /// don't pay for 1536px conversions while a 1-column view still stays crisp.
    func setLiveGridColumns(_ columns: Int) {
        let clamped = min(max(columns, 1), 4)
        guard clamped != liveGridColumns else { return }
        liveGridColumns = clamped
        if route == .live {
            updatePreviewIntervals()
        }
    }

    private func updatePreviewIntervals() {
        for (id, handle) in pipelines {
            handle.pipeline.setPreviewInterval(previewInterval(for: id))
            handle.pipeline.setPreviewMaxDimension(previewMaxDimension(for: id))
            handle.pipeline.setAudioPreviewActive(isAudioPreviewCamera(id))
        }
    }

    /// Live audio preview only plays for the camera page / fullscreen view.
    private func isAudioPreviewCamera(_ cameraID: String) -> Bool {
        fullscreenCameraID == cameraID || route == .camera(cameraID)
    }

    /// Asks a camera for an immediate IDR key frame via RTCP PLI (HomeKit live view start /
    /// controller key-frame request). Best-effort.
    func requestCameraKeyFrame(cameraID: String) {
        pipelines[cameraID]?.pipeline.requestCameraKeyFrame()
    }

    // MARK: - Live display helpers

    func liveFrame(for cameraID: String) -> VideoFrame? {
        frameStore.frame(for: cameraID)
    }

    /// Reactive only when frame availability changes (stream start/stop), not per frame.
    func hasLiveFrame(for cameraID: String) -> Bool {
        frameStore.hasFrame(for: cameraID)
    }

    /// Throttled preview used by small thumbnails so sidebar/list views don't re-render at 20 fps.
    func sidebarFrame(for cameraID: String) -> VideoFrame? {
        frameStore.sidebarFrame(for: cameraID)
    }

    func displayBoxes(for camera: Camera) -> [BoundingBox] {
        (liveTracks[camera.id] ?? []).map { $0.asBoundingBox() }
    }

    func statusText(for camera: Camera) -> String {
        switch cameraStatus[camera.id] {
        case .streaming(let width, let height):
            return width > 0 && height > 0 ? "Live · \(width)×\(height)" : "Live"
        case .connecting:
            return "Connecting…"
        case .failed(let message):
            return "Offline · \(message)"
        case .idle:
            return "Stream ended"
        case .none:
            return "Starting…"
        }
    }

    func statusDotColor(for camera: Camera) -> Color {
        switch cameraStatus[camera.id] {
        case .streaming: Theme.green
        case .connecting: Theme.amber
        default: Theme.text3
        }
    }
}
