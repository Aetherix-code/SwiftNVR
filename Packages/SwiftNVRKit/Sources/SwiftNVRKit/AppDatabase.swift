import Foundation
import GRDB

/// The single store for SwiftNVR: cameras, events and settings all live in SQLite.
/// There are no configuration files — the database is created on first launch with defaults.
public final class AppDatabase: Sendable {
    public let writer: any DatabaseWriter

    /// Opens (or creates) the database at `path`, migrates it, and seeds fixtures on first launch.
    public init(path: String, seedFixtures: Bool = true) throws {
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pool = try DatabasePool(path: path)
        self.writer = pool
        try Self.migrator.migrate(pool)
        if seedFixtures {
            try seedIfNeeded()
        }
    }

    /// In-memory database, used by tests and previews.
    public init(inMemory: Bool = true, seedFixtures: Bool = true) throws {
        let queue = try DatabaseQueue()
        self.writer = queue
        try Self.migrator.migrate(queue)
        if seedFixtures {
            try seedIfNeeded()
        }
    }

    // MARK: - Migrations

    private static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1") { db in
            try db.create(table: "camera") { t in
                t.column("id", .text).primaryKey()
                t.column("name", .text).notNull()
                t.column("model", .text).notNull()
                t.column("host", .text).notNull()
                t.column("scene", .text).notNull()
                t.column("codec", .text).notNull()
                t.column("resolution", .text).notNull()
                t.column("isRecording", .boolean).notNull()
                t.column("isDetecting", .boolean).notNull()
                t.column("notify", .boolean).notNull()
                t.column("recordMode", .text).notNull()
                t.column("eventsToday", .integer).notNull()
                t.column("boxes", .text).notNull()
                t.column("sortOrder", .integer).notNull()
                t.column("detectionConfidenceOverride", .double)
            }

            try db.create(table: "event") { t in
                t.column("id", .text).primaryKey()
                t.column("title", .text).notNull()
                t.column("objectLabel", .text).notNull()
                t.column("isVehicle", .boolean).notNull()
                t.column("cameraName", .text).notNull()
                t.column("scene", .text).notNull()
                t.column("boxes", .text).notNull()
                t.column("timeLabel", .text).notNull()
                t.column("metaText", .text).notNull()
                t.column("durationLabel", .text).notNull()
                t.column("confidenceText", .text).notNull()
                t.column("zone", .text).notNull()
                t.column("reviewed", .boolean).notNull()
                t.column("summary", .text).notNull()
                t.column("sortOrder", .integer).notNull()
            }

            try db.create(table: "app_settings") { t in
                t.column("id", .integer).primaryKey()
                t.column("confidence", .double).notNull()
                t.column("minObjectSize", .double).notNull()
                t.column("detectOnMotionOnly", .boolean).notNull()
                t.column("detectionFPS", .integer).notNull()
                t.column("enabledObjects", .text).notNull()
                t.column("detectorModel", .text).notNull()
                t.column("detectorRuntime", .text).notNull()
                t.column("recordingDirectory", .text).notNull()
                t.column("retentionDays", .integer).notNull()
                t.column("eventRetentionDays", .integer).notNull()
                t.column("overwriteOldest", .boolean).notNull()
                t.column("storageCapacityGB", .double).notNull()
                t.column("storageUsedGB", .double).notNull()
                t.column("requireTouchID", .boolean).notNull()
            }
        }

        return migrator
    }

    // MARK: - Seeding

    /// Inserts the sample cameras/events/settings only when the database is empty.
    public func seedIfNeeded() throws {
        try writer.write { db in
            let cameraCount = try Camera.fetchCount(db)
            if cameraCount == 0 {
                for camera in Fixtures.cameras {
                    try camera.insert(db)
                }
            }
            let eventCount = try DetectionEvent.fetchCount(db)
            if eventCount == 0 {
                for event in Fixtures.events {
                    try event.insert(db)
                }
            }
            if try AppSettings.fetchCount(db) == 0 {
                try Fixtures.settings().insert(db)
            }
        }
    }

    // MARK: - Cameras

    public func fetchCameras() throws -> [Camera] {
        try writer.read { db in
            try Camera.order(Column("sortOrder")).fetchAll(db)
        }
    }

    public func saveCamera(_ camera: Camera) throws {
        try writer.write { db in
            try camera.save(db)
        }
    }

    // MARK: - Events

    public func fetchEvents() throws -> [DetectionEvent] {
        try writer.read { db in
            try DetectionEvent.order(Column("sortOrder")).fetchAll(db)
        }
    }

    public func saveEvent(_ event: DetectionEvent) throws {
        try writer.write { db in
            try event.save(db)
        }
    }

    // MARK: - Settings

    public func settings() throws -> AppSettings {
        let stored = try writer.read { db in
            try AppSettings.fetchOne(db, key: 1)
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

    public func saveSettings(_ settings: AppSettings) throws {
        try writer.write { db in
            try settings.save(db)
        }
    }
}
