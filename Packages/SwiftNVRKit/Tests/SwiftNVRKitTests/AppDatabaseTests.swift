import CoreGraphics
import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("AppDatabase")
struct AppDatabaseTests {
    private func makeCamera(
        id: String = "cam-1",
        name: String = "Front Porch",
        rtspURL: String = "rtsp://user:pass@192.168.1.50/stream1",
        sortOrder: Int = 0
    ) -> Camera {
        Camera(
            id: id,
            name: name,
            model: "RTSP camera",
            host: "192.168.1.50",
            codec: "H.264",
            resolution: "",
            isDetecting: true,
            sortOrder: sortOrder,
            rtspURL: rtspURL
        )
    }

    private func makeEvent(
        id: String = "evt-1",
        cameraID: String = "cam-1",
        startedAt: Date = Date(timeIntervalSince1970: 1_800_000_000),
        duration: TimeInterval = 12.5,
        snapshotPath: String? = nil
    ) -> DetectionEvent {
        DetectionEvent(
            id: id,
            title: "Person at Front Porch",
            objectClass: .person,
            confidence: 0.94,
            cameraID: cameraID,
            cameraName: "Front Porch",
            boxes: [BoundingBox(x: 0.584, y: 0.522, width: 0.096, height: 0.28, label: "person 0.94")],
            startedAt: startedAt,
            duration: duration,
            zone: "Porch",
            reviewed: false,
            summary: "Person detected on Front Porch.",
            snapshotPath: snapshotPath
        )
    }

    @Test("a multi-detection event round-trips all of its classes and boxes")
    func multiDetectionEventRoundTrip() throws {
        let db = try AppDatabase(inMemory: true)
        let event = DetectionEvent(
            id: "evt-multi",
            title: "Person + Animal at Front Porch",
            objectClass: .person,
            objectClasses: [.person, .animal],
            confidence: 0.94,
            cameraID: "cam-1",
            cameraName: "Front Porch",
            boxes: [
                BoundingBox(x: 0.1, y: 0.2, width: 0.2, height: 0.4, label: "person 0.94"),
                BoundingBox(x: 0.5, y: 0.5, width: 0.15, height: 0.2, label: "animal 0.81"),
            ],
            startedAt: Date(timeIntervalSince1970: 1_800_000_000),
            duration: 8.0,
            zone: "Porch",
            reviewed: false,
            summary: "Person and animal detected on Front Porch (face visible).",
            tags: ["face"]
        )
        try db.saveEvent(event)

        let fetched = try #require(try db.fetchEvents().first { $0.id == "evt-multi" })
        #expect(fetched.objectClass == .person)
        #expect(fetched.objectClasses == [.person, .animal])
        #expect(fetched.boxes.count == 2)
        #expect(fetched.tags == ["face"])
        #expect(fetched.contains(.animal))
        #expect(fetched.contains(.person))
        #expect(!fetched.contains(.vehicle))
        #expect(fetched.classesLabel == "Person + Animal")
    }

    @Test("a fresh database starts empty with default settings")
    func freshDatabaseIsEmpty() throws {
        let db = try AppDatabase(inMemory: true)
        #expect(try db.fetchCameras().isEmpty)
        #expect(try db.fetchEvents().isEmpty)
        #expect(try db.fetchRegions().isEmpty)

        let settings = try db.settings()
        #expect(settings.detectionFPS == 5)
        #expect(settings.confidence == 0.55)
        #expect(settings.classConfidences[.animal] == 0.35)
        #expect(settings.classConfidences[.person] == 0.5)
        #expect(settings.minObjectSize == 0.1)
        #expect(settings.enabledObjects == [.person, .animal])
        #expect(settings.recordingRetentionDays == 30)
        #expect(settings.storageLimitGB == 50)
        #expect(settings.appearance == .system)
        #expect(settings.recordingSegmentMinutes == 5)
        #expect(settings.motionSensitivity == .low)
    }

    @Test("upgrading the previous schema turns the ONVIF wake switch into a detection trigger")
    func migratesONVIFWakeSwitch() throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("v26-\(UUID().uuidString).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        do {
            let db = try AppDatabase(path: path)
            try db.saveCamera(Camera(
                id: "cam-wake", name: "Gate", model: "RTSP", host: "192.168.1.2", codec: "H.264",
                rtspURL: "rtsp://192.168.1.2/stream", recordingMode: .events
            ))
        }
        do {
            let connection = try SQLiteConnection(path: path)
            try connection.execute("""
                ALTER TABLE camera DROP COLUMN detectionTrigger;
                ALTER TABLE camera DROP COLUMN onvifConnection;
                DELETE FROM schema_migrations WHERE version = 'v27';
                UPDATE camera SET useONVIFMotionTrigger = 1;
                """)
        }
        let camera = try #require(try AppDatabase(path: path).fetchCameras().first)
        #expect(camera.detectionTrigger == .onvif)
        #expect(camera.onvifConnection == nil)
    }

    @Test("cameras persist and can be removed")
    func cameraRoundTrip() throws {
        let db = try AppDatabase(inMemory: true)
        var camera = makeCamera()
        try db.saveCamera(camera)
        #expect(try db.fetchCameras().map(\.name) == ["Front Porch"])

        camera.name = "Driveway"
        camera.isDetecting = false
        camera.resolution = "640×480"
        camera.detectionObjectsOverride = [.person, .text]
        camera.detectionClassConfidences = [.person: 0.45, .animal: 0.25]
        camera.detectionMinObjectSizeOverride = 0.12
        camera.detectionFPSOverride = 10
        camera.detectionURL = "rtsp://user:pass@192.168.1.50/sub"
        camera.recordingMode = .events
        camera.sendToInbox = true
        camera.detectionTrigger = .onvif
        camera.onvifConnection = ONVIFConnection(host: "192.168.1.50", port: 8000, username: "onvif", password: "secret")
        camera.homeKitEnabled = true
        camera.homeKitAID = 7
        camera.isDoorbell = true
        let pin = Data(repeating: 0xCD, count: 32)
        camera.rtspTLSTrust = .pinnedSHA256(pin)
        try db.saveCamera(camera)

        let reloaded = try #require(try db.fetchCameras().first)
        #expect(reloaded.name == "Driveway")
        #expect(!reloaded.isDetecting)
        #expect(reloaded.resolution == "640×480")
        #expect(reloaded.detectionObjectsOverride == [.person, .text])
        #expect(reloaded.detectionClassConfidences == [.person: 0.45, .animal: 0.25])
        #expect(reloaded.detectionMinObjectSizeOverride == 0.12)
        #expect(reloaded.detectionFPSOverride == 10)
        #expect(reloaded.hasCustomDetection)
        #expect(reloaded.detectionURL == "rtsp://user:pass@192.168.1.50/sub")
        #expect(reloaded.hasSeparateDetectionStream)
        #expect(reloaded.recordingMode == .events)
        #expect(reloaded.sendToInbox)
        #expect(reloaded.detectionTrigger == .onvif)
        #expect(reloaded.onvifConnection == camera.onvifConnection)
        #expect(reloaded.homeKitEnabled)
        #expect(reloaded.homeKitAID == 7)
        #expect(reloaded.rtspTLSTrust == .pinnedSHA256(pin))
        #expect(reloaded.isDoorbell)
        #expect(reloaded.isLive)

        var resolved = reloaded.resolvedDetectionOverride(global: AppSettings())
        #expect(resolved.enabledObjects == [.person, .text])
        #expect(resolved.classConfidences[.person] == 0.45)
        #expect(resolved.classConfidences[.animal] == 0.25)
        // Classes without a camera override keep the global per-class threshold.
        #expect(resolved.classConfidences[.vehicle] == 0.45)
        #expect(resolved.classConfidences[.text] == 0.5)
        #expect(resolved.detectionFPS == 10)

        // Clearing overrides returns the camera to the global defaults.
        camera.detectionObjectsOverride = nil
        camera.detectionClassConfidences = nil
        camera.detectionMinObjectSizeOverride = nil
        camera.detectionFPSOverride = nil
        try db.saveCamera(camera)
        let cleared = try #require(try db.fetchCameras().first)
        #expect(!cleared.hasCustomDetection)
        resolved = cleared.resolvedDetectionOverride(global: AppSettings())
        #expect(resolved.enabledObjects == [.person, .animal])
        #expect(resolved.classConfidences[.person] == 0.5)
        #expect(resolved.classConfidences[.animal] == 0.35)

        try db.deleteCamera(id: camera.id)
        #expect(try db.fetchCameras().isEmpty)
    }

    @Test("events persist ordered by start time, and can be deleted per camera")
    func eventRoundTrip() throws {
        let db = try AppDatabase(inMemory: true)
        let older = makeEvent(id: "evt-old", startedAt: Date(timeIntervalSince1970: 1_000))
        let newer = makeEvent(id: "evt-new", startedAt: Date(timeIntervalSince1970: 2_000), snapshotPath: "/tmp/snap.jpg")
        try db.saveEvent(older)
        try db.saveEvent(newer)

        let events = try db.fetchEvents()
        #expect(events.map(\.id) == ["evt-new", "evt-old"])
        #expect(events.first?.snapshotPath == "/tmp/snap.jpg")
        #expect(events.first?.duration == 12.5)
        #expect(events.first?.boxes.first?.label == "person 0.94")

        var reviewed = try #require(events.first)
        reviewed.reviewed = true
        reviewed.duration = 20
        reviewed.tags = ["face"]
        reviewed.inInbox = false
        try db.saveEvent(reviewed)
        #expect(try db.fetchEvents().first?.reviewed == true)
        #expect(try db.fetchEvents().first?.duration == 20)
        #expect(try db.fetchEvents().first?.tags == ["face"])
        #expect(try db.fetchEvents().first?.hasFaceTag == true)
        #expect(try db.fetchEvents().first?.inInbox == false)

        try db.deleteEvents(cameraID: "cam-1")
        #expect(try db.fetchEvents().isEmpty)
    }

    @Test("HomeKit bridge identity and pairings persist")
    func homeKitBridgeRoundTrip() throws {
        let db = try AppDatabase(inMemory: true)
        var bridge = try db.homeKitBridge()
        #expect(bridge.setupCode.filter(\.isNumber).count == 8)
        #expect(bridge.setupID.count == 4)
        #expect(bridge.formattedSetupCode.count == 10)
        #expect(!bridge.isPaired)

        bridge.enabled = true
        bridge.configNumber = 4
        bridge.failedAuthAttempts = 2
        #expect(bridge.deviceID.split(separator: ":").count == 6)
        try db.saveHomeKitBridge(bridge)
        let reloaded = try db.homeKitBridge()
        #expect(reloaded == bridge)

        let pairing = HomeKitPairingRecord(id: "controller-1", publicKey: "abc", permissions: 1)
        try db.saveHomeKitPairing(pairing)
        #expect(try db.homeKitPairings().count == 1)
        try db.deleteHomeKitPairing(id: "controller-1")
        #expect(try db.homeKitPairings().isEmpty)
        try db.saveHomeKitPairing(pairing)
        try db.deleteAllHomeKitPairings()
        #expect(try db.homeKitPairings().isEmpty)
    }

    @Test("settings round-trip and object toggling")
    func settingsRoundTrip() throws {
        let db = try AppDatabase(inMemory: true)
        var settings = try db.settings()
        settings.toggleObject(.text)
        settings.confidence = 0.7
        settings.detectionFPS = 10
        settings.recordingRetentionDays = 45
        settings.storageLimitGB = 120
        settings.appearance = .light
        settings.recordingSegmentMinutes = 10
        settings.motionSensitivity = .medium
        try db.saveSettings(settings)

        let reloaded = try db.settings()
        #expect(reloaded.enabledObjects == [.person, .animal, .text])
        #expect(reloaded.confidence == 0.7)
        #expect(reloaded.detectionFPS == 10)
        #expect(reloaded.recordingRetentionDays == 45)
        #expect(reloaded.storageLimitGB == 120)
        #expect(reloaded.appearance == .light)
        #expect(reloaded.recordingSegmentMinutes == 10)
        #expect(reloaded.motionSensitivity == .medium)
    }

    @Test("recordings directory path round-trips and defaults to nil")
    func recordingsDirectoryPathRoundTrip() throws {
        let db = try AppDatabase(inMemory: true)
        #expect(try db.settings().recordingsDirectoryPath == nil)

        var settings = try db.settings()
        settings.recordingsDirectoryPath = "/Volumes/Backup/SwiftNVR"
        try db.saveSettings(settings)
        #expect(try db.settings().recordingsDirectoryPath == "/Volumes/Backup/SwiftNVR")

        settings.recordingsDirectoryPath = nil
        try db.saveSettings(settings)
        #expect(try db.settings().recordingsDirectoryPath == nil)
    }

    @Test("AppPaths resolves custom and default recordings directories")
    func recordingsDirectoryResolution() {
        #expect(AppPaths.recordingsDirectory().lastPathComponent == "recordings")
        #expect(AppPaths.recordingsDirectory(customPath: nil).lastPathComponent == "recordings")
        #expect(AppPaths.recordingsDirectory(customPath: "  ").lastPathComponent == "recordings")
        #expect(AppPaths.recordingsDirectory(customPath: "/Volumes/Backup/SwiftNVR").path == "/Volumes/Backup/SwiftNVR")
    }

    @Test("regions persist per camera and polygons test containment")
    func regionsRoundTrip() throws {
        let db = try AppDatabase(inMemory: true)
        let zone = CameraRegion(
            id: "reg-zone", cameraID: "cam-1", name: "Porch", kind: .zone,
            points: [
                NormalizedPoint(x: 0.5, y: 0.5), NormalizedPoint(x: 0.9, y: 0.5),
                NormalizedPoint(x: 0.9, y: 0.9), NormalizedPoint(x: 0.5, y: 0.9),
            ]
        )
        let mask = CameraRegion(
            id: "reg-mask", cameraID: "cam-2", name: "Bushes", kind: .mask,
            points: [
                NormalizedPoint(x: 0.0, y: 0.7), NormalizedPoint(x: 0.2, y: 0.7),
                NormalizedPoint(x: 0.2, y: 1.0), NormalizedPoint(x: 0.0, y: 1.0),
            ],
            sortOrder: 1
        )
        try db.saveRegion(zone)
        try db.saveRegion(mask)

        #expect(try db.fetchRegions().count == 2)
        #expect(try db.fetchRegions(cameraID: "cam-1").map(\.id) == ["reg-zone"])
        #expect(try db.fetchRegions(cameraID: "cam-2").map(\.id) == ["reg-mask"])
        #expect(try db.fetchRegions(cameraID: "missing").isEmpty)

        var updated = zone
        updated.name = "Front steps"
        updated.enabled = false
        try db.saveRegion(updated)
        let reloaded = try #require(try db.fetchRegions(cameraID: "cam-1").first)
        #expect(reloaded.name == "Front steps")
        #expect(!reloaded.enabled)

        // Polygon containment (ray casting).
        #expect(zone.contains(NormalizedPoint(x: 0.7, y: 0.7)))
        #expect(!zone.contains(NormalizedPoint(x: 0.4, y: 0.7)))
        #expect(!zone.contains(NormalizedPoint(x: 0.7, y: 0.4)))
        #expect(mask.contains(NormalizedPoint(x: 0.1, y: 0.85)))
        // Fewer than three points can never contain anything.
        let degenerate = CameraRegion(id: "d", cameraID: "c", name: "d", kind: .zone, points: [NormalizedPoint(x: 0, y: 0), NormalizedPoint(x: 1, y: 1)])
        #expect(!degenerate.contains(NormalizedPoint(x: 0.5, y: 0.5)))

        try db.deleteRegion(id: "reg-zone")
        #expect(try db.fetchRegions().map(\.id) == ["reg-mask"])
        try db.deleteRegions(cameraID: "cam-2")
        #expect(try db.fetchRegions().isEmpty)
    }

    @Test("migrating a pre-v3 database keeps configured cameras and drops sample data")
    func legacyMigration() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftNVRKitTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("swiftnvr.sqlite").path

        // Build a legacy (v2) database: old camera/event/settings schemas with a sample camera,
        // a real camera, a sample event and custom settings.
        do {
            let connection = try SQLiteConnection(path: path)
            try connection.execute("""
                CREATE TABLE schema_migrations (version TEXT PRIMARY KEY, applied_at REAL NOT NULL);
                INSERT INTO schema_migrations VALUES ('v1', 0), ('v2', 0);
                CREATE TABLE camera (
                    id TEXT PRIMARY KEY, name TEXT NOT NULL, model TEXT NOT NULL, host TEXT NOT NULL, scene TEXT NOT NULL,
                    codec TEXT NOT NULL, resolution TEXT NOT NULL, isRecording INTEGER NOT NULL, isDetecting INTEGER NOT NULL,
                    notify INTEGER NOT NULL, recordMode TEXT NOT NULL, eventsToday INTEGER NOT NULL, boxes TEXT NOT NULL,
                    sortOrder INTEGER NOT NULL, detectionConfidenceOverride REAL, rtspURL TEXT NOT NULL DEFAULT ''
                );
                CREATE TABLE event (
                    id TEXT PRIMARY KEY, title TEXT NOT NULL, objectClass TEXT NOT NULL, confidence REAL NOT NULL,
                    cameraName TEXT NOT NULL, scene TEXT NOT NULL, boxes TEXT NOT NULL, timeLabel TEXT NOT NULL,
                    metaText TEXT NOT NULL, durationLabel TEXT NOT NULL, zone TEXT NOT NULL, reviewed INTEGER NOT NULL,
                    summary TEXT NOT NULL, sortOrder INTEGER NOT NULL
                );
                CREATE TABLE app_settings (
                    id INTEGER PRIMARY KEY, confidence REAL NOT NULL, minObjectSize REAL NOT NULL, detectOnMotionOnly INTEGER NOT NULL,
                    detectionFPS INTEGER NOT NULL, enabledObjects TEXT NOT NULL, detectorModel TEXT NOT NULL,
                    detectorRuntime TEXT NOT NULL, recordingDirectory TEXT NOT NULL, retentionDays INTEGER NOT NULL,
                    eventRetentionDays INTEGER NOT NULL, overwriteOldest INTEGER NOT NULL, storageCapacityGB REAL NOT NULL,
                    storageUsedGB REAL NOT NULL, requireTouchID INTEGER NOT NULL
                );
                INSERT INTO camera VALUES ('cam-front-porch', 'Front Porch', 'Reolink', '192.168.1.42', 'porch', 'H.265', '4K', 1, 1, 1, 'continuous', 2, '[]', 0, NULL, '');
                INSERT INTO camera VALUES ('cam-doorbell', 'Parking Doorbell', 'RTSP camera', '192.168.0.169', 'porch', 'H.264', 'Live', 0, 1, 1, 'motion', 0, '[]', 1, 0.45, 'rtsp://admin:pw@192.168.0.169/Preview_01_main');
                INSERT INTO event VALUES ('evt-1', 'Person at Front Porch', 'person', 0.94, 'Front Porch', 'porch', '[]', '18:42', 'meta', '0:14', 'Front steps', 0, 'summary', 0);
                INSERT INTO app_settings VALUES (1, 0.3, 0.5, 1, 10, '["person","animal","face","text"]', 'Vision', 'runtime', '/tmp', 30, 90, 1, 3584, 1110, 1);
                """)
            // Keep the connection open until after schema setup, then release it.
            _ = connection
        }

        let db = try AppDatabase(path: path)
        let cameras = try db.fetchCameras()
        #expect(cameras.count == 1)
        let camera = try #require(cameras.first)
        #expect(camera.id == "cam-doorbell")
        #expect(camera.name == "Parking Doorbell")
        #expect(camera.rtspURL == "rtsp://admin:pw@192.168.0.169/Preview_01_main")
        #expect(camera.detectionClassConfidences == [.person: 0.45, .animal: 0.45, .vehicle: 0.45, .text: 0.45])
        #expect(camera.resolution.isEmpty) // the old "Live" placeholder is cleared
        #expect(camera.recordingMode == .off)
        #expect(try db.settings().recordingRetentionDays == 30)

        // Sample events and old settings are gone; defaults apply.
        #expect(try db.fetchEvents().isEmpty)
        let settings = try db.settings()
        #expect(settings.detectionFPS == 5)
        #expect(settings.enabledObjects == [.person, .animal])

        // Reopening does not repeat the migration or duplicate the camera.
        let reopened = try AppDatabase(path: path)
        #expect(try reopened.fetchCameras().count == 1)
    }

    @Test("legacy face class maps onto person")
    func legacyFaceClassNormalization() {
        #expect(Camera.normalizedObjects([.person, .face]) == [.person])
        #expect(Camera.normalizedObjects([.face, .text]) == [.person, .text])
        #expect(Camera.normalizedObjects([.animal]) == [.animal])
        #expect(!ObjectClass.allCases.contains(.face))
        #expect(ObjectClass.allCases.contains(.vehicle))
        var settings = AppSettings()
        settings.enabledObjects = [.person, .animal, .face]
        settings.toggleObject(.vehicle)
        #expect(settings.enabledObjects.contains(.vehicle))
        #expect(!settings.enabledObjects.contains(.face))
    }

    @Test("bounding boxes compute IoU for tracking")
    func boundingBoxIoU() {
        let first = BoundingBox(x: 0.1, y: 0.1, width: 0.2, height: 0.2, label: "person 0.9")
        let shifted = BoundingBox(x: 0.12, y: 0.1, width: 0.2, height: 0.2, label: "person 0.8")
        let far = BoundingBox(x: 0.6, y: 0.6, width: 0.2, height: 0.2, label: "person 0.7")

        #expect(abs(first.iou(with: first) - 1.0) < 0.0001)
        #expect(first.iou(with: shifted) > 0.8)
        #expect(first.iou(with: far) == 0)
    }

    @Test("snapshots save and load as JPEG")
    func snapshotRoundTrip() throws {
        let width = 32
        let height = 24
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(red: 0.8, green: 0.2, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = context.makeImage()!

        let eventID = "evt-snapshot-\(UUID().uuidString)"
        let path = try #require(SnapshotStore.save(image, eventID: eventID))
        defer { SnapshotStore.delete(path: path) }
        #expect(FileManager.default.fileExists(atPath: path))

        let loaded = try #require(SnapshotStore.load(path: path))
        #expect(loaded.width == width)
        #expect(loaded.height == height)
        #expect(SnapshotStore.load(path: path + ".missing") == nil)
    }

    @Test("HomeKit Secure Video per-camera state persists in SQLite")
    func homeKitCameraRecordingStateRoundTrip() throws {
        let db = try AppDatabase(inMemory: true)
        let selected = try HKSVSelectedRecordingConfiguration(tlv: HKSVSelectedRecordingConfiguration(
            recording: .default(prebufferMs: 4000, fragmentMs: 4000),
            video: HKSVVideoRecordingConfiguration(
                codecType: .h264,
                profiles: [2],
                levels: [2],
                bitrateKbps: 2000,
                iframeIntervalMs: 4000,
                attributes: [HKSVVideoAttributes(width: 1920, height: 1080, frameRate: 30)]
            ),
            audio: HKSVAudioRecordingConfiguration(
                codecType: .aacLC,
                channels: 1,
                bitrateMode: .variable,
                sampleRates: [.khz16],
                maxAudioBitrateKbps: 64
            )
        ).encoded)
        #expect(selected.videoWidth == 1920)

        var state = HKSVCameraRecordingState(
            selectedConfigurationData: selected.encoded,
            recordingActive: true,
            recordingAudioActive: false,
            homeKitCameraActive: true,
            eventSnapshotsActive: false,
            periodicSnapshotsActive: true
        )
        try db.saveHomeKitCameraRecordingState(state, cameraID: "cam-1")
        let loaded = try #require(try db.homeKitCameraRecordingStates()["cam-1"])
        #expect(loaded == state)
        #expect(loaded.selectedConfiguration?.videoHeight == 1080)
        #expect(loaded.selectedConfiguration?.audioSampleRateHz == 16_000)

        state.recordingActive = false
        state.recordingAudioActive = true
        state.eventSnapshotsActive = true
        try db.saveHomeKitCameraRecordingState(state, cameraID: "cam-1")
        #expect(try db.homeKitCameraRecordingStates()["cam-1"] == state)

        try db.deleteHomeKitCameraRecordingState(cameraID: "cam-1")
        #expect(try db.homeKitCameraRecordingStates().isEmpty)
    }

    @Test("v19 migration adds liveProfileVersion to an existing v18 bridge database")
    func v19Migration() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("swiftnvr-v19-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("legacy.sqlite").path
        do {
            let connection = try SQLiteConnection(path: path)
            try connection.execute("CREATE TABLE schema_migrations (version TEXT PRIMARY KEY, applied_at REAL NOT NULL)")
            for version in ["v3", "v4", "v5", "v6", "v7", "v8", "v9", "v10", "v11", "v12", "v13", "v14", "v15", "v16", "v17", "v18"] {
                try connection.run(
                    "INSERT INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                    [.text(version), .double(0)]
                )
            }
            try connection.execute("""
                CREATE TABLE homekit_bridge (
                    id INTEGER PRIMARY KEY,
                    enabled INTEGER NOT NULL DEFAULT 0,
                    name TEXT NOT NULL,
                    setupCode TEXT NOT NULL,
                    setupID TEXT NOT NULL,
                    privateKeySeed TEXT NOT NULL,
                    publicKey TEXT NOT NULL,
                    configNumber INTEGER NOT NULL DEFAULT 1,
                    stateNumber INTEGER NOT NULL DEFAULT 1,
                    port INTEGER NOT NULL DEFAULT 51826,
                    isPaired INTEGER NOT NULL DEFAULT 0,
                    deviceID TEXT NOT NULL DEFAULT '',
                    failedAttempts INTEGER NOT NULL DEFAULT 0
                )
                """)
            try connection.run("""
                INSERT INTO homekit_bridge (id, enabled, name, setupCode, setupID, privateKeySeed, publicKey,
                                           configNumber, stateNumber, port, isPaired, deviceID, failedAttempts)
                VALUES (1, 1, 'SwiftNVR', '12345678', 'ABCD', 'seed', 'pub', 5, 2, 51826, 1, 'AA:BB:CC:DD:EE:FF', 0)
                """)
        }
        let db = try AppDatabase(path: path)
        let bridge = try db.homeKitBridge()
        #expect(bridge.configNumber == 5)
        #expect(bridge.liveProfileVersion == 1)
        var updated = bridge
        updated.liveProfileVersion = 2
        updated.configNumber += 1
        try db.saveHomeKitBridge(updated)
        let reloaded = try db.homeKitBridge()
        #expect(reloaded.liveProfileVersion == 2)
        #expect(reloaded.configNumber == 6)
    }

    @Test("v18 migration converts homeKitMode to homeKitEnabled and creates the recording state table")
    func v18Migration() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("swiftnvr-v18-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("legacy.sqlite").path
        do {
            let connection = try SQLiteConnection(path: path)
            try connection.execute("CREATE TABLE schema_migrations (version TEXT PRIMARY KEY, applied_at REAL NOT NULL)")
            for version in ["v3", "v4", "v5", "v6", "v7", "v8", "v9", "v10", "v11", "v12", "v13", "v14", "v15", "v16", "v17"] {
                try connection.run(
                    "INSERT INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                    [.text(version), .double(0)]
                )
            }
            try connection.execute("""
                CREATE TABLE camera (
                    id TEXT PRIMARY KEY,
                    name TEXT NOT NULL,
                    model TEXT NOT NULL,
                    host TEXT NOT NULL,
                    codec TEXT NOT NULL,
                    resolution TEXT NOT NULL,
                    isDetecting INTEGER NOT NULL,
                    sortOrder INTEGER NOT NULL,
                    detectionObjectsOverride TEXT,
                    detectionConfidenceOverride REAL,
                    detectionMinObjectSizeOverride REAL,
                    detectionFPSOverride INTEGER,
                    rtspURL TEXT NOT NULL,
                    detectionURL TEXT,
                    recordingMode TEXT NOT NULL DEFAULT 'off',
                    sendToInbox INTEGER NOT NULL DEFAULT 0,
                    useONVIFMotionTrigger INTEGER NOT NULL DEFAULT 0,
                    homeKitMode TEXT NOT NULL DEFAULT 'off'
                );
                INSERT INTO camera (id, name, model, host, codec, resolution, isDetecting, sortOrder, rtspURL, recordingMode, homeKitMode)
                VALUES ('cam-on', 'Porch', 'RTSP', '192.168.1.2', 'H.264', '', 1, 0, 'rtsp://192.168.1.2/stream', 'events', 'legacyRTP');
                INSERT INTO camera (id, name, model, host, codec, resolution, isDetecting, sortOrder, rtspURL, recordingMode, homeKitMode)
                VALUES ('cam-off', 'Garage', 'RTSP', '192.168.1.3', 'H.264', '', 1, 1, 'rtsp://192.168.1.3/stream', 'off', 'off');
                INSERT INTO camera (id, name, model, host, codec, resolution, isDetecting, sortOrder, rtspURL, recordingMode, homeKitMode)
                VALUES ('cam-v2', 'Mamad', 'RTSP', '192.168.1.4', 'H.264', '', 1, 2, 'rtsp://192.168.1.4/stream', 'off', 'hksv2');
                UPDATE camera SET useONVIFMotionTrigger = 1 WHERE id IN ('cam-on', 'cam-off');
                """)
        }
        let db = try AppDatabase(path: path)
        let cameras = try db.fetchCameras()
        #expect(cameras.first(where: { $0.id == "cam-on" })?.homeKitEnabled == true)
        #expect(cameras.first(where: { $0.id == "cam-off" })?.homeKitEnabled == false)
        #expect(cameras.first(where: { $0.id == "cam-v2" })?.homeKitEnabled == true)
        // The ONVIF wake switch only ever applied to events recording.
        #expect(cameras.first(where: { $0.id == "cam-on" })?.detectionTrigger == .onvif)
        #expect(cameras.first(where: { $0.id == "cam-off" })?.detectionTrigger == .swiftNVR)
        #expect(try db.homeKitCameraRecordingStates().isEmpty)
        try db.saveHomeKitCameraRecordingState(HKSVCameraRecordingState(), cameraID: "cam-on")
        #expect(try db.homeKitCameraRecordingStates()["cam-on"] != nil)

        let connection = try SQLiteConnection(path: path)
        let columns = try connection.query("PRAGMA table_info(camera)") { $0.string(1) }
        #expect(columns.contains("homeKitEnabled"))
        #expect(!columns.contains("homeKitMode"))
        let applied = try connection.query("SELECT version FROM schema_migrations") { $0.string(0) }
        #expect(applied.contains("v18"))
    }
}
