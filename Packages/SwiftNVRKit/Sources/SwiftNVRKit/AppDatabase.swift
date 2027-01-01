import Foundation
import SQLite3

/// The single store for SwiftNVR: cameras, events, regions and settings live in a SQLite
/// database accessed through the system libsqlite3 (no third-party dependencies).
public final class AppDatabase: @unchecked Sendable {
    private let connection: SQLiteConnection
    /// On-disk path, or nil for in-memory databases (which cannot be backed up or restored).
    private let filePath: String?
    private let lock = NSLock()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    /// Opens (or creates) the database at `path` and migrates it to the current schema.
    public init(path: String) throws {
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let connection = try SQLiteConnection(path: path)
        try connection.execute("PRAGMA journal_mode = WAL; PRAGMA foreign_keys = ON;")
        self.connection = connection
        self.filePath = path
        try migrate()
    }

    /// In-memory database, used by tests.
    public init(inMemory: Bool = true) throws {
        let connection = try SQLiteConnection(path: ":memory:")
        self.connection = connection
        self.filePath = nil
        try migrate()
    }

    // MARK: - Locking helper

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    // MARK: - Migrations

    private struct LegacyCamera {
        let id: String
        let name: String
        let model: String
        let host: String
        let codec: String
        let resolution: String
        let isDetecting: Bool
        let confidenceOverride: Double?
        let rtspURL: String
    }

    private func migrate() throws {
        try withLock {
            try connection.execute("CREATE TABLE IF NOT EXISTS schema_migrations (version TEXT PRIMARY KEY, applied_at REAL NOT NULL)")
            let applied = try connection.query("SELECT version FROM schema_migrations") { $0.string(0) }
            if applied.contains("v3") && applied.contains("v4") && applied.contains("v5") && applied.contains("v6") && applied.contains("v7") && applied.contains("v8") && applied.contains("v9") && applied.contains("v10") && applied.contains("v11") && applied.contains("v12") && applied.contains("v13") && applied.contains("v14") && applied.contains("v15") && applied.contains("v16") && applied.contains("v17") && applied.contains("v18") && applied.contains("v19") && applied.contains("v20") && applied.contains("v21") && applied.contains("v22") && applied.contains("v23") && applied.contains("v24") && applied.contains("v25") && applied.contains("v26") && applied.contains("v27") && applied.contains("v28") && applied.contains("v29") { return }

            if !applied.contains("v3") {
            try connection.transaction {
                // v3 is the real-data schema. Keep configured RTSP cameras from earlier schemas,
                // drop the old sample cameras/events/settings and rebuild the tables.
                let legacyCameras = try legacyLiveCameras()
                try connection.execute("""
                    DROP TABLE IF EXISTS camera;
                    DROP TABLE IF EXISTS event;
                    DROP TABLE IF EXISTS app_settings;
                    DROP TABLE IF EXISTS region;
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
                        detectionClassConfidences TEXT,
                        detectionMinObjectSizeOverride REAL,
                        detectionFPSOverride INTEGER,
                        rtspURL TEXT NOT NULL,
                        detectionURL TEXT,
                        recordingMode TEXT NOT NULL DEFAULT 'off',
                        sendToInbox INTEGER NOT NULL DEFAULT 0,
                        useONVIFMotionTrigger INTEGER NOT NULL DEFAULT 0,
                        detectionTrigger TEXT NOT NULL DEFAULT 'swiftNVR',
                        onvifConnection TEXT,
                        homeKitEnabled INTEGER NOT NULL DEFAULT 0,
                        homeKitAID INTEGER,
                        rtspTLSTrust TEXT NOT NULL DEFAULT 'system',
                        isDoorbell INTEGER NOT NULL DEFAULT 0,
                        hksvVersion TEXT NOT NULL DEFAULT 'classic'
                    );
                    CREATE TABLE event (
                        id TEXT PRIMARY KEY,
                        title TEXT NOT NULL,
                        objectClass TEXT NOT NULL,
                        confidence REAL NOT NULL,
                        cameraID TEXT NOT NULL,
                        cameraName TEXT NOT NULL,
                        boxes TEXT NOT NULL,
                        startedAt REAL NOT NULL,
                        duration REAL NOT NULL,
                        zone TEXT NOT NULL,
                        reviewed INTEGER NOT NULL,
                        summary TEXT NOT NULL,
                        snapshotPath TEXT,
                        tags TEXT NOT NULL DEFAULT '[]',
                        inInbox INTEGER NOT NULL DEFAULT 1
                    );
                    CREATE TABLE app_settings (
                        id INTEGER PRIMARY KEY,
                        confidence REAL NOT NULL,
                        classConfidences TEXT NOT NULL DEFAULT '',
                        minObjectSize REAL NOT NULL,
                        detectionFPS INTEGER NOT NULL,
                        enabledObjects TEXT NOT NULL,
                        recordingRetentionDays INTEGER NOT NULL DEFAULT 30,
                        storageLimitGB INTEGER NOT NULL DEFAULT 50,
                        appearance TEXT NOT NULL DEFAULT 'system',
                        recordingSegmentMinutes INTEGER NOT NULL DEFAULT 5,
                        motionSensitivity TEXT NOT NULL DEFAULT 'low'
                    );
                    CREATE TABLE region (
                        id TEXT PRIMARY KEY,
                        cameraID TEXT NOT NULL,
                        name TEXT NOT NULL,
                        kind TEXT NOT NULL,
                        points TEXT NOT NULL,
                        enabled INTEGER NOT NULL,
                        sortOrder INTEGER NOT NULL
                    );
                    """)
                for (index, legacy) in legacyCameras.enumerated() {
                    let camera = Camera(
                        id: legacy.id,
                        name: legacy.name,
                        model: legacy.model,
                        host: legacy.host,
                        codec: legacy.codec,
                        resolution: legacy.resolution,
                        isDetecting: legacy.isDetecting,
                        sortOrder: index,
                        detectionClassConfidences: legacy.confidenceOverride.map { value in
                            [.person: value, .animal: value, .vehicle: value, .text: value]
                        },
                        rtspURL: legacy.rtspURL
                    )
                    try insertCamera(camera)
                }
                try connection.run(
                    "INSERT OR REPLACE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                    [.text("v3"), .double(Date().timeIntervalSince1970)]
                )
            }
            }

            if !applied.contains("v4") {
                try connection.transaction {
                    // Fresh v3 databases already have the columns; pre-v3 ones get them here.
                    let cameraColumns = try connection.query("PRAGMA table_info(camera)") { $0.string(1) }
                    if !cameraColumns.contains("recordingMode") {
                        try connection.execute("ALTER TABLE camera ADD COLUMN recordingMode TEXT NOT NULL DEFAULT 'off'")
                    }
                    let settingsColumns = try connection.query("PRAGMA table_info(app_settings)") { $0.string(1) }
                    if !settingsColumns.contains("recordingRetentionDays") {
                        try connection.execute("ALTER TABLE app_settings ADD COLUMN recordingRetentionDays INTEGER NOT NULL DEFAULT 30")
                    }
                    try connection.run(
                        "INSERT OR REPLACE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                        [.text("v4"), .double(Date().timeIntervalSince1970)]
                    )
                }
            }

            if !applied.contains("v5") {
                try connection.transaction {
                    // Per-camera detection overrides: objects, minimum object size and rate.
                    let cameraColumns = try connection.query("PRAGMA table_info(camera)") { $0.string(1) }
                    if !cameraColumns.contains("detectionObjectsOverride") {
                        try connection.execute("ALTER TABLE camera ADD COLUMN detectionObjectsOverride TEXT")
                    }
                    if !cameraColumns.contains("detectionMinObjectSizeOverride") {
                        try connection.execute("ALTER TABLE camera ADD COLUMN detectionMinObjectSizeOverride REAL")
                    }
                    if !cameraColumns.contains("detectionFPSOverride") {
                        try connection.execute("ALTER TABLE camera ADD COLUMN detectionFPSOverride INTEGER")
                    }
                    try connection.run(
                        "INSERT OR REPLACE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                        [.text("v5"), .double(Date().timeIntervalSince1970)]
                    )
                }
            }

            if !applied.contains("v6") {
                try connection.transaction {
                    // Optional separate (sub)stream URL used only for object detection.
                    let cameraColumns = try connection.query("PRAGMA table_info(camera)") { $0.string(1) }
                    if !cameraColumns.contains("detectionURL") {
                        try connection.execute("ALTER TABLE camera ADD COLUMN detectionURL TEXT")
                    }
                    try connection.run(
                        "INSERT OR REPLACE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                        [.text("v6"), .double(Date().timeIntervalSince1970)]
                    )
                }
            }

            if !applied.contains("v7") {
                try connection.transaction {
                    // Face is no longer a separate event class: migrate Face events to Person
                    // with a "face" tag, add the tags column, and clean legacy .face entries from
                    // object-class settings.
                    let eventColumns = try connection.query("PRAGMA table_info(event)") { $0.string(1) }
                    if !eventColumns.contains("tags") {
                        try connection.execute("ALTER TABLE event ADD COLUMN tags TEXT NOT NULL DEFAULT '[]'")
                    }
                    try connection.execute("""
                        UPDATE event SET
                            objectClass = 'person',
                            tags = '[\"face\"]',
                            title = replace(title, 'Face at ', 'Person at '),
                            summary = replace(summary, 'Face detected', 'Person detected (face)')
                        WHERE objectClass = 'face'
                        """)

                    let enabledRows = try connection.query("SELECT enabledObjects FROM app_settings WHERE id = 1") { $0.string(0) }
                    if let raw = enabledRows.first,
                       let data = raw.data(using: .utf8),
                       let objects = try? JSONDecoder().decode([ObjectClass].self, from: data) {
                        let normalized = Camera.normalizedObjects(objects)
                        if normalized != objects {
                            try connection.run(
                                "UPDATE app_settings SET enabledObjects = ? WHERE id = 1",
                                [.text(try encode(normalized))]
                            )
                        }
                    }

                    let cameraRows = try connection.query(
                        "SELECT id, detectionObjectsOverride FROM camera WHERE detectionObjectsOverride IS NOT NULL"
                    ) { ($0.string(0), $0.string(1)) }
                    for (cameraID, raw) in cameraRows {
                        guard let data = raw.data(using: .utf8),
                              let objects = try? JSONDecoder().decode([ObjectClass].self, from: data) else { continue }
                        let normalized = Camera.normalizedObjects(objects)
                        if normalized != objects {
                            try connection.run(
                                "UPDATE camera SET detectionObjectsOverride = ? WHERE id = ?",
                                [.text(try encode(normalized)), .text(cameraID)]
                            )
                        }
                    }

                    try connection.run(
                        "INSERT OR REPLACE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                        [.text("v7"), .double(Date().timeIntervalSince1970)]
                    )
                }
            }

            if !applied.contains("v8") {
                try connection.transaction {
                    // Inbox opt-in: cameras default to not sending new events to the Inbox;
                    // existing stored events keep their current Inbox presence.
                    let cameraColumns = try connection.query("PRAGMA table_info(camera)") { $0.string(1) }
                    if !cameraColumns.contains("sendToInbox") {
                        try connection.execute("ALTER TABLE camera ADD COLUMN sendToInbox INTEGER NOT NULL DEFAULT 0")
                    }
                    let eventColumns = try connection.query("PRAGMA table_info(event)") { $0.string(1) }
                    if !eventColumns.contains("inInbox") {
                        try connection.execute("ALTER TABLE event ADD COLUMN inInbox INTEGER NOT NULL DEFAULT 1")
                    }
                    try connection.run(
                        "INSERT OR REPLACE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                        [.text("v8"), .double(Date().timeIntervalSince1970)]
                    )
                }
            }

            if !applied.contains("v9") {
                try connection.transaction {
                    // Configurable disk guard for all SwiftNVR storage.
                    let settingsColumns = try connection.query("PRAGMA table_info(app_settings)") { $0.string(1) }
                    if !settingsColumns.contains("storageLimitGB") {
                        try connection.execute("ALTER TABLE app_settings ADD COLUMN storageLimitGB INTEGER NOT NULL DEFAULT 50")
                    }
                    try connection.run(
                        "INSERT OR REPLACE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                        [.text("v9"), .double(Date().timeIntervalSince1970)]
                    )
                }
            }

            if !applied.contains("v10") {
                try connection.transaction {
                    // Light / dark / system appearance preference.
                    let settingsColumns = try connection.query("PRAGMA table_info(app_settings)") { $0.string(1) }
                    if !settingsColumns.contains("appearance") {
                        try connection.execute("ALTER TABLE app_settings ADD COLUMN appearance TEXT NOT NULL DEFAULT 'system'")
                    }
                    try connection.run(
                        "INSERT OR REPLACE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                        [.text("v10"), .double(Date().timeIntervalSince1970)]
                    )
                }
            }

            if !applied.contains("v11") {
                try connection.transaction {
                    // Clean up overlapping Motion events and exact duplicate events created by
                    // older versions (multiple motion components / duplicate Vision observations).
                    try mergeOverlappingEvents()
                    try connection.run(
                        "INSERT OR REPLACE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                        [.text("v11"), .double(Date().timeIntervalSince1970)]
                    )
                }
            }

            if !applied.contains("v12") {
                try connection.transaction {
                    // Configurable recording file length (minutes per MP4 segment).
                    let settingsColumns = try connection.query("PRAGMA table_info(app_settings)") { $0.string(1) }
                    if !settingsColumns.contains("recordingSegmentMinutes") {
                        try connection.execute("ALTER TABLE app_settings ADD COLUMN recordingSegmentMinutes INTEGER NOT NULL DEFAULT 5")
                    }
                    try connection.run(
                        "INSERT OR REPLACE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                        [.text("v12"), .double(Date().timeIntervalSince1970)]
                    )
                }
            }

            if !applied.contains("v13") {
                try connection.transaction {
                    let settingsColumns = try connection.query("PRAGMA table_info(app_settings)") { $0.string(1) }
                    if !settingsColumns.contains("motionSensitivity") {
                        try connection.execute("ALTER TABLE app_settings ADD COLUMN motionSensitivity TEXT NOT NULL DEFAULT 'low'")
                    }
                    try connection.run(
                        "INSERT OR REPLACE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                        [.text("v13"), .double(Date().timeIntervalSince1970)]
                    )
                }
            }

            if !applied.contains("v14") {
                try connection.transaction {
                    // Optional ONVIF camera motion trigger (wakes detection in events recording mode).
                    let cameraColumns = try connection.query("PRAGMA table_info(camera)") { $0.string(1) }
                    if !cameraColumns.contains("useONVIFMotionTrigger") {
                        try connection.execute("ALTER TABLE camera ADD COLUMN useONVIFMotionTrigger INTEGER NOT NULL DEFAULT 0")
                    }
                    try connection.run(
                        "INSERT OR REPLACE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                        [.text("v14"), .double(Date().timeIntervalSince1970)]
                    )
                }
            }

            if !applied.contains("v15") {
                try connection.transaction {
                    // Per-camera HomeKit publication/streaming mode.
                    let cameraColumns = try connection.query("PRAGMA table_info(camera)") { $0.string(1) }
                    if !cameraColumns.contains("homeKitMode") {
                        try connection.execute("ALTER TABLE camera ADD COLUMN homeKitMode TEXT NOT NULL DEFAULT 'off'")
                    }
                    try connection.run(
                        "INSERT OR REPLACE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                        [.text("v15"), .double(Date().timeIntervalSince1970)]
                    )
                }
            }

            if !applied.contains("v16") {
                try connection.transaction {
                    // HomeKit bridge identity/configuration and paired controllers.
                    try connection.execute("""
                        CREATE TABLE IF NOT EXISTS homekit_bridge (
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
                            isPaired INTEGER NOT NULL DEFAULT 0
                        );
                        CREATE TABLE IF NOT EXISTS homekit_pairing (
                            id TEXT PRIMARY KEY,
                            publicKey TEXT NOT NULL,
                            permissions INTEGER NOT NULL,
                            addedAt REAL NOT NULL
                        );
                        """)
                    try connection.run(
                        "INSERT OR REPLACE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                        [.text("v16"), .double(Date().timeIntervalSince1970)]
                    )
                }
            }

            if !applied.contains("v17") {
                try connection.transaction {
                    // HAP device ID and persisted failed Pair Setup attempts for the bridge.
                    let bridgeColumns = try connection.query("PRAGMA table_info(homekit_bridge)") { $0.string(1) }
                    if !bridgeColumns.contains("deviceID") {
                        try connection.execute("ALTER TABLE homekit_bridge ADD COLUMN deviceID TEXT NOT NULL DEFAULT ''")
                    }
                    if !bridgeColumns.contains("failedAttempts") {
                        try connection.execute("ALTER TABLE homekit_bridge ADD COLUMN failedAttempts INTEGER NOT NULL DEFAULT 0")
                    }
                    try connection.run(
                        "INSERT OR REPLACE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                        [.text("v17"), .double(Date().timeIntervalSince1970)]
                    )
                }
            }

            if !applied.contains("v18") {
                try connection.transaction {
                    // Per-camera HomeKit exposure is a simple on/off switch, and classic HKSV
                    // recording state (hub-selected configuration and switches) is persisted.
                    let cameraColumns = try connection.query("PRAGMA table_info(camera)") { $0.string(1) }
                    if !cameraColumns.contains("homeKitEnabled") {
                        try connection.execute("ALTER TABLE camera ADD COLUMN homeKitEnabled INTEGER NOT NULL DEFAULT 0")
                    }
                    if cameraColumns.contains("homeKitMode") {
                        try connection.execute("""
                            UPDATE camera
                            SET homeKitEnabled = CASE
                                WHEN homeKitMode IS NOT NULL AND homeKitMode != 'off' THEN 1
                                ELSE 0
                            END
                            """)
                        try connection.execute("ALTER TABLE camera DROP COLUMN homeKitMode")
                    }
                    try connection.execute("""
                        CREATE TABLE IF NOT EXISTS homekit_camera_recording (
                            cameraID TEXT PRIMARY KEY,
                            selectedConfiguration TEXT,
                            recordingActive INTEGER NOT NULL DEFAULT 0,
                            recordingAudioActive INTEGER NOT NULL DEFAULT 1,
                            homeKitCameraActive INTEGER NOT NULL DEFAULT 1,
                            eventSnapshotsActive INTEGER NOT NULL DEFAULT 1,
                            periodicSnapshotsActive INTEGER NOT NULL DEFAULT 1
                        );
                        """)
                    try connection.run(
                        "INSERT OR REPLACE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                        [.text("v18"), .double(Date().timeIntervalSince1970)]
                    )
                }
            }

            if !applied.contains("v19") {
                try connection.transaction {
                    // Tracks the advertised HomeKit live-streaming profile so a one-time
                    // configNumber bump makes controllers refetch the new resolutions.
                    let bridgeTable = try connection.query(
                        "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'homekit_bridge'"
                    ) { $0.string(0) }
                    if !bridgeTable.isEmpty {
                        let bridgeColumns = try connection.query("PRAGMA table_info(homekit_bridge)") { $0.string(1) }
                        if !bridgeColumns.contains("liveProfileVersion") {
                            try connection.execute("ALTER TABLE homekit_bridge ADD COLUMN liveProfileVersion INTEGER NOT NULL DEFAULT 1")
                        }
                    }
                    try connection.run(
                        "INSERT OR REPLACE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                        [.text("v19"), .double(Date().timeIntervalSince1970)]
                    )
                }
            }

            if !applied.contains("v20") {
                try connection.transaction {
                    // Automatic backup preferences. Older test fixtures may not have
                    // app_settings yet; later migrations create it with these columns.
                    let settingsTables = try connection.query(
                        "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'app_settings'"
                    ) { $0.string(0) }
                    if !settingsTables.isEmpty {
                        let settingsColumns = try connection.query("PRAGMA table_info(app_settings)") { $0.string(1) }
                        if !settingsColumns.contains("backupEnabled") {
                            try connection.execute("ALTER TABLE app_settings ADD COLUMN backupEnabled INTEGER NOT NULL DEFAULT 0")
                        }
                        if !settingsColumns.contains("backupInterval") {
                            try connection.execute("ALTER TABLE app_settings ADD COLUMN backupInterval TEXT NOT NULL DEFAULT 'daily'")
                        }
                        if !settingsColumns.contains("backupRetentionCount") {
                            try connection.execute("ALTER TABLE app_settings ADD COLUMN backupRetentionCount INTEGER NOT NULL DEFAULT 7")
                        }
                    }
                    try connection.run(
                        "INSERT OR REPLACE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                        [.text("v20"), .double(Date().timeIntervalSince1970)]
                    )
                }
            }

            if !applied.contains("v21") {
                try connection.transaction {
                    // Multi-detection events: one event can span several object classes
                    // (e.g. person + animal). Existing rows fall back to their single
                    // objectClass when the column is empty.
                    let eventTables = try connection.query(
                        "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'event'"
                    ) { $0.string(0) }
                    if !eventTables.isEmpty {
                        let eventColumns = try connection.query("PRAGMA table_info(event)") { $0.string(1) }
                        if !eventColumns.contains("objectClasses") {
                            try connection.execute("ALTER TABLE event ADD COLUMN objectClasses TEXT NOT NULL DEFAULT '[]'")
                        }
                    }
                    try connection.run(
                        "INSERT OR REPLACE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                        [.text("v21"), .double(Date().timeIntervalSince1970)]
                    )
                }
            }

            if !applied.contains("v22") {
                try connection.transaction {
                    // Per-class confidence thresholds: global map on app_settings and a
                    // per-camera override map. Existing single-value camera overrides are
                    // expanded to every class so their tuning is preserved.
                    let cameraTables = try connection.query(
                        "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'camera'"
                    ) { $0.string(0) }
                    if !cameraTables.isEmpty {
                        let cameraColumns = try connection.query("PRAGMA table_info(camera)") { $0.string(1) }
                        if !cameraColumns.contains("detectionClassConfidences") {
                            try connection.execute("ALTER TABLE camera ADD COLUMN detectionClassConfidences TEXT")
                        }
                        if cameraColumns.contains("detectionConfidenceOverride") {
                            let legacy = try connection.query(
                                "SELECT id, detectionConfidenceOverride FROM camera WHERE detectionConfidenceOverride IS NOT NULL AND detectionClassConfidences IS NULL"
                            ) { ($0.string(0), $0.double(1)) }
                            for (id, value) in legacy {
                                let map: [ObjectClass: Double] = [.person: value, .animal: value, .vehicle: value, .text: value]
                                try connection.run(
                                    "UPDATE camera SET detectionClassConfidences = ? WHERE id = ?",
                                    [.text(try encode(map)), .text(id)]
                                )
                            }
                        }
                    }
                    let settingsTables = try connection.query(
                        "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'app_settings'"
                    ) { $0.string(0) }
                    if !settingsTables.isEmpty {
                        let settingsColumns = try connection.query("PRAGMA table_info(app_settings)") { $0.string(1) }
                        if !settingsColumns.contains("classConfidences") {
                            try connection.execute("ALTER TABLE app_settings ADD COLUMN classConfidences TEXT NOT NULL DEFAULT ''")
                        }
                    }
                    try connection.run(
                        "INSERT OR REPLACE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                        [.text("v22"), .double(Date().timeIntervalSince1970)]
                    )
                }
            }

            if !applied.contains("v23") {
                try connection.transaction {
                    // Stable per-camera HAP accessory IDs. AIDs used to be assigned
                    // positionally, so enabling a camera renumbered every later
                    // camera and controllers re-attributed stored recordings.
                    let cameraTables = try connection.query(
                        "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'camera'"
                    ) { $0.string(0) }
                    if !cameraTables.isEmpty {
                        let cameraColumns = try connection.query("PRAGMA table_info(camera)") { $0.string(1) }
                        if !cameraColumns.contains("homeKitAID") {
                            try connection.execute("ALTER TABLE camera ADD COLUMN homeKitAID INTEGER")
                        }
                    }
                    try connection.run(
                        "INSERT OR REPLACE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                        [.text("v23"), .double(Date().timeIntervalSince1970)]
                    )
                }
            }
            if !applied.contains("v24") {
                try connection.transaction {
                    // Configurable recordings location (e.g. an external drive).
                    // NULL keeps the default Application Support location.
                    let settingsTables = try connection.query(
                        "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'app_settings'"
                    ) { $0.string(0) }
                    if !settingsTables.isEmpty {
                        let settingsColumns = try connection.query("PRAGMA table_info(app_settings)") { $0.string(1) }
                        if !settingsColumns.contains("recordingsDirectoryPath") {
                            try connection.execute("ALTER TABLE app_settings ADD COLUMN recordingsDirectoryPath TEXT")
                        }
                    }
                    try connection.run(
                        "INSERT OR REPLACE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                        [.text("v24"), .double(Date().timeIntervalSince1970)]
                    )
                }
            }
            if !applied.contains("v25") {
                try connection.transaction {
                    // Per-camera TLS trust for rtsps:// streams. 'system' keeps default
                    // certificate verification; 'untrusted' and 'pinned:<sha256>' opt in.
                    let cameraTables = try connection.query(
                        "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'camera'"
                    ) { $0.string(0) }
                    if !cameraTables.isEmpty {
                        let cameraColumns = try connection.query("PRAGMA table_info(camera)") { $0.string(1) }
                        if !cameraColumns.contains("rtspTLSTrust") {
                            try connection.execute("ALTER TABLE camera ADD COLUMN rtspTLSTrust TEXT NOT NULL DEFAULT 'system'")
                        }
                    }
                    try connection.run(
                        "INSERT OR REPLACE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                        [.text("v25"), .double(Date().timeIntervalSince1970)]
                    )
                }
            }
            if !applied.contains("v26") {
                try connection.transaction {
                    // Video doorbell flag: builds the HomeKit accessory with the Doorbell
                    // service so button presses reach HomeKit.
                    let cameraTables = try connection.query(
                        "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'camera'"
                    ) { $0.string(0) }
                    if !cameraTables.isEmpty {
                        let cameraColumns = try connection.query("PRAGMA table_info(camera)") { $0.string(1) }
                        if !cameraColumns.contains("isDoorbell") {
                            try connection.execute("ALTER TABLE camera ADD COLUMN isDoorbell INTEGER NOT NULL DEFAULT 0")
                        }
                    }
                    try connection.run(
                        "INSERT OR REPLACE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                        [.text("v26"), .double(Date().timeIntervalSince1970)]
                    )
                }
            }

            if !applied.contains("v27") {
                try connection.transaction {
                    // Detection trigger replaces the events-mode-only ONVIF wake switch.
                    let cameraColumns = try connection.query("PRAGMA table_info(camera)") { $0.string(1) }
                    if !cameraColumns.isEmpty {
                        if !cameraColumns.contains("detectionTrigger") {
                            try connection.execute("ALTER TABLE camera ADD COLUMN detectionTrigger TEXT NOT NULL DEFAULT 'swiftNVR'")
                            if cameraColumns.contains("useONVIFMotionTrigger") {
                                try connection.execute("UPDATE camera SET detectionTrigger = 'onvif' WHERE useONVIFMotionTrigger = 1 AND recordingMode = 'events'")
                            }
                        }
                        if !cameraColumns.contains("onvifConnection") {
                            try connection.execute("ALTER TABLE camera ADD COLUMN onvifConnection TEXT")
                        }
                    }
                    try connection.run(
                        "INSERT OR REPLACE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                        [.text("v27"), .double(Date().timeIntervalSince1970)]
                    )
                }
            }

            if !applied.contains("v28") {
                try connection.transaction {
                    // Per-camera HKSV model selection plus the 17.99 ingest credential store.
                    let cameraColumns = try connection.query("PRAGMA table_info(camera)") { $0.string(1) }
                    if !cameraColumns.isEmpty, !cameraColumns.contains("hksvVersion") {
                        try connection.execute("ALTER TABLE camera ADD COLUMN hksvVersion TEXT NOT NULL DEFAULT 'classic'")
                    }
                    try connection.execute("""
                        CREATE TABLE IF NOT EXISTS hksv_ingest (
                            cameraID TEXT PRIMARY KEY,
                            privateKeyDER BLOB NOT NULL,
                            publicKeySPKIDER BLOB NOT NULL,
                            clientCertificateDER BLOB,
                            caDER BLOB,
                            publishingPointURL TEXT,
                            publishingPointServerCACertificates TEXT NOT NULL DEFAULT '[]',
                            keys TEXT NOT NULL DEFAULT '{}',
                            currentKeyID INTEGER
                        )
                        """)
                    try connection.run(
                        "INSERT OR REPLACE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                        [.text("v28"), .double(Date().timeIntervalSince1970)]
                    )
                }
            }

            if !applied.contains("v29") {
                try connection.transaction {
                    let columns = try connection.query("PRAGMA table_info(hksv_ingest)") { $0.string(1) }
                    if !columns.contains("sessionNumber") {
                        try connection.execute("ALTER TABLE hksv_ingest ADD COLUMN sessionNumber INTEGER NOT NULL DEFAULT 0")
                    }
                    try connection.run(
                        "INSERT OR REPLACE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                        [.text("v29"), .double(Date().timeIntervalSince1970)]
                    )
                }
            }
        }
    }

    private struct EventMergeRow {
        let id: String
        let cameraID: String
        let objectClass: String
        var startedAt: Double
        var duration: Double
    }

    private func mergeOverlappingEvents() throws {
        let rows = try connection.query("""
            SELECT id, cameraID, objectClass, startedAt, duration
            FROM event ORDER BY cameraID, objectClass, startedAt
            """) { row in
            EventMergeRow(
                id: row.string(0),
                cameraID: row.string(1),
                objectClass: row.string(2),
                startedAt: row.double(3),
                duration: row.double(4)
            )
        }
        var groups: [String: [EventMergeRow]] = [:]
        for row in rows {
            groups["\(row.cameraID)|\(row.objectClass)", default: []].append(row)
        }
        for (_, group) in groups {
            let sorted = group.sorted { $0.startedAt < $1.startedAt }
            var index = 0
            while index < sorted.count {
                let original = sorted[index]
                var current = original
                var nextIndex = index + 1
                while nextIndex < sorted.count {
                    let next = sorted[nextIndex]
                    let currentEnd = current.startedAt + max(current.duration, 0)
                    let nextEnd = next.startedAt + max(next.duration, 0)
                    let shouldMerge: Bool
                    if current.objectClass == ObjectClass.motion.rawValue {
                        // Generic motion is a single ongoing condition: merge any chain of
                        // overlapping/touching Motion events.
                        shouldMerge = next.startedAt <= currentEnd + 1.0
                    } else {
                        // Exact duplicates (same class, same start and duration ±0.75 s).
                        shouldMerge = abs(next.startedAt - current.startedAt) < 0.75
                            && abs(next.duration - current.duration) < 0.75
                    }
                    guard shouldMerge else { break }
                    let mergedEnd = max(currentEnd, nextEnd)
                    current.duration = max(current.duration, mergedEnd - current.startedAt)
                    try connection.run("DELETE FROM event WHERE id = ?", [.text(next.id)])
                    nextIndex += 1
                }
                if abs(current.duration - original.duration) > 0.001 {
                    try connection.run(
                        "UPDATE event SET duration = ? WHERE id = ?",
                        [.double(current.duration), .text(current.id)]
                    )
                }
                index = nextIndex
            }
        }
    }

    /// Reads RTSP cameras from a pre-v3 database, if one exists.
    private func legacyLiveCameras() throws -> [LegacyCamera] {
        let tables = try connection.query("SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'camera'") { $0.string(0) }
        guard !tables.isEmpty else { return [] }
        let columns = try connection.query("PRAGMA table_info(camera)") { $0.string(1) }
        guard columns.contains("rtspURL") else { return [] }
        return try connection.query("""
            SELECT id, name, model, host, codec, resolution, isDetecting, detectionConfidenceOverride, rtspURL
            FROM camera WHERE rtspURL <> '' ORDER BY sortOrder
            """) { row in
            var resolution = row.string(5)
            if resolution == "Live" { resolution = "" }
            return LegacyCamera(
                id: row.string(0),
                name: row.string(1),
                model: row.string(2),
                host: row.string(3),
                codec: row.string(4),
                resolution: resolution,
                isDetecting: row.bool(6),
                confidenceOverride: row.optionalDouble(7),
                rtspURL: row.string(8)
            )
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
                SELECT id, name, model, host, codec, resolution, isDetecting, sortOrder,
                       detectionObjectsOverride, detectionClassConfidences, detectionMinObjectSizeOverride,
                       detectionFPSOverride, rtspURL, detectionURL, recordingMode, sendToInbox, detectionTrigger,
                       homeKitEnabled, homeKitAID, rtspTLSTrust, isDoorbell, onvifConnection, hksvVersion
                FROM camera ORDER BY sortOrder
                """) { row in
                let objectsOverride: [ObjectClass]? = try row.optionalString(8).map {
                    try decode([ObjectClass].self, from: $0)
                }
                let classConfidences: [ObjectClass: Double]? = try row.optionalString(9).map {
                    try decode([ObjectClass: Double].self, from: $0)
                }
                return Camera(
                    id: row.string(0),
                    name: row.string(1),
                    model: row.string(2),
                    host: row.string(3),
                    codec: row.string(4),
                    resolution: row.string(5),
                    isDetecting: row.bool(6),
                    sortOrder: row.int(7),
                    detectionObjectsOverride: objectsOverride,
                    detectionClassConfidences: classConfidences,
                    detectionMinObjectSizeOverride: row.optionalDouble(10),
                    detectionFPSOverride: row.optionalInt(11),
                    rtspURL: row.string(12),
                    detectionURL: row.optionalString(13),
                    recordingMode: RecordingMode(rawValue: row.string(14)) ?? .off,
                    sendToInbox: row.bool(15),
                    detectionTrigger: DetectionTrigger(rawValue: row.string(16)) ?? .swiftNVR,
                    onvifConnection: row.optionalString(21).flatMap { try? decode(ONVIFConnection.self, from: $0) },
                    homeKitEnabled: row.bool(17),
                    homeKitAID: row.optionalInt(18),
                    rtspTLSTrust: RTSPTLSTrustPolicy.fromStoredValue(row.optionalString(19)),
                    isDoorbell: row.bool(20),
                    hksvVersion: HKSVVersion(rawValue: row.optionalString(22) ?? "") ?? .classic
                )
            }
        }
    }

    private func insertCamera(_ camera: Camera) throws {
        try connection.run("""
            INSERT INTO camera (id, name, model, host, codec, resolution, isDetecting, sortOrder,
                               detectionObjectsOverride, detectionClassConfidences, detectionMinObjectSizeOverride,
                               detectionFPSOverride, rtspURL, detectionURL, recordingMode, sendToInbox, detectionTrigger,
                               homeKitEnabled, homeKitAID, rtspTLSTrust, isDoorbell, onvifConnection, hksvVersion)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name, model = excluded.model, host = excluded.host, codec = excluded.codec,
                resolution = excluded.resolution, isDetecting = excluded.isDetecting, sortOrder = excluded.sortOrder,
                detectionObjectsOverride = excluded.detectionObjectsOverride,
                detectionClassConfidences = excluded.detectionClassConfidences,
                detectionMinObjectSizeOverride = excluded.detectionMinObjectSizeOverride,
                detectionFPSOverride = excluded.detectionFPSOverride,
                rtspURL = excluded.rtspURL, detectionURL = excluded.detectionURL, recordingMode = excluded.recordingMode,
                sendToInbox = excluded.sendToInbox, detectionTrigger = excluded.detectionTrigger,
                homeKitEnabled = excluded.homeKitEnabled,
                homeKitAID = excluded.homeKitAID,
                rtspTLSTrust = excluded.rtspTLSTrust,
                isDoorbell = excluded.isDoorbell,
                onvifConnection = excluded.onvifConnection,
                hksvVersion = excluded.hksvVersion
            """, [
                .text(camera.id),
                .text(camera.name),
                .text(camera.model),
                .text(camera.host),
                .text(camera.codec),
                .text(camera.resolution),
                .int(camera.isDetecting ? 1 : 0),
                .int(camera.sortOrder),
                camera.detectionObjectsOverride.map { .text((try? encode($0)) ?? "[]") } ?? .null,
                camera.detectionClassConfidences.map { .text((try? encode($0)) ?? "{}") } ?? .null,
                camera.detectionMinObjectSizeOverride.map { .double($0) } ?? .null,
                camera.detectionFPSOverride.map { .int($0) } ?? .null,
                .text(camera.rtspURL),
                camera.detectionURL.map { .text($0) } ?? .null,
                .text(camera.recordingMode.rawValue),
                .int(camera.sendToInbox ? 1 : 0),
                .text(camera.detectionTrigger.rawValue),
                .int(camera.homeKitEnabled ? 1 : 0),
                camera.homeKitAID.map { .int($0) } ?? .null,
                .text(camera.rtspTLSTrust.storedValue),
                .int(camera.isDoorbell ? 1 : 0),
                camera.onvifConnection.flatMap { try? encode($0) }.map { .text($0) } ?? .null,
                .text(camera.hksvVersion.rawValue),
            ])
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

    // MARK: - HKSV 17.99 ingest credentials

    /// Loads the persisted 17.99 ingest credentials for a camera, if any.
    public func fetchHKSVIngestCredentials(cameraID: String) throws -> HKSVIngestCredentialRecord? {
        try withLock {
            let rows = try connection.query("""
                SELECT privateKeyDER, publicKeySPKIDER, clientCertificateDER, caDER,
                       publishingPointURL, publishingPointServerCACertificates, keys, currentKeyID, sessionNumber
                FROM hksv_ingest WHERE cameraID = ?
                """, [.text(cameraID)]) { row in
                let serverCACertificates: [String] = (try? decode([String].self, from: row.string(5))) ?? []
                let keyStrings: [String: String] = (try? decode([String: String].self, from: row.string(6))) ?? [:]
                let keys: [UInt64: Data] = Dictionary(uniqueKeysWithValues: keyStrings.compactMap { entry in
                    guard let number = UInt64(entry.key), let data = Data(base64Encoded: entry.value) else { return nil }
                    return (number, data)
                })
                var record = HKSVIngestCredentialRecord(
                    privateKeyDER: row.blob(0),
                    publicKeySPKIDER: row.blob(1),
                    clientCertificateDER: row.optionalBlob(2),
                    caDER: row.optionalBlob(3),
                    publishingPointURL: row.optionalString(4),
                    publishingPointServerCACertificates: serverCACertificates.compactMap { Data(base64Encoded: $0) },
                    keys: keys,
                    currentKeyID: row.optionalInt(7).flatMap { UInt64(exactly: $0) }
                )
                record.sessionNumber = row.optionalInt(8).flatMap { UInt64(exactly: $0) } ?? 0
                return record
            }
            return rows.first
        }
    }

    public func saveHKSVIngestCredentials(cameraID: String, record: HKSVIngestCredentialRecord) throws {
        try withLock {
            try connection.run("""
                INSERT INTO hksv_ingest (cameraID, privateKeyDER, publicKeySPKIDER, clientCertificateDER,
                    caDER, publishingPointURL, publishingPointServerCACertificates, keys, currentKeyID, sessionNumber)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(cameraID) DO UPDATE SET
                    privateKeyDER = excluded.privateKeyDER,
                    publicKeySPKIDER = excluded.publicKeySPKIDER,
                    clientCertificateDER = excluded.clientCertificateDER,
                    caDER = excluded.caDER,
                    publishingPointURL = excluded.publishingPointURL,
                    publishingPointServerCACertificates = excluded.publishingPointServerCACertificates,
                    keys = excluded.keys,
                    currentKeyID = excluded.currentKeyID,
                    sessionNumber = MAX(sessionNumber, excluded.sessionNumber)
                """, [
                .text(cameraID),
                .blob(record.privateKeyDER),
                .blob(record.publicKeySPKIDER),
                record.clientCertificateDER.map { .blob($0) } ?? .null,
                record.caDER.map { .blob($0) } ?? .null,
                record.publishingPointURL.map { .text($0) } ?? .null,
                .text((try? encode(record.publishingPointServerCACertificates.map { $0.base64EncodedString() })) ?? "[]"),
                .text((try? encode(Dictionary(uniqueKeysWithValues: record.keys.map { (String($0.key), $0.value.base64EncodedString()) }))) ?? "{}"),
                record.currentKeyID.map { .int(Int($0)) } ?? .null,
                .int(Int(record.sessionNumber)),
            ])
        }
    }

    public func deleteHKSVIngestCredentials(cameraID: String) throws {
        try withLock {
            try connection.run("DELETE FROM hksv_ingest WHERE cameraID = ?", [.text(cameraID)])
        }
    }

    // MARK: - Events

    public func fetchEvents() throws -> [DetectionEvent] {
        try withLock {
            try connection.query("""
                SELECT id, title, objectClass, confidence, cameraID, cameraName, boxes, startedAt, duration,
                       zone, reviewed, summary, snapshotPath, tags, inInbox, objectClasses
                FROM event ORDER BY startedAt DESC
                """) { row in
                let boxes: [BoundingBox] = try decode([BoundingBox].self, from: row.string(6))
                let tags: [String] = (try? decode([String].self, from: row.string(13))) ?? []
                let primary = ObjectClass(rawValue: row.string(2)) ?? .person
                let storedClasses: [ObjectClass] = (try? decode([ObjectClass].self, from: row.string(15))) ?? []
                return DetectionEvent(
                    id: row.string(0),
                    title: row.string(1),
                    objectClass: primary,
                    objectClasses: storedClasses.isEmpty ? [primary] : storedClasses,
                    confidence: row.double(3),
                    cameraID: row.string(4),
                    cameraName: row.string(5),
                    boxes: boxes,
                    startedAt: Date(timeIntervalSince1970: row.double(7)),
                    duration: row.double(8),
                    zone: row.string(9),
                    reviewed: row.bool(10),
                    summary: row.string(11),
                    snapshotPath: row.string(12).isEmpty ? nil : row.string(12),
                    tags: tags,
                    inInbox: row.bool(14)
                )
            }
        }
    }

    public func saveEvent(_ event: DetectionEvent) throws {
        try withLock {
            try connection.run("""
                INSERT INTO event (id, title, objectClass, objectClasses, confidence, cameraID, cameraName, boxes,
                                   startedAt, duration, zone, reviewed, summary, snapshotPath, tags, inInbox)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    title = excluded.title, objectClass = excluded.objectClass,
                    objectClasses = excluded.objectClasses, confidence = excluded.confidence,
                    cameraID = excluded.cameraID, cameraName = excluded.cameraName, boxes = excluded.boxes,
                    startedAt = excluded.startedAt, duration = excluded.duration, zone = excluded.zone,
                    reviewed = excluded.reviewed, summary = excluded.summary, snapshotPath = excluded.snapshotPath,
                    tags = excluded.tags, inInbox = excluded.inInbox
                """, [
                    .text(event.id),
                    .text(event.title),
                    .text(event.objectClass.rawValue),
                    .text(try encode(event.objectClasses)),
                    .double(event.confidence),
                    .text(event.cameraID),
                    .text(event.cameraName),
                    .text(try encode(event.boxes)),
                    .double(event.startedAt.timeIntervalSince1970),
                    .double(event.duration),
                    .text(event.zone),
                    .int(event.reviewed ? 1 : 0),
                    .text(event.summary),
                    event.snapshotPath.map { .text($0) } ?? .null,
                    .text(try encode(event.tags)),
                    .int(event.inInbox ? 1 : 0),
                ])
        }
    }

    public func deleteEvent(id: String) throws {
        try withLock {
            try connection.run("DELETE FROM event WHERE id = ?", [.text(id)])
        }
    }

    /// Deletes every event recorded for a camera (used when a camera is removed).
    public func deleteEvents(cameraID: String) throws {
        try withLock {
            try connection.run("DELETE FROM event WHERE cameraID = ?", [.text(cameraID)])
        }
    }

    // MARK: - Regions (zones & masks)

    public func fetchRegions(cameraID: String? = nil) throws -> [CameraRegion] {
        try withLock {
            let sql: String
            let values: [SQLiteValue]
            if let cameraID {
                sql = "SELECT id, cameraID, name, kind, points, enabled, sortOrder FROM region WHERE cameraID = ? ORDER BY sortOrder"
                values = [.text(cameraID)]
            } else {
                sql = "SELECT id, cameraID, name, kind, points, enabled, sortOrder FROM region ORDER BY sortOrder"
                values = []
            }
            return try connection.query(sql, values) { row in
                let points: [NormalizedPoint] = try decode([NormalizedPoint].self, from: row.string(4))
                return CameraRegion(
                    id: row.string(0),
                    cameraID: row.string(1),
                    name: row.string(2),
                    kind: RegionKind(rawValue: row.string(3)) ?? .zone,
                    points: points,
                    enabled: row.bool(5),
                    sortOrder: row.int(6)
                )
            }
        }
    }

    public func saveRegion(_ region: CameraRegion) throws {
        try withLock {
            try connection.run("""
                INSERT INTO region (id, cameraID, name, kind, points, enabled, sortOrder)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    cameraID = excluded.cameraID, name = excluded.name, kind = excluded.kind,
                    points = excluded.points, enabled = excluded.enabled, sortOrder = excluded.sortOrder
                """, [
                    .text(region.id),
                    .text(region.cameraID),
                    .text(region.name),
                    .text(region.kind.rawValue),
                    .text(try encode(region.points)),
                    .int(region.enabled ? 1 : 0),
                    .int(region.sortOrder),
                ])
        }
    }

    public func deleteRegion(id: String) throws {
        try withLock {
            try connection.run("DELETE FROM region WHERE id = ?", [.text(id)])
        }
    }

    public func deleteRegions(cameraID: String) throws {
        try withLock {
            try connection.run("DELETE FROM region WHERE cameraID = ?", [.text(cameraID)])
        }
    }

    // MARK: - Settings

    public func settings() throws -> AppSettings {
        let stored: AppSettings? = try withLock {
            try connection.query("""
                SELECT confidence, classConfidences, minObjectSize, detectionFPS, enabledObjects, recordingRetentionDays, storageLimitGB, appearance, recordingSegmentMinutes, motionSensitivity, backupEnabled, backupInterval, backupRetentionCount, recordingsDirectoryPath
                FROM app_settings WHERE id = 1
                """) { row in
                var settings = AppSettings()
                settings.confidence = row.double(0)
                if !row.string(1).isEmpty,
                   let decoded: [ObjectClass: Double] = try? decode([ObjectClass: Double].self, from: row.string(1)),
                   !decoded.isEmpty {
                    settings.classConfidences = decoded
                }
                settings.minObjectSize = row.double(2)
                settings.detectionFPS = row.int(3)
                settings.enabledObjects = Camera.normalizedObjects(try decode([ObjectClass].self, from: row.string(4)))
                settings.recordingRetentionDays = row.int(5)
                settings.storageLimitGB = row.int(6)
                settings.appearance = AppAppearance(rawValue: row.string(7)) ?? .system
                settings.recordingSegmentMinutes = row.int(8)
                settings.motionSensitivity = MotionSensitivity(rawValue: row.string(9)) ?? .low
                settings.backupEnabled = row.bool(10)
                settings.backupInterval = BackupInterval(rawValue: row.string(11)) ?? .daily
                settings.backupRetentionCount = row.int(12)
                let recordingsPath = row.string(13)
                settings.recordingsDirectoryPath = recordingsPath.isEmpty ? nil : recordingsPath
                return settings
            }.first
        }
        return stored ?? AppSettings()
    }

    // MARK: - HomeKit bridge

    /// Returns the persisted bridge identity, creating a fresh identity on first access.
    public func homeKitBridge() throws -> HomeKitBridgeState {
        let existing: HomeKitBridgeState? = try withLock {
            try connection.query("""
                SELECT enabled, name, setupCode, setupID, privateKeySeed, publicKey,
                       configNumber, stateNumber, port, isPaired, deviceID, failedAttempts,
                       liveProfileVersion
                FROM homekit_bridge WHERE id = 1
                """) { row in
                HomeKitBridgeState(
                    enabled: row.bool(0),
                    name: row.string(1),
                    setupCode: row.string(2),
                    setupID: row.string(3),
                    deviceID: row.string(10),
                    privateKeySeed: row.string(4),
                    publicKey: row.string(5),
                    configNumber: row.int(6),
                    stateNumber: row.int(7),
                    port: row.int(8),
                    isPaired: row.bool(9),
                    failedAuthAttempts: row.int(11),
                    liveProfileVersion: row.int(12)
                )
            }.first
        }
        if let existing { return existing }
        let identity = HomeKitBridgeState.makeIdentity()
        try saveHomeKitBridge(identity)
        return identity
    }

    public func saveHomeKitBridge(_ bridge: HomeKitBridgeState) throws {
        try withLock {
            try connection.run("""
                INSERT INTO homekit_bridge (id, enabled, name, setupCode, setupID, privateKeySeed, publicKey,
                                           configNumber, stateNumber, port, isPaired, deviceID, failedAttempts,
                                           liveProfileVersion)
                VALUES (1, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    enabled = excluded.enabled, name = excluded.name, setupCode = excluded.setupCode,
                    setupID = excluded.setupID, privateKeySeed = excluded.privateKeySeed,
                    publicKey = excluded.publicKey, configNumber = excluded.configNumber,
                    stateNumber = excluded.stateNumber, port = excluded.port, isPaired = excluded.isPaired,
                    deviceID = excluded.deviceID, failedAttempts = excluded.failedAttempts,
                    liveProfileVersion = excluded.liveProfileVersion
                """, [
                    .int(bridge.enabled ? 1 : 0),
                    .text(bridge.name),
                    .text(bridge.setupCode),
                    .text(bridge.setupID),
                    .text(bridge.privateKeySeed),
                    .text(bridge.publicKey),
                    .int(bridge.configNumber),
                    .int(bridge.stateNumber),
                    .int(bridge.port),
                    .int(bridge.isPaired ? 1 : 0),
                    .text(bridge.deviceID),
                    .int(bridge.failedAuthAttempts),
                    .int(bridge.liveProfileVersion),
                ])
        }
    }

    public func homeKitPairings() throws -> [HomeKitPairingRecord] {
        try withLock {
            try connection.query("""
                SELECT id, publicKey, permissions, addedAt FROM homekit_pairing ORDER BY addedAt
                """) { row in
                HomeKitPairingRecord(
                    id: row.string(0),
                    publicKey: row.string(1),
                    permissions: row.int(2),
                    addedAt: Date(timeIntervalSince1970: row.double(3))
                )
            }
        }
    }

    public func saveHomeKitPairing(_ pairing: HomeKitPairingRecord) throws {
        try withLock {
            try connection.run("""
                INSERT INTO homekit_pairing (id, publicKey, permissions, addedAt)
                VALUES (?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    publicKey = excluded.publicKey, permissions = excluded.permissions,
                    addedAt = excluded.addedAt
                """, [
                    .text(pairing.id),
                    .text(pairing.publicKey),
                    .int(pairing.permissions),
                    .double(pairing.addedAt.timeIntervalSince1970),
                ])
        }
    }

    public func deleteHomeKitPairing(id: String) throws {
        try withLock {
            try connection.run("DELETE FROM homekit_pairing WHERE id = ?", [.text(id)])
        }
    }

    public func deleteAllHomeKitPairings() throws {
        try withLock {
            try connection.execute("DELETE FROM homekit_pairing")
        }
    }

    // MARK: - HomeKit Secure Video per-camera state

    public func homeKitCameraRecordingStates() throws -> [String: HKSVCameraRecordingState] {
        try withLock {
            let rows = try connection.query("""
                SELECT cameraID, selectedConfiguration, recordingActive, recordingAudioActive,
                       homeKitCameraActive, eventSnapshotsActive, periodicSnapshotsActive
                FROM homekit_camera_recording
                """) { row in
                let selectedData = row.optionalString(1).flatMap { Data(base64Encoded: $0) }
                return (
                    row.string(0),
                    HKSVCameraRecordingState(
                        selectedConfigurationData: selectedData,
                        recordingActive: row.bool(2),
                        recordingAudioActive: row.bool(3),
                        homeKitCameraActive: row.bool(4),
                        eventSnapshotsActive: row.bool(5),
                        periodicSnapshotsActive: row.bool(6)
                    )
                )
            }
            return Dictionary(uniqueKeysWithValues: rows)
        }
    }

    public func saveHomeKitCameraRecordingState(_ state: HKSVCameraRecordingState, cameraID: String) throws {
        try withLock {
            try connection.run("""
                INSERT INTO homekit_camera_recording (cameraID, selectedConfiguration, recordingActive,
                                                      recordingAudioActive, homeKitCameraActive, eventSnapshotsActive,
                                                      periodicSnapshotsActive)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(cameraID) DO UPDATE SET
                    selectedConfiguration = excluded.selectedConfiguration,
                    recordingActive = excluded.recordingActive,
                    recordingAudioActive = excluded.recordingAudioActive,
                    homeKitCameraActive = excluded.homeKitCameraActive,
                    eventSnapshotsActive = excluded.eventSnapshotsActive,
                    periodicSnapshotsActive = excluded.periodicSnapshotsActive
                """, [
                    .text(cameraID),
                    state.selectedConfigurationData.map { .text($0.base64EncodedString()) } ?? .null,
                    .int(state.recordingActive ? 1 : 0),
                    .int(state.recordingAudioActive ? 1 : 0),
                    .int(state.homeKitCameraActive ? 1 : 0),
                    .int(state.eventSnapshotsActive ? 1 : 0),
                    .int(state.periodicSnapshotsActive ? 1 : 0),
                ])
        }
    }

    public func deleteHomeKitCameraRecordingState(cameraID: String) throws {
        try withLock {
            try connection.run("DELETE FROM homekit_camera_recording WHERE cameraID = ?", [.text(cameraID)])
        }
    }

    public func deleteAllHomeKitCameraRecordingStates() throws {
        try withLock {
            try connection.execute("DELETE FROM homekit_camera_recording")
        }
    }

    public func saveSettings(_ settings: AppSettings) throws {
        try withLock {
            try connection.run("""
                INSERT INTO app_settings (id, confidence, classConfidences, minObjectSize, detectionFPS, enabledObjects, recordingRetentionDays, storageLimitGB, appearance, recordingSegmentMinutes, motionSensitivity, backupEnabled, backupInterval, backupRetentionCount, recordingsDirectoryPath)
                VALUES (1, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    confidence = excluded.confidence, classConfidences = excluded.classConfidences,
                    minObjectSize = excluded.minObjectSize,
                    detectionFPS = excluded.detectionFPS, enabledObjects = excluded.enabledObjects,
                    recordingRetentionDays = excluded.recordingRetentionDays,
                    storageLimitGB = excluded.storageLimitGB,
                    appearance = excluded.appearance,
                    recordingSegmentMinutes = excluded.recordingSegmentMinutes,
                    motionSensitivity = excluded.motionSensitivity,
                    backupEnabled = excluded.backupEnabled,
                    backupInterval = excluded.backupInterval,
                    backupRetentionCount = excluded.backupRetentionCount,
                    recordingsDirectoryPath = excluded.recordingsDirectoryPath
                """, [
                    .double(settings.confidence),
                    .text(try encode(settings.classConfidences)),
                    .double(settings.minObjectSize),
                    .int(settings.detectionFPS),
                    .text(try encode(settings.enabledObjects)),
                    .int(settings.recordingRetentionDays),
                    .int(settings.storageLimitGB),
                    .text(settings.appearance.rawValue),
                    .int(settings.recordingSegmentMinutes),
                    .text(settings.motionSensitivity.rawValue),
                    .int(settings.backupEnabled ? 1 : 0),
                    .text(settings.backupInterval.rawValue),
                    .int(max(1, settings.backupRetentionCount)),
                    settings.recordingsDirectoryPath.map { .text($0) } ?? .null,
                ])
        }
    }

    // MARK: - Backup

    /// Writes a consistent copy of the database to `destination` (a `*.swiftnvrbackup` file)
    /// and stamps it with a manifest table so restores can be validated. Covers cameras
    /// (including RTSP credentials), events, regions, settings and HomeKit identity/pairings;
    /// recordings and snapshots on disk are not included. Throws for in-memory databases.
    public func backup(to destination: URL, appVersion: String) throws {
        guard let sourcePath = filePath else {
            throw BackupError.unsupportedDatabase
        }
        guard URL(fileURLWithPath: sourcePath).standardizedFileURL.path != destination.standardizedFileURL.path else {
            throw BackupError.destinationIsSource
        }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: destination.path + suffix)
        }
        let createdAt = Date()
        let manifest: BackupManifest = try withLock {
            let cameraCount = try connection.query("SELECT COUNT(*) FROM camera") { $0.int(0) }.first ?? 0
            let eventCount = try connection.query("SELECT COUNT(*) FROM event") { $0.int(0) }.first ?? 0
            try connection.backup(toPath: destination.path)
            return BackupManifest(
                createdAt: createdAt,
                appVersion: appVersion,
                cameraCount: cameraCount,
                eventCount: eventCount
            )
        }
        // Stamp the copy (not the live database) with the manifest.
        let stamp = try SQLiteConnection(path: destination.path)
        try stamp.execute("""
            CREATE TABLE IF NOT EXISTS swiftnvr_backup_manifest (
                id INTEGER PRIMARY KEY,
                formatVersion INTEGER NOT NULL,
                createdAt REAL NOT NULL,
                appVersion TEXT NOT NULL,
                cameraCount INTEGER NOT NULL,
                eventCount INTEGER NOT NULL
            )
            """)
        try stamp.run(
            "INSERT OR REPLACE INTO swiftnvr_backup_manifest (id, formatVersion, createdAt, appVersion, cameraCount, eventCount) VALUES (1, ?, ?, ?, ?, ?)",
            [
                .int(BackupManifest.currentFormatVersion),
                .double(manifest.createdAt.timeIntervalSince1970),
                .text(manifest.appVersion),
                .int(manifest.cameraCount),
                .int(manifest.eventCount),
            ]
        )
        // The copy inherited WAL mode from the live database, so the stamp
        // above would otherwise sit in a -wal sidecar: the backup would be
        // three files, and copying only the .swiftnvrbackup file elsewhere
        // would fail validation. Fold the WAL into the main file and switch
        // the copy to rollback-journal mode so the backup is one
        // self-contained file.
        try stamp.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        try stamp.execute("PRAGMA journal_mode = DELETE")
        for suffix in ["-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: destination.path + suffix)
        }
    }
}
