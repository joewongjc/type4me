import SQLite3
import XCTest
@testable import Type4Me

/// Dictations finished while the daily backup or another app uses history.db used
/// to be dropped without a trace.
final class HistoryWriteDuringBackupTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("t4m-backup-writes-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testRecordsInsertedWhileBackupsRunAreAllSaved() async throws {
        let backups = root.appendingPathComponent("backups", isDirectory: true)
        try await insertWhile { source, round in
            // A second apart, because the name of a snapshot has no more than that.
            let now = Date(timeIntervalSince1970: 1_700_000_000 + Double(round))
            try DataBackupManager.snapshot(now: now, from: source, root: backups)
            DataBackupManager.prune(keeping: 1, root: backups)
        }
    }

    /// The release and the Dev app share history.db, and each backs it up and
    /// writes to it on its own schedule.
    func testRecordsInsertedWhileAnotherAppUsesTheDatabaseAreAllSaved() async throws {
        let copy = root.appendingPathComponent("copy.db").path
        try await insertWhile { source, round in
            try? FileManager.default.removeItem(atPath: copy)
            let path = source.appendingPathComponent("history.db").path
            try Self.sqlite3(["-readonly", path, ".timeout 5000", "VACUUM INTO '\(copy)';"])
            try Self.sqlite3([path, ".timeout 5000", """
            INSERT INTO recognition_history (id, created_at, raw_text, final_text, status)
            VALUES ('fill-other-\(round)', '2026-01-01T00:00:00Z', '', '', 'completed');
            """])
        }
    }

    /// Inserts records for as long as `other` is run in the background.
    /// `TYPE4ME_BACKUP_ROUNDS` runs it more often, to look for a rare failure.
    private func insertWhile(_ other: @escaping @Sendable (URL, Int) throws -> Void) async throws {
        let rounds = ProcessInfo.processInfo.environment["TYPE4ME_BACKUP_ROUNDS"].flatMap(Int.init) ?? 20
        let source = root.appendingPathComponent("data", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let path = source.appendingPathComponent("history.db").path

        let store = HistoryStore(path: path)
        await store.insert(record(id: "first"))
        try fill(path)

        let progress = Progress()
        let background = Task.detached(priority: .utility) {
            defer { progress.finish() }
            for round in 0..<rounds {
                progress.started()
                defer { progress.ended() }
                try other(source, round)
            }
        }

        var written: Set<String> = ["first"]
        var slowest: Duration = .zero
        var overlapping = 0
        while !progress.isFinished {
            let id = UUID().uuidString
            let overlapped = progress.isRunning
            let started = ContinuousClock.now
            await store.insert(record(id: id))
            slowest = max(slowest, ContinuousClock.now - started)
            written.insert(id)
            if overlapped { overlapping += 1 }
            try await Task.sleep(for: .milliseconds(2))
        }
        try await background.value

        // A write that outlasted the wait is saved by a retry. Many times the
        // longest retry interval, for a busy Mac.
        let deadline = ContinuousClock.now + HistorySavePolicy().longestRetry * 12
        while await !store.unsavedWrites.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        let missing = written.subtracting(try savedIDs(path))
        print("rounds=\(rounds) inserts=\(written.count) overlapping=\(overlapping) lost=\(missing.count) slowest=\(slowest)")
        XCTAssertGreaterThan(overlapping, 0, "No insert overlapped the other access")
        XCTAssertEqual(missing.count, 0, "Lost \(missing.count) of \(written.count) records")
    }

    // MARK: - Helpers

    private func record(id: String) -> HistoryRecord {
        HistoryRecord(
            id: id, createdAt: Date(), durationSeconds: 1, rawText: "备份时说的话", processingMode: nil,
            processedText: nil, finalText: "备份时说的话", status: "completed", characterCount: 6, asrProvider: nil
        )
    }

    /// About 6 MB, the size of a history in daily use.
    private func fill(_ path: String) throws {
        try withDatabase(path) { db in
            XCTAssertEqual(sqlite3_exec(db, """
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 6000)
            INSERT INTO recognition_history (id, created_at, raw_text, final_text, status)
            SELECT 'fill-' || i, '2026-01-01T00:00:00Z', hex(randomblob(250)), hex(randomblob(250)), 'completed' FROM n;
            """, nil, nil, nil), SQLITE_OK)
        }
    }

    /// Read through another connection: what the store itself sees may not have
    /// been committed.
    private func savedIDs(_ path: String) throws -> Set<String> {
        try withDatabase(path) { db in
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            sqlite3_prepare_v2(db, "SELECT id FROM recognition_history WHERE id NOT LIKE 'fill-%';", -1, &statement, nil)
            var ids: Set<String> = []
            while sqlite3_step(statement) == SQLITE_ROW { ids.insert(String(cString: sqlite3_column_text(statement, 0))) }
            return ids
        }
    }

    private static func sqlite3(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    private func withDatabase<T>(_ path: String, _ body: (OpaquePointer?) throws -> T) throws -> T {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        sqlite3_busy_timeout(db, 5000)
        return try body(db)
    }

    private final class Progress: @unchecked Sendable {
        private let lock = NSLock()
        private var running = false
        private var finished = false

        var isRunning: Bool { lock.withLock { running } }
        var isFinished: Bool { lock.withLock { finished } }
        func started() { lock.withLock { running = true } }
        func ended() { lock.withLock { running = false } }
        func finish() { lock.withLock { finished = true } }
    }
}
