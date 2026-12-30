import Foundation
import SQLite3

/// Minimal Swift wrapper around the system SQLite library (libsqlite3 ships with macOS).
/// Only what SwiftNVR needs: execute, parameterized statements and transactions.
enum SQLiteError: Error, LocalizedError {
    case open(String)
    case prepare(String)
    case step(String)

    var errorDescription: String? {
        switch self {
        case .open(let message): "SQLite open failed: \(message)"
        case .prepare(let message): "SQLite prepare failed: \(message)"
        case .step(let message): "SQLite step failed: \(message)"
        }
    }
}

enum SQLiteValue {
    case text(String)
    case int(Int)
    case double(Double)
    case blob(Data)
    case null
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

final class SQLiteConnection {
    private var handle: OpaquePointer?

    init(path: String, readOnly: Bool = false) throws {
        let flags: Int32 = readOnly
            ? (SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX)
            : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX)
        if sqlite3_open_v2(path, &handle, flags, nil) != SQLITE_OK {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close(handle)
            handle = nil
            throw SQLiteError.open(message)
        }
        sqlite3_busy_timeout(handle, 3000)
    }

    deinit {
        sqlite3_close(handle)
    }

    private var lastError: String {
        guard let handle else { return "database is closed" }
        return String(cString: sqlite3_errmsg(handle))
    }

    func execute(_ sql: String) throws {
        var errorPointer: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(handle, sql, nil, nil, &errorPointer) != SQLITE_OK {
            let message = errorPointer.map { String(cString: $0) } ?? lastError
            sqlite3_free(errorPointer)
            throw SQLiteError.step(message)
        }
    }

    func run(_ sql: String, _ values: [SQLiteValue] = []) throws {
        let statement = try prepare(sql, values)
        defer { sqlite3_finalize(statement) }
        let result = sqlite3_step(statement)
        guard result == SQLITE_DONE || result == SQLITE_ROW else {
            throw SQLiteError.step("\(lastError) — \(sql)")
        }
    }

    func query<T>(_ sql: String, _ values: [SQLiteValue] = [], map: (SQLiteRow) throws -> T) throws -> [T] {
        let statement = try prepare(sql, values)
        defer { sqlite3_finalize(statement) }
        var results: [T] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_ROW {
                results.append(try map(SQLiteRow(statement: statement)))
            } else if result == SQLITE_DONE {
                break
            } else {
                throw SQLiteError.step("\(lastError) — \(sql)")
            }
        }
        return results
    }

    /// Writes a consistent online copy of this database to `destinationPath` via the SQLite
    /// backup API, safe to run while other connections hold the source open (including WAL).
    func backup(toPath destinationPath: String) throws {
        var destinationHandle: OpaquePointer?
        let destFlags: Int32 = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(destinationPath, &destinationHandle, destFlags, nil) == SQLITE_OK,
              let destinationHandle else {
            let message = destinationHandle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            if destinationHandle != nil { sqlite3_close(destinationHandle) }
            throw SQLiteError.open("Backup destination open failed: \(message)")
        }
        defer { sqlite3_close(destinationHandle) }
        guard let backup = sqlite3_backup_init(destinationHandle, "main", handle, "main") else {
            throw SQLiteError.step(String(cString: sqlite3_errmsg(handle)))
        }
        defer { sqlite3_backup_finish(backup) }
        while true {
            let result = sqlite3_backup_step(backup, 10_000)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_OK || result == SQLITE_BUSY || result == SQLITE_LOCKED else {
                throw SQLiteError.step(String(cString: sqlite3_errmsg(handle)))
            }
        }
    }

    func transaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try body()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func prepare(_ sql: String, _ values: [SQLiteValue]) throws -> OpaquePointer? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteError.prepare("\(lastError) — \(sql)")
        }
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            switch value {
            case .text(let string):
                sqlite3_bind_text(statement, position, string, -1, sqliteTransient)
            case .int(let int):
                sqlite3_bind_int64(statement, position, Int64(int))
            case .double(let double):
                sqlite3_bind_double(statement, position, double)
            case .blob(let data):
                sqlite3_bind_blob(statement, position, [UInt8](data), Int32(data.count), sqliteTransient)
            case .null:
                sqlite3_bind_null(statement, position)
            }
        }
        return statement
    }
}

struct SQLiteRow {
    let statement: OpaquePointer?

    func string(_ index: Int32) -> String {
        guard let cString = sqlite3_column_text(statement, index) else { return "" }
        return String(cString: cString)
    }

    func int(_ index: Int32) -> Int {
        Int(sqlite3_column_int64(statement, index))
    }

    func double(_ index: Int32) -> Double {
        sqlite3_column_double(statement, index)
    }

    func bool(_ index: Int32) -> Bool {
        int(index) != 0
    }

    func optionalDouble(_ index: Int32) -> Double? {
        sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : double(index)
    }

    func optionalInt(_ index: Int32) -> Int? {
        sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : int(index)
    }

    func optionalString(_ index: Int32) -> String? {
        sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : string(index)
    }

    func blob(_ index: Int32) -> Data {
        guard let bytes = sqlite3_column_blob(statement, index) else { return Data() }
        let count = Int(sqlite3_column_bytes(statement, index))
        return Data(bytes: bytes, count: count)
    }

    func optionalBlob(_ index: Int32) -> Data? {
        sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : blob(index)
    }
}
