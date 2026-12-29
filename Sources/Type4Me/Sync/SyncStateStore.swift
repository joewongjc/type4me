import Foundation
import SQLite3

/// What this Mac knows about every synced record: the content it last saw
/// locally and the stamp that content carries. Local changes are found by
/// comparing the live data against this, so the stores themselves do not have to
/// report each edit.
///
/// Losing this file is harmless: the next sync rebuilds it from the folder.
/// Not thread-safe; owned by `SyncEngine`.
final class SyncStateStore {
    enum Status: Int {
        case live = 0
        case deleted = 1
        /// The record was accepted from another Mac, but what this Mac stored
        /// differs from it (an older version dropped a field, or a provider is
        /// not available here). It must not be re-published under that stamp.
        case diverged = 2
    }

    struct Entry: Equatable {
        var hash: String
        var stamp: SyncStamp
        var status: Status
        var exported: Bool
    }

    private var db: OpaquePointer?

    init(url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        guard sqlite3_open(url.path, &db) == SQLITE_OK else {
            sqlite3_close(db)
            db = nil
            throw SyncError.stateUnavailable
        }
        // An engine that was just stopped may still be finishing its last step.
        sqlite3_busy_timeout(db, 5000)
        try execute("""
        CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS files (name TEXT PRIMARY KEY);
        CREATE TABLE IF NOT EXISTS records (
            collection TEXT NOT NULL,
            id TEXT NOT NULL,
            hash TEXT NOT NULL,
            stamp TEXT NOT NULL,
            status INTEGER NOT NULL,
            exported INTEGER NOT NULL,
            PRIMARY KEY (collection, id)
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS idx_records_unexported ON records(collection) WHERE exported = 0;
        """)
    }

    deinit { sqlite3_close(db) }

    static func removeFiles(at url: URL) {
        for suffix in ["", "-journal", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: url.path + suffix)
        }
    }

    // MARK: - Meta

    func meta(_ key: String) -> String? {
        (try? query("SELECT value FROM meta WHERE key = ?;", [key]) { Self.text($0, 0) })?.first
    }

    func setMeta(_ key: String, _ value: String?) throws {
        if let value {
            try run("INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?);", [key, value])
        } else {
            try run("DELETE FROM meta WHERE key = ?;", [key])
        }
    }

    // MARK: - Records

    func records(in collection: String) throws -> [String: Entry] {
        var result: [String: Entry] = [:]
        let rows = try query(
            "SELECT id, hash, stamp, status, exported FROM records WHERE collection = ?;", [collection]
        ) { statement -> (String, Entry)? in
            guard let stamp = SyncStamp(encoded: Self.text(statement, 2)),
                  let status = Status(rawValue: Int(sqlite3_column_int(statement, 3)))
            else { return nil }
            return (Self.text(statement, 0), Entry(
                hash: Self.text(statement, 1),
                stamp: stamp,
                status: status,
                exported: sqlite3_column_int(statement, 4) != 0
            ))
        }
        for case let (id, entry)? in rows { result[id] = entry }
        return result
    }

    func set(_ entry: Entry, id: String, in collection: String) throws {
        try run(
            """
            INSERT OR REPLACE INTO records (collection, id, hash, stamp, status, exported)
            VALUES (?, ?, ?, ?, \(entry.status.rawValue), \(entry.exported ? 1 : 0));
            """,
            [collection, id, entry.hash, entry.stamp.encoded]
        )
    }

    func remove(id: String, in collection: String) throws {
        try run("DELETE FROM records WHERE collection = ? AND id = ?;", [collection, id])
    }

    func collectionsWithUnexportedRecords() throws -> Set<String> {
        Set(try query("SELECT DISTINCT collection FROM records WHERE exported = 0;", []) { Self.text($0, 0) })
    }

    // MARK: - Files already read

    func processedFiles() throws -> Set<String> {
        Set(try query("SELECT name FROM files;", []) { Self.text($0, 0) })
    }

    func markProcessed(_ names: some Sequence<String>) throws {
        for name in names { try run("INSERT OR IGNORE INTO files (name) VALUES (?);", [name]) }
    }

    func forgetFiles(_ names: some Sequence<String>) throws {
        for name in names { try run("DELETE FROM files WHERE name = ?;", [name]) }
    }

    /// Makes the next sync read the whole folder again.
    func forgetAllFiles() throws { try execute("DELETE FROM files;") }

    // MARK: - SQLite

    func transaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE;")
        do {
            try body()
            try execute("COMMIT;")
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw SyncError.stateUnavailable }
    }

    private func run(_ sql: String, _ values: [String]) throws {
        _ = try query(sql, values) { _ in () }
    }

    private func query<T>(_ sql: String, _ values: [String], _ read: (OpaquePointer) -> T) throws -> [T] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw SyncError.stateUnavailable
        }
        defer { sqlite3_finalize(statement) }
        for (index, value) in values.enumerated() {
            SyncSQLite.bind(statement, Int32(index + 1), value)
        }
        var result: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: result.append(read(statement))
            case SQLITE_DONE: return result
            default: throw SyncError.stateUnavailable
            }
        }
    }

    private static func text(_ statement: OpaquePointer, _ index: Int32) -> String {
        sqlite3_column_text(statement, index).map { String(cString: $0) } ?? ""
    }
}
