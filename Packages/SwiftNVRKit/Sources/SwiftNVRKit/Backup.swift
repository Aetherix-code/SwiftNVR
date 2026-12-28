import Foundation

/// Metadata stamped into every `*.swiftnvrbackup` file, stored in a
/// `swiftnvr_backup_manifest` table inside the backup database itself.
public struct BackupManifest: Codable, Sendable, Equatable {
    public static let currentFormatVersion = 1

    public var formatVersion: Int
    public var createdAt: Date
    public var appVersion: String
    public var cameraCount: Int
    public var eventCount: Int

    public init(createdAt: Date = Date(), appVersion: String, cameraCount: Int, eventCount: Int) {
        self.formatVersion = Self.currentFormatVersion
        self.createdAt = createdAt
        self.appVersion = appVersion
        self.cameraCount = cameraCount
        self.eventCount = eventCount
    }
}

public enum BackupError: LocalizedError, Sendable {
    case unsupportedDatabase
    case destinationIsSource
    case notASwiftNVRBackup
    case unsupportedVersion(Int)

    public var errorDescription: String? {
        switch self {
        case .unsupportedDatabase:
            return "This database cannot be backed up (in-memory database)."
        case .destinationIsSource:
            return "Choose a different location than the live database."
        case .notASwiftNVRBackup:
            return "That file is not a SwiftNVR backup."
        case .unsupportedVersion(let version):
            return "This backup uses format version \(version), which this SwiftNVR cannot restore."
        }
    }
}

/// A validated automatic backup found in the backups directory.
public struct BackupInfo: Identifiable, Sendable, Equatable {
    public var url: URL
    public var manifest: BackupManifest
    public var fileSize: Int64
    public var modifiedAt: Date

    public var id: String { url.path }
}

/// Discovery, validation and retention for `*.swiftnvrbackup` files.
public enum BackupStore {
    public static let fileExtension = "swiftnvrbackup"

    /// Reads and validates the manifest of a backup file. Throws `BackupError` for
    /// non-backup files and newer formats.
    public static func inspect(_ url: URL) throws -> BackupManifest {
        guard url.pathExtension == fileExtension else {
            throw BackupError.notASwiftNVRBackup
        }
        guard let header = try? Data(contentsOf: url, options: [.mappedIfSafe]),
              header.count >= 16,
              String(decoding: header.prefix(15), as: UTF8.self) == "SQLite format 3",
              header[15] == 0 else {
            throw BackupError.notASwiftNVRBackup
        }
        let connection: SQLiteConnection
        do {
            connection = try SQLiteConnection(path: url.path, readOnly: true)
        } catch {
            throw BackupError.notASwiftNVRBackup
        }
        let rows: [BackupManifest]
        do {
            rows = try connection.query("""
            SELECT formatVersion, createdAt, appVersion, cameraCount, eventCount
            FROM swiftnvr_backup_manifest WHERE id = 1
            """) { row in
            var manifest = BackupManifest(
                createdAt: Date(timeIntervalSince1970: row.double(1)),
                appVersion: row.string(2),
                cameraCount: row.int(3),
                eventCount: row.int(4)
            )
            manifest.formatVersion = row.int(0)
            return manifest
            }
        } catch {
            throw BackupError.notASwiftNVRBackup
        }
        guard let manifest = rows.first else {
            throw BackupError.notASwiftNVRBackup
        }
        guard manifest.formatVersion <= BackupManifest.currentFormatVersion else {
            throw BackupError.unsupportedVersion(manifest.formatVersion)
        }
        return manifest
    }

    /// Valid backups in `directory`, newest first. Unreadable or foreign files are skipped.
    public static func list(in directory: URL) -> [BackupInfo] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        ) else { return [] }
        var infos: [BackupInfo] = []
        for file in files where file.pathExtension == fileExtension {
            guard let manifest = try? inspect(file),
                  let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else {
                continue
            }
            infos.append(BackupInfo(
                url: file,
                manifest: manifest,
                fileSize: Int64(values.fileSize ?? 0),
                modifiedAt: values.contentModificationDate ?? manifest.createdAt
            ))
        }
        return infos.sorted { $0.modifiedAt > $1.modifiedAt }
    }

    /// Deletes the oldest backups in `directory` until at most `keep` remain.
    /// Returns the number of files deleted.
    @discardableResult
    public static func prune(in directory: URL, keep: Int) -> Int {
        let infos = list(in: directory)
        guard infos.count > max(1, keep) else { return 0 }
        var deleted = 0
        for info in infos.dropFirst(max(1, keep)) {
            if (try? FileManager.default.removeItem(at: info.url)) != nil {
                deleted += 1
            }
        }
        return deleted
    }

    /// Timestamped filename for an automatic backup, e.g.
    /// `swiftnvr-backup-20261228-105400.swiftnvrbackup`.
    public static func automaticFilename(at date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "swiftnvr-backup-\(formatter.string(from: date)).\(fileExtension)"
    }
}
