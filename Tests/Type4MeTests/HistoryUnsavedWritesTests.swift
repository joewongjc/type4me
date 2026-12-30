import AppKit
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
        lockWait: .milliseconds(50), shortWait: .milliseconds(20), firstRetry: .milliseconds(20),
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

    /// A cancelled recording is saved with its first words, and completed later.
    func testRecordIsCompletedAlthoughItIsStillWaitingItself() async throws {
        lock()
        await store.insert(record(id: "second"))
        await store.replace(record(id: "second", text: "完整的原文"))
        await store.replace(record(id: "first", text: "第一条的完整原文"))
        let waiting = await store.unsavedWrites.map(\.label)
        XCTAssertEqual(waiting, ["record", "record update", "record update"])

        unlock()
        try await waitUntilSaved()
        let texts = await store.fetchAll().reduce(into: [:]) { $0[$1.id] = $1.finalText }
        XCTAssertEqual(texts, ["first": "第一条的完整原文", "second": "完整的原文"])
    }

    /// The user can mark a record, or revise it by voice, before it is completed.
    func testCompletingARecordKeepsWhatBelongsToIt() async throws {
        await store.setRecordQualityScore(recordID: "first", score: -1)
        await store.insertRevision(revision(of: "first"))
        await store.replace(record(id: "first", text: "完整的原文"))
        lock()
        await store.insert(record(id: "second"))
        await store.replace(record(id: "first", text: "更完整的原文"))
        unlock()
        try await waitUntilSaved()

        let text = await store.fetchAll().first { $0.id == "first" }?.finalText
        XCTAssertEqual(text, "更完整的原文")
        let scores = await store.fetchQualityScores()
        XCTAssertEqual(scores, ["first": -1])
        let revisions = await store.fetchRevisions(sourceRecordID: "first")
        XCTAssertEqual(revisions.count, 1)
    }

    func testDeletedRecordIsNotBroughtBack() async throws {
        await store.delete(id: "first")
        await store.replace(record(id: "first", text: "完整的原文"))
        lock()
        await store.replace(record(id: "first", text: "完整的原文"))
        await store.insert(record(id: "second"))
        unlock()
        try await waitUntilSaved()
        XCTAssertEqual(try savedIDs(), ["second"])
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

        let recovered = expectation(forNotification: .historyStoreSaveRecovered, object: nil)
        recovered.assertForOverFulfill = true
        unlock()
        await fulfillment(of: [recovered], timeout: 10)
        try await waitUntilSaved()
        let stillWarned = await store.hasWarnedAboutUnsavedWrites
        XCTAssertFalse(stillWarned)
        XCTAssertEqual(try savedIDs(), ["first", "second", "third"])
    }

    /// Nobody was told that something was wrong, so there is nothing to take back.
    func testSavingBeforeTheWarningIsNotAnnounced() async throws {
        let recovered = expectation(forNotification: .historyStoreSaveRecovered, object: nil)
        recovered.isInverted = true
        lock()
        await store.insert(record(id: "second"))
        unlock()
        try await waitUntilSaved()
        await fulfillment(of: [recovered], timeout: 0.3)
    }

    // MARK: - Writes that can never be saved

    /// SQLite stores NaN as NULL, which the cost column does not accept.
    func testAWriteTheTableRefusesDoesNotHoldUpLaterOnes() async throws {
        await store.insertLLMUsage(usage(cost: .nan))
        await store.insert(record(id: "second"))
        let waiting = await store.unsavedWrites.count
        XCTAssertEqual(waiting, 0)
        XCTAssertEqual(try savedIDs(), ["first", "second"])
    }

    func testAWaitingWriteTheTableRefusesIsDroppedAndTheRestIsSaved() async throws {
        lock()
        await store.insert(record(id: "second"))
        await store.insertLLMUsage(usage(cost: .nan))
        await store.insert(record(id: "third"))
        let waiting = await store.unsavedWrites.count
        XCTAssertEqual(waiting, 3)

        unlock()
        try await waitUntilSaved()
        XCTAssertEqual(try savedIDs(), ["first", "second", "third"])
        let report = await store.getLLMUsageReport()
        XCTAssertEqual(report.summary.totalRequests, 0)
    }

    func testOnlyTroubleWithTheDatabaseIsWorthRetrying() {
        for code in [SQLITE_BUSY, SQLITE_LOCKED, SQLITE_FULL, SQLITE_IOERR, SQLITE_IOERR | (15 << 8), SQLITE_BUSY | (1 << 8)] {
            XCTAssertTrue(HistoryStore.isWorthRetrying(code), "\(code)")
        }
        for code in [SQLITE_OK, SQLITE_ERROR, SQLITE_CONSTRAINT, SQLITE_CONSTRAINT | (5 << 8), SQLITE_TOOBIG, SQLITE_MISMATCH, SQLITE_RANGE] {
            XCTAssertFalse(HistoryStore.isWorthRetrying(code), "\(code)")
        }
    }

    // MARK: - Launch

    /// Every statement of the setup used to wait for the lock, on the main
    /// thread. The columns this build adds must still arrive in the same run.
    func testLaunchingBehindALockIsQuickAndTheSetupIsFinishedLater() async throws {
        let oldPath = path + ".old"
        defer { try? FileManager.default.removeItem(atPath: oldPath) }
        var other: OpaquePointer?
        defer { sqlite3_close(other) }
        sqlite3_open(oldPath, &other)
        XCTAssertEqual(sqlite3_exec(other, """
        CREATE TABLE recognition_history (
            id TEXT PRIMARY KEY, created_at TEXT NOT NULL, duration_seconds REAL, raw_text TEXT NOT NULL,
            processing_mode TEXT, processed_text TEXT, final_text TEXT NOT NULL, status TEXT NOT NULL);
        INSERT INTO recognition_history (id, created_at, raw_text, final_text, status)
        VALUES ('old', '2026-01-01T00:00:00Z', '', '', 'completed');
        """, nil, nil, nil), SQLITE_OK)

        // Nobody else can even read. Then: others can read, but not write.
        for lock in ["BEGIN EXCLUSIVE;", "BEGIN; SELECT COUNT(*) FROM recognition_history;"] {
            XCTAssertEqual(sqlite3_exec(other, lock, nil, nil, nil), SQLITE_OK)
            let started = ContinuousClock.now
            let launched = HistoryStore(path: oldPath)
            let elapsed = ContinuousClock.now - started
            // Waits 0.25 seconds. It was more than 20.
            XCTAssertLessThan(elapsed, .seconds(2), lock)
            let prepared = await launched.isPrepared
            XCTAssertFalse(prepared, lock)

            await launched.insert(record(id: lock))
            let waiting = await launched.unsavedWrites.count
            XCTAssertEqual(waiting, 1)
            XCTAssertEqual(sqlite3_exec(other, "ROLLBACK;", nil, nil, nil), SQLITE_OK)

            // For the second lock, the first one has left nothing to add.
            try await waitUntilSaved(launched)
            let isPrepared = await launched.isPrepared
            XCTAssertTrue(isPrepared)
            let saved = await launched.fetchAll().first { $0.id == lock }
            XCTAssertEqual(saved?.characterCount, 2)
            let enforcesForeignKeys = try await launched.withSyncDatabase { db in
                var statement: OpaquePointer?
                defer { sqlite3_finalize(statement) }
                sqlite3_prepare_v2(db, "PRAGMA foreign_keys;", -1, &statement, nil)
                sqlite3_step(statement)
                return sqlite3_column_int(statement, 0) == 1
            }
            XCTAssertTrue(enforcesForeignKeys)
        }
    }

    // MARK: - Reading

    /// Opening the history page behind a lock used to refuse the next dictation,
    /// because its record waited for every read.
    func testReadsBehindALockDoNotHoldUpADictation() async throws {
        let store = HistoryStore(path: path)
        await store.insert(record(id: "second"))
        var other: OpaquePointer?
        defer { sqlite3_close(other) }
        sqlite3_open(path, &other)
        sqlite3_busy_timeout(other, 5000)
        XCTAssertEqual(sqlite3_exec(other, "BEGIN EXCLUSIVE;", nil, nil, nil), SQLITE_OK)
        await store.insert(record(id: "third"))

        let reads = (0..<20).map { _ in Task { _ = await store.getStatistics() } }
        try await Task.sleep(for: .milliseconds(10))
        let started = ContinuousClock.now
        await store.insert(record(id: "fourth"))
        // 20 seconds when each read waited as long as a save.
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(3))
        for read in reads { await read.value }
    }

    // MARK: - Quitting

    func testQuittingSavesWhatIsWaiting() async throws {
        let store = HistoryStore(path: path, savePolicy: HistorySavePolicy(
            lockWait: .milliseconds(50), firstRetry: .seconds(600), longestRetry: .seconds(600)))
        lock()
        await store.insert(record(id: "second"))
        unlock()
        XCTAssertEqual(try savedIDs(), ["first"])
        store.saveBeforeQuitting(limit: .seconds(10))
        XCTAssertEqual(try savedIDs(), ["first", "second"])
        XCTAssertFalse(store.holdsUpdate)
    }

    func testQuittingDoesNotWaitForALockThatStays() async throws {
        let store = HistoryStore(path: path, savePolicy: HistorySavePolicy(
            lockWait: .milliseconds(50), shortWait: .seconds(4), firstRetry: .seconds(600)))
        lock()
        await store.insert(record(id: "second"))
        let started = ContinuousClock.now
        store.saveBeforeQuitting(limit: .milliseconds(200))
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
        XCTAssertEqual(try savedIDs(), ["first"])
    }

    /// A lock that never goes away must not keep the app from being updated.
    func testUnsavedWritesHoldAnUpdateForALimitedTime() async throws {
        var policy = policy
        policy.holdsUpdateFor = .seconds(1)
        let store = HistoryStore(path: path, savePolicy: policy)
        XCTAssertFalse(store.holdsUpdate)
        lock()
        await store.insert(record(id: "second"))
        XCTAssertTrue(store.holdsUpdate)
        // A later write does not start the time again.
        try await Task.sleep(for: .milliseconds(700))
        await store.insert(record(id: "third"))
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(store.holdsUpdate)
        let waiting = await store.unsavedWrites.count
        XCTAssertEqual(waiting, 2)
    }

    // MARK: -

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

    /// The floating bar shows one line and cuts off what does not fit.
    @MainActor
    func testNoticesFollowTheAppLanguageAndFitTheFloatingBar() {
        let saved = UserDefaults.standard.string(forKey: "tf_language")
        defer { UserDefaults.standard.set(saved, forKey: "tf_language") }
        for (language, word) in [("zh", "历史"), ("en", "History")] {
            UserDefaults.standard.set(language, forKey: "tf_language")
            for message in [HistoryStore.saveDelayedMessage, HistoryStore.saveRecoveredMessage] {
                XCTAssertTrue(message.contains(word), message)
                // Text, icon and padding, as in FloatingBarView.
                XCTAssertLessThanOrEqual(width(message, 14) + 66 + 26, TF.barWidth, message)
                XCTAssertLessThanOrEqual(width(message, 12) + 20 + 24, TF.compactStatusMaxWidth, message)
            }
        }
    }

    private func width(_ text: String, _ size: CGFloat) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: .medium)]).width)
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

    private func waitUntilSaved(_ other: HistoryStore? = nil) async throws {
        let store: HistoryStore = other ?? self.store
        for _ in 0..<600 {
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

    private func record(id: String, text: String = "原文") -> HistoryRecord {
        HistoryRecord(
            id: id, createdAt: Date(), durationSeconds: 1, rawText: text, processingMode: nil,
            processedText: nil, finalText: text, status: "completed", characterCount: text.count, asrProvider: nil
        )
    }

    private func revision(of id: String) -> RecognitionRevisionRecord {
        RecognitionRevisionRecord(
            sourceRecordID: id, instructionText: "改", beforeText: "原文", afterText: "改过",
            intent: .rewrite, scopeKind: .whole
        )
    }

    private func usage(cost: Double = 1) -> LLMUsageRecord {
        LLMUsageRecord(
            featureSource: .dictationPolish, provider: "p", model: "m", promptTokens: 1, completionTokens: 1,
            totalTokens: 2, durationSeconds: 1, costUSD: cost, status: "success", isEstimated: false, modeName: nil
        )
    }
}
