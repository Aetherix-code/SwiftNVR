import Foundation
import SQLite3

/// The single store for SwiftNVR: cameras, events and settings live in a SQLite database
/// accessed through the system libsqlite3 (no third-party dependencies).
/// The database is created on first launch with defaults — there are no configuration files.
public final class AppDatabase: @unchecked Sendable {
    private let connection: SQLiteConnection
    private let lock = NSLock()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    /// Opens (or creates) the database at `path`, migrates it, and seeds fixtures on first launch.
    public init(path: String, seedFixtures: Bool = true) throws {
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let connection = try SQLiteConnection(path: path)
        try connection.execute("PRAGMA journal_mode = WAL; PRAGMA foreign_keys = ON;")
        self.connection = connection
        try migrate()
        if seedFixtures {
            try seedIfNeeded()
        }
    }

    /// In-memory database, used by tests and previews.
    public init(inMemory: Bool = true, seedFixtures: Bool = true) throws {
        let connection = try SQLiteConnection(path: ":memory:")
        self.connection = connection
        try migrate()
        if seedFixtures {
            try seedIfNeeded()
        }
    }

    // MARK: - Locking helper

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    // MARK: - Migrations

    private func migrate() throws {
        try withLock {
            try connection.execute("CREATE TABLE IF NOT EXISTS schema_migrations (version TEXT PRIMARY KEY, applied_at REAL NOT NULL)")
            let applied = try connection.query("SELECT version FROM schema_migrations") { $0.string(0) }
            if applied.contains("v1") && applied.contains("v2") { return }

            if !applied.contains("v1") {
            try connection.transaction {
                try connection.execute("""
                    CREATE TABLE camera (
                        id TEXT PRIMARY KEY,
                        name TEXT NOT NULL,
                        model TEXT NOT NULL,
                        host TEXT NOT NULL,
                        scene TEXT NOT NULL,
                        codec TEXT NOT NULL,
                        resolution TEXT NOT NULL,
                        isRecording INTEGER NOT NULL,
                        isDetecting INTEGER NOT NULL,
                        notify INTEGER NOT NULL,
                        recordMode TEXT NOT NULL,
                        eventsToday INTEGER NOT NULL,
                        boxes TEXT NOT NULL,
                        sortOrder INTEGER NOT NULL,
                        detectionConfidenceOverride REAL
                    );
                    CREATE TABLE event (
                        id TEXT PRIMARY KEY,
                        title TEXT NOT NULL,
                        objectClass TEXT NOT NULL,
                        confidence REAL NOT NULL,
                        cameraName TEXT NOT NULL,
                        scene TEXT NOT NULL,
                        boxes TEXT NOT NULL,
                        timeLabel TEXT NOT NULL,
                        metaText TEXT NOT NULL,
                        durationLabel TEXT NOT NULL,
                        zone TEXT NOT NULL,
                        reviewed INTEGER NOT NULL,
                        summary TEXT NOT NULL,
                        sortOrder INTEGER NOT NULL
                    );
                    CREATE TABLE app_settings (
                        id INTEGER PRIMARY KEY,
                        confidence REAL NOT NULL,
                        minObjectSize REAL NOT NULL,
                        detectOnMotionOnly INTEGER NOT NULL,
                        detectionFPS INTEGER NOT NULL,
                        enabledObjects TEXT NOT NULL,
                        detectorModel TEXT NOT NULL,
                        detectorRuntime TEXT NOT NULL,
                        recordingDirectory TEXT NOT NULL,
                        retentionDays INTEGER NOT NULL,
                        eventRetentionDays INTEGER NOT NULL,
                        overwriteOldest INTEGER NOT NULL,
                        storageCapacityGB REAL NOT NULL,
                        storageUsedGB REAL NOT NULL,
                        requireTouchID INTEGER NOT NULL
                    );
                    """)
                try connection.run(
                    "INSERT INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                    [.text("v1"), .double(Date().timeIntervalSince1970)]
                )
            }
            }

            if !applied.contains("v2") {
                try connection.transaction {
                    try connection.execute("ALTER TABLE camera ADD COLUMN rtspURL TEXT NOT NULL DEFAULT ''")
                    try connection.run(
                        "INSERT INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                        [.text("v2"), .double(Date().timeIntervalSince1970)]
                    )
                }
            }
        }
    }

    // MARK: - Seeding

    /// Inserts the sample cameras/events/settings only when the database is empty.
    public func seedIfNeeded() throws {
        try withLock {
            try connection.transaction {
                let cameraCount = try connection.query("SELECT COUNT(*) FROM camera") { $0.int(0) }.first ?? 0
                if cameraCount == 0 {
                    for camera in Fixtures.cameras {
                        try insertCamera(camera)
                    }
                }
                let eventCount = try connection.query("SELECT COUNT(*) FROM event") { $0.int(0) }.first ?? 0
                if eventCount == 0 {
                    for event in Fixtures.events {
                        try insertEvent(event)
                    }
                }
                let settingsCount = try connection.query("SELECT COUNT(*) FROM app_settings") { $0.int(0) }.first ?? 0
                if settingsCount == 0 {
                    try insertSettings(Fixtures.settings())
                }
            }
        }
    }

    // MARK: - JSON helpers

    private func encode<T: Encodable>(_ value: T) throws -> String {
        let data = try encoder.encode(value)
        return String(decoding: data, as: UTF8.self)
    }

    private func decode<T: Decodable>(_ type: T.Type, from string: String) throws -> T {
        try decoder.decode(type, from: Data(string.utf8))
    }

    // MARK: - Cameras

    public func fetchCameras() throws -> [Camera] {
        try withLock {
            try connection.query("""
                SELECT id, name, model, host, scene, codec, resolution, isRecording, isDetecting, notify,
                       recordMode, eventsToday, boxes, sortOrder, detectionConfidenceOverride, rtspURL
                FROM camera ORDER BY sortOrder
                """) { row in
                let boxes: [BoundingBox] = try decode([BoundingBox].self, from: row.string(12))
                return Camera(
                    id: row.string(0),
                    name: row.string(1),
                    model: row.string(2),
                    host: row.string(3),
                    scene: SceneKind(rawValue: row.string(4)) ?? .porch,
                    codec: row.string(5),
                    resolution: row.string(6),
                    isRecording: row.bool(7),
                    isDetecting: row.bool(8),
                    notify: row.bool(9),
                    recordMode: RecordMode(rawValue: row.string(10)) ?? .continuous,
                    eventsToday: row.int(11),
                    boxes: boxes,
                    sortOrder: row.int(13),
                    detectionConfidenceOverride: row.optionalDouble(14),
                    rtspURL: row.string(15)
                )
            }
        }
    }

    private func insertCamera(_ camera: Camera) throws {
        try connection.run("""
            INSERT INTO camera (id, name, model, host, scene, codec, resolution, isRecording, isDetecting, notify,
                                recordMode, eventsToday, boxes, sortOrder, detectionConfidenceOverride, rtspURL)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name, model = excluded.model, host = excluded.host, scene = excluded.scene,
                codec = excluded.codec, resolution = excluded.resolution, isRecording = excluded.isRecording,
                isDetecting = excluded.isDetecting, notify = excluded.notify, recordMode = excluded.recordMode,
                eventsToday = excluded.eventsToday, boxes = excluded.boxes, sortOrder = excluded.sortOrder,
                detectionConfidenceOverride = excluded.detectionConfidenceOverride, rtspURL = excluded.rtspURL
            """, cameraValues(camera))
    }

    private func cameraValues(_ camera: Camera) throws -> [SQLiteValue] {
        [
            .text(camera.id),
            .text(camera.name),
            .text(camera.model),
            .text(camera.host),
            .text(camera.scene.rawValue),
            .text(camera.codec),
            .text(camera.resolution),
            .int(camera.isRecording ? 1 : 0),
            .int(camera.isDetecting ? 1 : 0),
            .int(camera.notify ? 1 : 0),
            .text(camera.recordMode.rawValue),
            .int(camera.eventsToday),
            .text(try encode(camera.boxes)),
            .int(camera.sortOrder),
            camera.detectionConfidenceOverride.map { .double($0) } ?? .null,
            .text(camera.rtspURL),
        ]
    }

    public func saveCamera(_ camera: Camera) throws {
        try withLock {
            try insertCamera(camera)
        }
    }

    public func deleteCamera(id: String) throws {
        try withLock {
            try connection.run("DELETE FROM camera WHERE id = ?", [.text(id)])
        }
    }

    // MARK: - Events

    public func fetchEvents() throws -> [DetectionEvent] {
        try withLock {
            try connection.query("""
                SELECT id, title, objectClass, confidence, cameraName, scene, boxes, timeLabel, metaText,
                       durationLabel, zone, reviewed, summary, sortOrder
                FROM event ORDER BY sortOrder
                """) { row in
                let boxes: [BoundingBox] = try decode([BoundingBox].self, from: row.string(6))
                return DetectionEvent(
                    id: row.string(0),
                    title: row.string(1),
                    objectClass: ObjectClass(rawValue: row.string(2)) ?? .person,
                    confidence: row.double(3),
                    cameraName: row.string(4),
                    scene: SceneKind(rawValue: row.string(5)) ?? .porch,
                    boxes: boxes,
                    timeLabel: row.string(7),
                    metaText: row.string(8),
                    durationLabel: row.string(9),
                    zone: row.string(10),
                    reviewed: row.bool(11),
                    summary: row.string(12),
                    sortOrder: row.int(13)
                )
            }
        }
    }

    private func eventValues(_ event: DetectionEvent) throws -> [SQLiteValue] {
        [
            .text(event.id),
            .text(event.title),
            .text(event.objectClass.rawValue),
            .double(event.confidence),
            .text(event.cameraName),
            .text(event.scene.rawValue),
            .text(try encode(event.boxes)),
            .text(event.timeLabel),
            .text(event.metaText),
            .text(event.durationLabel),
            .text(event.zone),
            .int(event.reviewed ? 1 : 0),
            .text(event.summary),
            .int(event.sortOrder),
        ]
    }

    private func insertEvent(_ event: DetectionEvent) throws {
        try connection.run("""
            INSERT INTO event (id, title, objectClass, confidence, cameraName, scene, boxes, timeLabel, metaText,
                               durationLabel, zone, reviewed, summary, sortOrder)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                title = excluded.title, objectClass = excluded.objectClass, confidence = excluded.confidence,
                cameraName = excluded.cameraName, scene = excluded.scene, boxes = excluded.boxes,
                timeLabel = excluded.timeLabel, metaText = excluded.metaText, durationLabel = excluded.durationLabel,
                zone = excluded.zone, reviewed = excluded.reviewed, summary = excluded.summary,
                sortOrder = excluded.sortOrder
            """, try eventValues(event))
    }

    public func saveEvent(_ event: DetectionEvent) throws {
        try withLock {
            try insertEvent(event)
        }
    }

    /// Deletes every event recorded for a camera name (used when a camera is removed).
    public func deleteEvents(cameraName: String) throws {
        try withLock {
            try connection.run("DELETE FROM event WHERE cameraName = ?", [.text(cameraName)])
        }
    }

    // MARK: - Settings

    public func settings() throws -> AppSettings {
        let stored: AppSettings? = try withLock {
            try connection.query("""
                SELECT confidence, minObjectSize, detectOnMotionOnly, detectionFPS, enabledObjects, detectorModel,
                       detectorRuntime, recordingDirectory, retentionDays, eventRetentionDays, overwriteOldest,
                       storageCapacityGB, storageUsedGB, requireTouchID
                FROM app_settings WHERE id = 1
                """) { row in
                var settings = AppSettings()
                settings.confidence = row.double(0)
                settings.minObjectSize = row.double(1)
                settings.detectOnMotionOnly = row.bool(2)
                settings.detectionFPS = row.int(3)
                settings.enabledObjects = try decode([ObjectClass].self, from: row.string(4))
                settings.detectorModel = row.string(5)
                settings.detectorRuntime = row.string(6)
                settings.recordingDirectory = row.string(7)
                settings.retentionDays = row.int(8)
                settings.eventRetentionDays = row.int(9)
                settings.overwriteOldest = row.bool(10)
                settings.storageCapacityGB = row.double(11)
                settings.storageUsedGB = row.double(12)
                settings.requireTouchID = row.bool(13)
                return settings
            }.first
        }

        if var settings = stored {
            if settings.recordingDirectory.isEmpty {
                settings.recordingDirectory = AppPaths.defaultRecordingDirectory()
            }
            return settings
        }
        var settings = Fixtures.settings()
        settings.recordingDirectory = AppPaths.defaultRecordingDirectory()
        return settings
    }

    private func insertSettings(_ settings: AppSettings) throws {
        try connection.run("""
            INSERT INTO app_settings (id, confidence, minObjectSize, detectOnMotionOnly, detectionFPS, enabledObjects,
                                      detectorModel, detectorRuntime, recordingDirectory, retentionDays,
                                      eventRetentionDays, overwriteOldest, storageCapacityGB, storageUsedGB, requireTouchID)
            VALUES (1, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                confidence = excluded.confidence, minObjectSize = excluded.minObjectSize,
                detectOnMotionOnly = excluded.detectOnMotionOnly, detectionFPS = excluded.detectionFPS,
                enabledObjects = excluded.enabledObjects, detectorModel = excluded.detectorModel,
                detectorRuntime = excluded.detectorRuntime, recordingDirectory = excluded.recordingDirectory,
                retentionDays = excluded.retentionDays, eventRetentionDays = excluded.eventRetentionDays,
                overwriteOldest = excluded.overwriteOldest, storageCapacityGB = excluded.storageCapacityGB,
                storageUsedGB = excluded.storageUsedGB, requireTouchID = excluded.requireTouchID
            """, [
                .double(settings.confidence),
                .double(settings.minObjectSize),
                .int(settings.detectOnMotionOnly ? 1 : 0),
                .int(settings.detectionFPS),
                .text(try encode(settings.enabledObjects)),
                .text(settings.detectorModel),
                .text(settings.detectorRuntime),
                .text(settings.recordingDirectory),
                .int(settings.retentionDays),
                .int(settings.eventRetentionDays),
                .int(settings.overwriteOldest ? 1 : 0),
                .double(settings.storageCapacityGB),
                .double(settings.storageUsedGB),
                .int(settings.requireTouchID ? 1 : 0),
            ])
    }

    public func saveSettings(_ settings: AppSettings) throws {
        try withLock {
            try insertSettings(settings)
        }
    }
}
