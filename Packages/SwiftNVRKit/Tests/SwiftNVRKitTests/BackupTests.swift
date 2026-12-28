import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("Backup & restore")
struct BackupTests {
    private func makeTempDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftNVRKitBackupTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @Test("backup captures cameras, events and settings and restores them")
    func backupRoundTrip() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourcePath = directory.appendingPathComponent("live.sqlite").path
        let source = try AppDatabase(path: sourcePath)
        try source.saveCamera(Camera(
            id: "cam-1", name: "Front Porch", model: "Reolink", host: "192.168.1.50",
            codec: "H.264", resolution: "", isDetecting: true, sortOrder: 0,
            rtspURL: "rtsp://user:pass@192.168.1.50/Preview_01_main"
        ))
        try source.saveEvent(DetectionEvent(
            id: "evt-1", title: "Person at Front Porch", objectClass: .person, confidence: 0.94,
            cameraID: "cam-1", cameraName: "Front Porch", boxes: [],
            startedAt: Date(timeIntervalSince1970: 1_800_000_000), duration: 12.5,
            zone: "Porch", reviewed: false, summary: "Person detected on Front Porch."
        ))
        var settings = try source.settings()
        settings.confidence = 0.72
        settings.backupEnabled = true
        settings.backupInterval = .weekly
        settings.backupRetentionCount = 3
        try source.saveSettings(settings)

        let backupURL = directory.appendingPathComponent("manual.swiftnvrbackup")
        try source.backup(to: backupURL, appVersion: "0.1.0")

        let manifest = try BackupStore.inspect(backupURL)
        #expect(manifest.formatVersion == BackupManifest.currentFormatVersion)
        #expect(manifest.appVersion == "0.1.0")
        #expect(manifest.cameraCount == 1)
        #expect(manifest.eventCount == 1)

        let restored = try AppDatabase(path: backupURL.path)
        #expect(try restored.fetchCameras().map(\.name) == ["Front Porch"])
        #expect(try restored.fetchCameras().first?.rtspURL == "rtsp://user:pass@192.168.1.50/Preview_01_main")
        #expect(try restored.fetchEvents().map(\.id) == ["evt-1"])
        let restoredSettings = try restored.settings()
        #expect(restoredSettings.confidence == 0.72)
        #expect(restoredSettings.backupEnabled)
        #expect(restoredSettings.backupInterval == .weekly)
        #expect(restoredSettings.backupRetentionCount == 3)
    }

    @Test("backup is a single self-contained file that validates on its own")
    func backupIsSingleSelfContainedFile() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try AppDatabase(path: directory.appendingPathComponent("live.sqlite").path)
        try source.saveCamera(Camera(
            id: "cam-1", name: "Front Porch", model: "Reolink", host: "192.168.1.50",
            codec: "H.264", resolution: "", isDetecting: true, sortOrder: 0,
            rtspURL: "rtsp://user:pass@192.168.1.50/Preview_01_main"
        ))

        let backupURL = directory.appendingPathComponent("single.swiftnvrbackup")
        try source.backup(to: backupURL, appVersion: "1.0.0-beta.1")

        // No -wal/-shm sidecars may remain next to the backup.
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(names.filter { $0.hasPrefix("single.swiftnvrbackup") } == ["single.swiftnvrbackup"])

        // Copying only the main file elsewhere (as a user moving it to
        // another machine would) must still validate and restore.
        let isolated = directory.appendingPathComponent("isolated", isDirectory: true)
        try FileManager.default.createDirectory(at: isolated, withIntermediateDirectories: true)
        let moved = isolated.appendingPathComponent("single.swiftnvrbackup")
        try FileManager.default.copyItem(at: backupURL, to: moved)
        let manifest = try BackupStore.inspect(moved)
        #expect(manifest.cameraCount == 1)
        #expect(manifest.appVersion == "1.0.0-beta.1")
    }

    @Test("inspect rejects non-backup files and plain databases")
    func inspectRejectsNonBackups() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let textFile = directory.appendingPathComponent("notes.swiftnvrbackup")
        try "not a database".write(to: textFile, atomically: true, encoding: .utf8)
        #expect(throws: BackupError.self) { try BackupStore.inspect(textFile) }

        let plain = try AppDatabase(path: directory.appendingPathComponent("plain.sqlite").path)
        _ = plain
        let plainAsBackup = directory.appendingPathComponent("plain.swiftnvrbackup")
        try FileManager.default.copyItem(
            at: directory.appendingPathComponent("plain.sqlite"),
            to: plainAsBackup
        )
        #expect(throws: BackupError.self) { try BackupStore.inspect(plainAsBackup) }
        #expect(throws: BackupError.self) {
            try BackupStore.inspect(directory.appendingPathComponent("wrong-extension.sqlite"))
        }
    }

    @Test("in-memory databases cannot be backed up")
    func inMemoryBackupThrows() throws {
        let db = try AppDatabase(inMemory: true)
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(throws: BackupError.self) {
            try db.backup(to: directory.appendingPathComponent("x.swiftnvrbackup"), appVersion: "0.1.0")
        }
    }

    @Test("prune keeps only the newest backups")
    func pruneKeepsNewest() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = try AppDatabase(path: directory.appendingPathComponent("live.sqlite").path)
        for index in 0..<4 {
            let url = directory.appendingPathComponent("backup-\(index).swiftnvrbackup")
            try db.backup(to: url, appVersion: "0.1.0")
            // Space the modification dates out so ordering is deterministic.
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: 1_800_000_000 + Double(index) * 60)],
                ofItemAtPath: url.path
            )
        }
        #expect(BackupStore.list(in: directory).count == 4)
        #expect(BackupStore.prune(in: directory, keep: 2) == 2)
        let remaining = BackupStore.list(in: directory)
        #expect(remaining.map { $0.url.lastPathComponent } == ["backup-3.swiftnvrbackup", "backup-2.swiftnvrbackup"])
        #expect(BackupStore.prune(in: directory, keep: 2) == 0)
    }

    @Test("automatic backup filenames are timestamped and ordered")
    func automaticFilename() {
        let name = BackupStore.automaticFilename(at: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(name.hasPrefix("swiftnvr-backup-"))
        #expect(name.hasSuffix(".\(BackupStore.fileExtension)"))
    }

    @Test("v20 migration adds backup preferences with defaults")
    func v20Migration() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("legacy.sqlite").path
        do {
            let connection = try SQLiteConnection(path: path)
            try connection.execute("CREATE TABLE schema_migrations (version TEXT PRIMARY KEY, applied_at REAL NOT NULL)")
            for version in ["v3", "v4", "v5", "v6", "v7", "v8", "v9", "v10", "v11", "v12", "v13", "v14", "v15", "v16", "v17", "v18", "v19"] {
                try connection.run(
                    "INSERT INTO schema_migrations (version, applied_at) VALUES (?, ?)",
                    [.text(version), .double(0)]
                )
            }
            try connection.execute("""
                CREATE TABLE app_settings (
                    id INTEGER PRIMARY KEY, confidence REAL NOT NULL, minObjectSize REAL NOT NULL,
                    detectionFPS INTEGER NOT NULL, enabledObjects TEXT NOT NULL,
                    recordingRetentionDays INTEGER NOT NULL DEFAULT 30,
                    storageLimitGB INTEGER NOT NULL DEFAULT 50,
                    appearance TEXT NOT NULL DEFAULT 'system',
                    recordingSegmentMinutes INTEGER NOT NULL DEFAULT 5,
                    motionSensitivity TEXT NOT NULL DEFAULT 'low'
                );
                INSERT INTO app_settings VALUES (1, 0.55, 0.3, 5, '["person","animal"]', 30, 50, 'system', 5, 'low');
                """)
        }
        let db = try AppDatabase(path: path)
        let settings = try db.settings()
        #expect(!settings.backupEnabled)
        #expect(settings.backupInterval == .daily)
        #expect(settings.backupRetentionCount == 7)

        var updated = settings
        updated.backupEnabled = true
        updated.backupInterval = .weekly
        updated.backupRetentionCount = 14
        try db.saveSettings(updated)
        let reloaded = try AppDatabase(path: path).settings()
        #expect(reloaded.backupEnabled)
        #expect(reloaded.backupInterval == .weekly)
        #expect(reloaded.backupRetentionCount == 14)
    }
}
