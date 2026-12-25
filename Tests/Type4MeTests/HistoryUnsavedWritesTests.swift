import SQLite3
import Type4MeReviseCore
import XCTest
@testable import Type4Me

/// Another connection keeps the database locked for longer than the store waits.
final class HistoryUnsavedWritesTests: XCTestCase {

    private var path: String!
    private var store: HistoryStore!
    private var reader: OpaquePointer?

    private let policy = HistorySavePolicy(
        lockWait: .milliseconds(50), firstRetry: .milliseconds(20),
        longestRetry: .milliseconds(50), warnAfter: .milliseconds(200)
    )

    override func setUp() async throws {
        path = FileManager.default.temporaryDirectory
            .appendingPathComponent("t4m-unsaved-\(UUID().uuidString).db").path
        store = HistoryStore(path: path, savePolicy: policy)
        await store.insert(record(id: "first"))
    }

    override func tearDown() async throws {
        unlock()
        store = nil
        try? FileManager.default.removeItem(atPath: path)
    }

    func testRecordIsKeptAndSavedOnceTheLockIsGone() async throws {
        lock()
        await store.insert(record(id: "second"))
        let waiting = await store.unsavedWrites.map(\.label)
        XCTAssertEqual(waiting, ["record"])
        XCTAssertEqual(try savedIDs(), ["first"])

        unlock()
        try await waitUntilSaved()
        XCTAssertEqual(try savedIDs(), ["first", "second"])
    }

    /// With writes already waiting, the next dictation is not held up again.
    func testLaterWritesQueueWithoutWaitingAndKeepTheirOrder() async throws {
        lock()
        await store.insert(record(id: "second"))
        await store.insertRevision(revision(of: "second"))
        await store.insertLLMUsage(usage())
        let waiting = await store.unsavedWrites.map(\.label)
        XCTAssertEqual(waiting, ["record", "revision", "LLM usage"])

        unlock()
        try await waitUntilSaved()
        let revisions = await store.fetchRevisions(sourceRecordID: "second")
        XCTAssertEqual(revisions.map(\.afterText), ["改过"])
        let report = await store.getLLMUsageReport()
        XCTAssertEqual(report.summary.totalRequests, 1)
    }

    func testRevisionOfAMissingRecordIsNotRetried() async {
        let saved = await store.insertRevision(revision(of: "nobody"))
        let waiting = await store.unsavedWrites.count
        XCTAssertFalse(saved)
        XCTAssertEqual(waiting, 0)
    }

    func testWarnsOnceWhileTheLockLasts() async throws {
        let warned = expectation(forNotification: .historyStoreSaveDelayed, object: nil)
        warned.assertForOverFulfill = true
        lock()
        await store.insert(record(id: "second"))
        await store.insert(record(id: "third"))
        await fulfillment(of: [warned], timeout: 10)
        // Several more retries.
        try await Task.sleep(for: .milliseconds(400))

        unlock()
        try await waitUntilSaved()
        let stillWarned = await store.hasWarnedAboutUnsavedWrites
        XCTAssertFalse(stillWarned)
        XCTAssertEqual(try savedIDs(), ["first", "second", "third"])
    }

    /// The commit used to fail and leave the transaction open. Everything saved
    /// later was visible in the app and gone after a restart.
    func testBackfillThatCannotCommitDoesNotSwallowLaterRecords() async throws {
        let old = HistoryRecord(
            id: "old", createdAt: Date(), durationSeconds: 1, rawText: "旧", processingMode: nil,
            processedText: nil, finalText: "旧", status: "completed", characterCount: nil, asrProvider: nil,
            intelliSenseTraceJSON: #"{"appName":"Lark"}"#
        )
        await store.insert(old)
        lock()
        await store.migrateCharacterCounts()
        await store.backfillTargetAppsFromTraces(resolveBundleId: { _ in "com.example.lark" })
        unlock()

        await store.insert(record(id: "later"))
        try await waitUntilSaved()
        XCTAssertEqual(try savedIDs(), ["first", "old", "later"])
        await store.migrateCharacterCounts()
        let count = await store.fetchAll().first { $0.id == "old" }?.characterCount
        XCTAssertEqual(count, 1)
    }

    func testWarningFollowsTheAppLanguage() {
        let saved = UserDefaults.standard.string(forKey: "tf_language")
        defer { UserDefaults.standard.set(saved, forKey: "tf_language") }
        UserDefaults.standard.set("zh", forKey: "tf_language")
        XCTAssertTrue(HistoryStore.saveDelayedMessage.contains("历史"))
        UserDefaults.standard.set("en", forKey: "tf_language")
        XCTAssertTrue(HistoryStore.saveDelayedMessage.contains("History"))
    }

    // MARK: - Helpers

    /// Reads without finishing, which is what a backup or the Dev app does.
    private func lock() {
        XCTAssertEqual(sqlite3_open(path, &reader), SQLITE_OK)
        sqlite3_busy_timeout(reader, 5000)
        XCTAssertEqual(sqlite3_exec(reader, "BEGIN; SELECT COUNT(*) FROM recognition_history;", nil, nil, nil), SQLITE_OK)
    }

    private func unlock() {
        sqlite3_close(reader)
        reader = nil
    }

    private func waitUntilSaved() async throws {
        for _ in 0..<200 {
            if await store.unsavedWrites.isEmpty { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Still waiting to be saved")
    }

    private func savedIDs() throws -> Set<String> {
        var db: OpaquePointer?
        var statement: OpaquePointer?
        defer {
            sqlite3_finalize(statement)
            sqlite3_close(db)
        }
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        sqlite3_busy_timeout(db, 5000)
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT id FROM recognition_history;", -1, &statement, nil), SQLITE_OK)
        var ids: Set<String> = []
        while sqlite3_step(statement) == SQLITE_ROW { ids.insert(String(cString: sqlite3_column_text(statement, 0))) }
        return ids
    }

    private func record(id: String) -> HistoryRecord {
        HistoryRecord(
            id: id, createdAt: Date(), durationSeconds: 1, rawText: "原文", processingMode: nil,
            processedText: nil, finalText: "原文", status: "completed", characterCount: 2, asrProvider: nil
        )
    }

    private func revision(of id: String) -> RecognitionRevisionRecord {
        RecognitionRevisionRecord(
            sourceRecordID: id, instructionText: "改", beforeText: "原文", afterText: "改过",
            intent: .rewrite, scopeKind: .whole
        )
    }

    private func usage() -> LLMUsageRecord {
        LLMUsageRecord(
            featureSource: .dictationPolish, provider: "p", model: "m", promptTokens: 1, completionTokens: 1,
            totalTokens: 2, durationSeconds: 1, costUSD: 1, status: "success", isEstimated: false, modeName: nil
        )
    }
}
