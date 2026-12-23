import CryptoKit
import XCTest
@testable import Type4Me

/// Several Macs syncing through one folder. Each has its own database, settings
/// files and preferences in a temporary directory; nothing here touches the
/// user's data, the Keychain or iCloud.
final class SyncEngineTests: XCTestCase {
    private var root: URL!
    private var folder: SyncFolder!
    private var vault: SyncVault!
    private let secretKey = SymmetricKey(size: .bits256)
    private var time: TestClock!
    private var suites: [String] = []

    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Date(timeIntervalSince1970: 1_800_000_000)
        var now: Date { lock.withLock { value } }
        func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
    }

    private final class CredentialBox: @unchecked Sendable {
        var values: [String: KeychainService.SyncedCredential] = [:]
        var isLocked = false
    }

    private struct Mac {
        let name: String
        let directory: URL
        let history: HistoryStore
        let ask: AskAnythingStore
        let defaults: UserDefaults
        let credentials: CredentialBox
        let engine: SyncEngine
        let sources: [any SyncSource]

        @discardableResult
        func sync(full: Bool = true, changed: Set<String> = []) async throws -> SyncEngine.Report {
            for case let source as SyncDatabaseSource in sources { try await source.installTracking() }
            return try await engine.sync(full: full, changed: changed)
        }

        func write(_ object: Any, to file: String) throws {
            let url = directory.appendingPathComponent(file)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try JSONSerialization.data(withJSONObject: object).write(to: url)
        }

        func words() throws -> [String] {
            let data = try Data(contentsOf: directory.appendingPathComponent("hotwords.json"))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String])
        }

        func texts() async -> [String] { await history.fetchAll().map(\.finalText).sorted() }
    }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("sync-\(UUID().uuidString)")
        folder = SyncFolder(root: root.appendingPathComponent("iCloud/Type4Me Sync"))
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("iCloud"), withIntermediateDirectories: true
        )
        vault = SyncVault()
        try folder.createVault(vault)
        time = TestClock()
    }

    override func tearDown() {
        for suite in suites { UserDefaults.standard.removePersistentDomain(forName: suite) }
        try? FileManager.default.removeItem(at: root)
    }

    private func makeMac(
        _ name: String, role: SyncEngine.Role? = .creator, compactionThreshold: Int = 60,
        appVersion: String = "1", keepingData: Mac? = nil, credentials: Bool = true, hasSecretKey: Bool = true,
        newPreferences: Set<String> = [], runsV342: Bool = false
    ) throws -> Mac {
        let directory = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "sync-tests-\(name)-\(root.lastPathComponent)"
        suites.append(suite)
        let defaults = keepingData?.defaults ?? UserDefaults(suiteName: suite)!
        let history = keepingData?.history ?? HistoryStore(path: directory.appendingPathComponent("history.db").path)
        let ask = keepingData?.ask ?? AskAnythingStore(path: directory.appendingPathComponent("ask.db").path)
        let box = keepingData?.credentials ?? CredentialBox()
        var modes = SyncListFileSource.modes(directory.appendingPathComponent("modes.json"))
        if runsV342 { modes.represent = { $0 } }
        var sources: [any SyncSource] = [
            SyncDatabaseSource(schema: .history, host: history),
            SyncDatabaseSource(schema: .llmUsage, host: history),
            SyncDatabaseSource(schema: .askAnything, host: ask),
            modes,
            SyncListFileSource(
                collection: "hotword", fileURL: directory.appendingPathComponent("hotwords.json"), idField: nil
            ),
            SyncDocumentSource(
                directory: directory, fileNames: ["revise-settings.json"], subfolder: "app-snippets",
                excluded: ["app-snippets/registry.json"]
            ),
            SyncPreferencesSource(
                defaults: defaults,
                keys: newPreferences.union(["tf_startSound", "tf_language", "tf_selectedASRProvider", "tf_pasteLastResultHotkey"]),
                accepts: { key, value in !(key == "tf_selectedASRProvider" && value as? String == "unavailable") }
            ),
        ]
        if credentials {
            sources.append(SyncCredentialsSource(
                read: {
                    if box.isLocked { throw KeychainError.readFailed(-25308) }
                    return .init(byStorageKey: box.values, isFileMissing: false)
                },
                write: { value, key in
                    box.values[key] = value.plain.isEmpty && value.secure.isEmpty ? nil : value
                }
            ))
        }
        let clock = time!
        let engine = try SyncEngine(
            folder: folder, vaultID: vault.vaultID, secretKey: hasSecretKey ? secretKey : nil, device: "dev-\(name)",
            deviceName: name, appVersion: appVersion, stateURL: directory.appendingPathComponent("state.db"),
            sources: sources, role: role, compactionThreshold: compactionThreshold, now: { clock.now }
        )
        return Mac(
            name: name, directory: directory, history: history, ask: ask, defaults: defaults,
            credentials: box, engine: engine, sources: sources
        )
    }

    private func record(_ text: String, id: String = UUID().uuidString) -> HistoryRecord {
        HistoryRecord(
            id: id, createdAt: Date(timeIntervalSince1970: 1_790_000_000), durationSeconds: 1.5,
            rawText: text, processingMode: nil, processedText: nil, finalText: text, status: "completed",
            characterCount: text.count, asrProvider: "soniox"
        )
    }

    // MARK: - History

    func testHistoryFromBothMacsIsMergedWithoutDuplicates() async throws {
        let a = try makeMac("a"), b = try makeMac("b", role: .adoptsVaultSettings)
        await a.history.insert(record("from a"))
        await a.history.insert(record("shared", id: "same"))
        await b.history.insert(record("from b"))
        await b.history.insert(record("shared", id: "same"))

        try await a.sync(); time.advance(1)
        try await b.sync(); time.advance(1)
        try await a.sync()

        let expected = ["from a", "from b", "shared"]
        let onA = await a.texts(), onB = await b.texts()
        XCTAssertEqual(onA, expected)
        XCTAssertEqual(onB, expected)
    }

    func testIncrementalSyncCarriesNewDictationsEditsAndFeedback() async throws {
        let a = try makeMac("a"), b = try makeMac("b", role: .adoptsVaultSettings)
        try await a.sync(); try await b.sync()

        await a.history.insert(record("hello", id: "r1"))
        try await a.sync(full: false, changed: ["history"]); time.advance(1)
        try await b.sync(full: false)
        var onB = await b.texts()
        XCTAssertEqual(onB, ["hello"])

        // Feedback given on the other Mac, plus a Voice Revise result.
        await b.history.setRecordQualityScore(recordID: "r1", score: -1)
        await b.history.insertRevision(RecognitionRevisionRecord(
            id: "rev1", sourceRecordID: "r1", sequence: 0, createdAt: Date(timeIntervalSince1970: 1_790_000_100),
            instructionText: "shorter", beforeText: "hello", afterText: "hi", intent: .rewrite,
            scopeKind: .whole, status: "applied"
        ))
        try await b.sync(full: false, changed: ["history"]); time.advance(1)
        try await a.sync(full: false)
        let scores = await a.history.fetchQualityScores()
        let revisions = await a.history.fetchRevisions(sourceRecordID: "r1")
        XCTAssertEqual(scores["r1"], -1)
        XCTAssertEqual(revisions.map(\.afterText), ["hi"])
        onB = await b.texts()
        XCTAssertEqual(onB, ["hello"])
    }

    func testDecimalsArriveExactly() async throws {
        let a = try makeMac("a"), b = try makeMac("b", role: .adoptsVaultSettings)
        let values = [0.00022494792938232422, 0.012819051742553711, 0.00011834172, 0.1 + 0.2, 3]
        for (index, value) in values.enumerated() {
            await a.history.insert(HistoryRecord(
                id: "r\(index)", createdAt: Date(timeIntervalSince1970: 1_790_000_000), durationSeconds: value,
                rawText: "", processingMode: nil, processedText: nil, finalText: "", status: "completed",
                characterCount: 0, asrProvider: nil
            ))
        }
        try await a.sync(); time.advance(1)
        try await b.sync()
        let received = await b.history.fetchAll().sorted { $0.id < $1.id }.map(\.durationSeconds)
        XCTAssertEqual(received, values)
    }

    func testDeletingHistoryDeletesItEverywhereAndItStaysDeleted() async throws {
        let a = try makeMac("a"), b = try makeMac("b", role: .adoptsVaultSettings)
        for index in 0..<5 { await a.history.insert(record("text \(index)", id: "r\(index)")) }
        try await a.sync(); time.advance(1)
        try await b.sync(); time.advance(1)

        await b.history.deleteAll()
        try await b.sync(full: false, changed: ["history"]); time.advance(1)
        try await a.sync(full: false); time.advance(1)
        try await b.sync()
        try await a.sync()
        let onA = await a.texts(), onB = await b.texts()
        XCTAssertEqual(onA, [])
        XCTAssertEqual(onB, [])
    }

    /// The case that would hurt most: a Mac whose database was lost must get its
    /// history back, not delete it from the others.
    func testLostDatabaseIsRestoredInsteadOfErasingOtherMacs() async throws {
        let a = try makeMac("a"), b = try makeMac("b", role: .adoptsVaultSettings)
        for index in 0..<5 { await a.history.insert(record("text \(index)", id: "r\(index)")) }
        try await a.sync(); time.advance(1)
        try await b.sync(); time.advance(1)

        try await b.history.withSyncDatabase { db in
            try SyncSQLite.execute(db, "DROP TRIGGER t4m_sync_recognition_history_delete;")
            try SyncSQLite.execute(db, "DELETE FROM recognition_history;")
        }
        try await b.sync(); time.advance(1)
        try await a.sync()
        let onA = await a.texts()
        XCTAssertEqual(onA.count, 5)
        try await b.sync()
        let onB = await b.texts()
        XCTAssertEqual(onB.count, 5)
    }

    func testRecordsFromANewerVersionKeepTheirExtraColumns() async throws {
        let a = try makeMac("a"), b = try makeMac("b", role: .adoptsVaultSettings)
        try await a.history.withSyncDatabase { db in
            try SyncSQLite.execute(db, "ALTER TABLE recognition_history ADD COLUMN future TEXT;")
        }
        await a.history.insert(record("hello", id: "r1"))
        try await a.history.withSyncDatabase { db in
            try SyncSQLite.execute(db, "UPDATE recognition_history SET future = 'kept' WHERE id = 'r1';")
        }
        try await a.sync(); time.advance(1)
        let received = try await b.sync()
        XCTAssertEqual(received.exported, 0, "dropping an unknown column is not a local edit")
        await b.history.setRecordQualityScore(recordID: "r1", score: -1)
        try await b.sync(); time.advance(1)
        try await a.sync()
        let future = try await a.history.withSyncDatabase { db in
            try SyncSQLite.rows(db, "SELECT future FROM recognition_history;").first?["future"] as? String
        }
        let scores = await a.history.fetchQualityScores()
        XCTAssertEqual(future, "kept")
        XCTAssertEqual(scores["r1"], -1)
    }

    func testOneUnusableRecordDoesNotBlockTheRest() async throws {
        let a = try makeMac("a"), b = try makeMac("b", role: .adoptsVaultSettings)
        try await b.history.withSyncDatabase { db in
            try SyncSQLite.execute(db, """
            CREATE TRIGGER reject BEFORE INSERT ON recognition_history WHEN NEW.id = 'bad'
            BEGIN SELECT RAISE(ABORT, 'no'); END;
            """)
        }
        await a.history.insert(record("bad", id: "bad"))
        await a.history.insert(record("good", id: "good"))
        try await a.sync(); time.advance(1)
        let report = try await b.sync()
        XCTAssertEqual(report.failedCollections, [])
        let onB = await b.texts()
        XCTAssertEqual(onB, ["good"])
        // And its absence here is not passed on as a deletion.
        time.advance(1)
        try await b.sync(); try await a.sync()
        let onA = await a.texts()
        XCTAssertEqual(onA, ["bad", "good"])
    }

    func testAskAnythingSessionWaitsUntilItsAnswerIsFinished() async throws {
        let a = try makeMac("a"), b = try makeMac("b", role: .adoptsVaultSettings)
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        let session = AskAnythingSession(
            id: UUID(), title: "Question", usesCustomTitle: false, sourceText: "", createdAt: date,
            updatedAt: date, status: .answering
        )
        let turn = AskAnythingTurn(
            id: UUID(), sessionID: session.id, ordinal: 1, question: "Why?", answer: "", status: .streaming,
            errorMessage: nil, createdAt: date, updatedAt: date, completedAt: nil
        )
        try await a.ask.createConversation(session: session, firstTurn: turn)
        try await a.sync(); time.advance(1)
        try await b.sync()
        var received = try await b.ask.fetchConversation(id: session.id)
        XCTAssertNil(received)

        try await a.ask.updateTurnAnswer(
            id: turn.id, answer: "Because.", status: .completed, errorMessage: nil, updatedAt: date
        )
        try await a.sync(full: false, changed: ["ask"]); time.advance(1)
        try await b.sync(full: false)
        received = try await b.ask.fetchConversation(id: session.id)
        XCTAssertEqual(received?.turns.map(\.answer), ["Because."])
    }

    // MARK: - Settings

    func testHotwordsAddedOnBothMacsAreBothKept() async throws {
        let a = try makeMac("a"), b = try makeMac("b", role: .adoptsVaultSettings)
        try a.write(["Claude", "Codex"], to: "hotwords.json")
        try await a.sync(); time.advance(1)
        try await b.sync(); time.advance(1)

        try a.write(["Claude", "Codex", "from a"], to: "hotwords.json")
        try b.write(["from b", "Claude"], to: "hotwords.json")
        try await a.sync(); time.advance(1)
        try await b.sync(); time.advance(1)
        try await a.sync(); time.advance(1)
        try await b.sync()
        XCTAssertEqual(Set(try a.words()), ["Claude", "from a", "from b"])
        XCTAssertEqual(try a.words(), try b.words())
    }

    func testClearingAListClearsItEverywhere() async throws {
        let a = try makeMac("a"), b = try makeMac("b", role: .adoptsVaultSettings)
        try a.write(["1", "2", "3", "4"], to: "hotwords.json")
        try await a.sync(); time.advance(1)
        try await b.sync(); time.advance(1)
        try b.write([String](), to: "hotwords.json")
        try await b.sync(); time.advance(1)
        try await a.sync()
        XCTAssertEqual(try a.words(), [])
    }

    func testMissingListFileIsRestored() async throws {
        let a = try makeMac("a"), b = try makeMac("b", role: .adoptsVaultSettings)
        try a.write(["1", "2"], to: "hotwords.json")
        try await a.sync(); time.advance(1)
        try await b.sync(); time.advance(1)
        try FileManager.default.removeItem(at: b.directory.appendingPathComponent("hotwords.json"))
        let report = try await b.sync()
        // The controller polls for unread files, so these must not look damaged.
        let unread = try await b.engine.unreadFiles()
        XCTAssertFalse(unread.isEmpty)
        XCTAssertTrue(report.unreadableFiles.isEmpty)
        try await a.sync()
        try await b.sync(full: false)
        XCTAssertEqual(try a.words(), ["1", "2"])
        XCTAssertEqual(try b.words(), ["1", "2"])
    }

    func testJoiningTakesOverVaultSettingsIncludingOnesNeverChangedThere() async throws {
        let a = try makeMac("a")
        a.defaults.set("chime", forKey: "tf_startSound")
        try await a.sync(); time.advance(1)

        let b = try makeMac("b", role: .adoptsVaultSettings)
        b.defaults.set("keyboard", forKey: "tf_startSound")
        b.defaults.set("en", forKey: "tf_language")
        try await b.sync(); time.advance(1)
        try await a.sync()
        XCTAssertEqual(b.defaults.string(forKey: "tf_startSound"), "chime")
        XCTAssertNil(b.defaults.persistentDomain(forName: suites[1])?["tf_language"])
        XCTAssertEqual(a.defaults.string(forKey: "tf_startSound"), "chime")
    }

    func testJoiningCanBringThisMacsSettingsAlong() async throws {
        let a = try makeMac("a")
        a.defaults.set("chime", forKey: "tf_startSound")
        try await a.sync(); time.advance(1)
        let b = try makeMac("b", role: .keepsOwnSettings)
        b.defaults.set("keyboard", forKey: "tf_startSound")
        try await b.sync(); time.advance(1)
        try await a.sync()
        XCTAssertEqual(a.defaults.string(forKey: "tf_startSound"), "keyboard")
        XCTAssertEqual(b.defaults.string(forKey: "tf_startSound"), "keyboard")
    }

    func testLaterEditWinsEvenWhenThisMacsClockIsBehind() async throws {
        let a = try makeMac("a"), b = try makeMac("b", role: .adoptsVaultSettings)
        time.advance(3600)
        a.defaults.set("chime", forKey: "tf_startSound")
        try await a.sync()
        time.advance(-7200)
        try await b.sync()
        XCTAssertEqual(b.defaults.string(forKey: "tf_startSound"), "chime")
        b.defaults.set("keyboard", forKey: "tf_startSound")
        try await b.sync(); try await a.sync()
        XCTAssertEqual(a.defaults.string(forKey: "tf_startSound"), "keyboard")
    }

    func testProviderThatCannotRunHereIsNotAppliedAndNotSentBack() async throws {
        let a = try makeMac("a"), b = try makeMac("b", role: .adoptsVaultSettings)
        b.defaults.set("soniox", forKey: "tf_selectedASRProvider")
        a.defaults.set("unavailable", forKey: "tf_selectedASRProvider")
        for _ in 0..<2 {
            try await a.sync(); time.advance(1)
            try await b.sync(); time.advance(1)
        }
        XCTAssertEqual(a.defaults.string(forKey: "tf_selectedASRProvider"), "unavailable")
        XCTAssertEqual(b.defaults.string(forKey: "tf_selectedASRProvider"), "soniox")
    }

    func testShortcutUsedByTwoModesStaysWithTheFirst() async throws {
        func mode(_ id: String, key: Int) -> [String: Any] {
            ["id": id, "name": id, "hotkeyBindings": [["id": UUID().uuidString, "keyCode": key, "style": "hold"]]]
        }
        let a = try makeMac("a"), b = try makeMac("b", role: .adoptsVaultSettings)
        try a.write([mode("A", key: 49)], to: "modes.json")
        try b.write([mode("B", key: 49)], to: "modes.json")
        for _ in 0..<2 {
            try await a.sync(); time.advance(1)
            try await b.sync(); time.advance(1)
        }
        for mac in [a, b] {
            let data = try Data(contentsOf: mac.directory.appendingPathComponent("modes.json"))
            let modes = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
            XCTAssertEqual(modes.map { $0["id"] as? String }, ["A", "B"], mac.name)
            XCTAssertEqual(modes.map { ($0["hotkeyBindings"] as? [Any])?.count }, [1, 0], mac.name)
        }
    }

    func testDocumentNamesCannotLeaveTheDataFolder() {
        let source = SyncDocumentSource(
            directory: root, fileNames: ["a.json"], subfolder: "app-snippets",
            excluded: ["app-snippets/registry.json"]
        )
        XCTAssertTrue(source.isAllowed("a.json"))
        XCTAssertTrue(source.isAllowed("app-snippets/com.example.json"))
        for name in ["b.json", "../a.json", "app-snippets/../a.json", "app-snippets/../../x.json",
                     "/etc/x.json", "app-snippets/.hidden.json", "app-snippets/registry.json"] {
            XCTAssertFalse(source.isAllowed(name), name)
        }
    }

    // MARK: - Shortcuts when two Macs first meet

    private func mode(_ id: String, _ name: String, keys: [Int]) -> [String: Any] {
        ["id": id, "name": name, "hotkeyBindings": keys.map { ["keyCode": $0, "modifiers": 0, "id": "b\($0)"] }]
    }

    /// Mode name and the key codes bound to it, in list order.
    private func shortcuts(_ mac: Mac) throws -> [String] {
        let data = try Data(contentsOf: mac.directory.appendingPathComponent("modes.json"))
        let modes = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        return modes.map { mode in
            let keys = (mode["hotkeyBindings"] as? [[String: Any]] ?? []).compactMap { $0["keyCode"] as? Int }
            return "\(mode["name"] as? String ?? "?") \(keys)"
        }
    }

    func testJoiningKeepsShortcutsFromBothMacs() async throws {
        let a = try makeMac("a"), b = try makeMac("b", role: .adoptsVaultSettings)
        try a.write([mode("m1", "from a", keys: [1])], to: "modes.json")
        try b.write([mode("m1", "from b", keys: [2]), mode("m2", "only b", keys: [3])], to: "modes.json")
        a.defaults.removeObject(forKey: "tf_pasteLastResultHotkey")
        b.defaults.set(Data("paste".utf8), forKey: "tf_pasteLastResultHotkey")

        try await a.sync(); time.advance(1)
        try await b.sync(); time.advance(1)
        try await a.sync(); time.advance(1)
        try await b.sync()

        // The vault's version of the mode wins, with this Mac's key added.
        XCTAssertEqual(try shortcuts(a), ["from a [1, 2]", "only b [3]"])
        XCTAssertEqual(try shortcuts(b), try shortcuts(a))
        XCTAssertEqual(a.defaults.data(forKey: "tf_pasteLastResultHotkey"), Data("paste".utf8))
        XCTAssertEqual(b.defaults.data(forKey: "tf_pasteLastResultHotkey"), Data("paste".utf8))
    }

    /// iCloud may deliver the other Mac's files after this one has already synced.
    func testShortcutsStillMergeWhenTheOtherMacsDataArrivesLate() async throws {
        let a = try makeMac("a"), b = try makeMac("b", role: .keepsOwnSettings)
        try a.write([mode("m1", "from a", keys: [1])], to: "modes.json")
        try b.write([mode("m1", "from b", keys: [2])], to: "modes.json")

        try await b.sync(); time.advance(1)
        try await a.sync(); time.advance(1)
        try await b.sync(); time.advance(1)
        try await a.sync()

        XCTAssertEqual(try shortcuts(b), ["from b [2, 1]"])
        XCTAssertEqual(try shortcuts(a), try shortcuts(b))
    }

    func testAShortcutRemovedAfterJoiningStaysRemoved() async throws {
        let a = try makeMac("a"), b = try makeMac("b", role: .adoptsVaultSettings)
        try a.write([mode("m1", "one", keys: [1])], to: "modes.json")
        try b.write([mode("m1", "one", keys: [2]), mode("m2", "only b", keys: [3, 4])], to: "modes.json")
        try await a.sync(); time.advance(1)
        try await b.sync(); time.advance(1)
        try await a.sync(); time.advance(600)

        try a.write([mode("m1", "one", keys: [1]), mode("m2", "only b", keys: [3])], to: "modes.json")
        try await a.sync(); time.advance(1)
        try await b.sync(); time.advance(1)
        try await a.sync()

        XCTAssertEqual(try shortcuts(b), ["one [1]", "only b [3]"])
        XCTAssertEqual(try shortcuts(a), try shortcuts(b))
    }

    func testAKeyBoundOnBothMacsToDifferentModesGoesToTheFirstMode() async throws {
        let a = try makeMac("a"), b = try makeMac("b", role: .adoptsVaultSettings)
        try a.write([mode("m1", "one", keys: [1]), mode("m2", "two", keys: [])], to: "modes.json")
        try b.write([mode("m1", "one", keys: []), mode("m2", "two", keys: [1, 5])], to: "modes.json")
        try await a.sync(); time.advance(1)
        try await b.sync(); time.advance(1)
        try await a.sync(); time.advance(1)
        try await b.sync()

        XCTAssertEqual(try shortcuts(a), ["one [1]", "two [5]"])
        XCTAssertEqual(try shortcuts(b), try shortcuts(a))
    }

    // MARK: - Default prompt updates

    private static let oldDefault = ProcessingMode.formalWritingPromptTemplateV342
    private static let newDefault = ProcessingMode.formalWritingPromptTemplate

    /// Both modes files as v3.4.2 left them: Voice Polish was never edited. A is
    /// on the new release; B can still be on v3.4.2.
    private func makeMacsWithOldDefaultPrompt(bRunsV342: Bool = false) async throws -> (a: Mac, b: Mac) {
        let a = try makeMac("a"), b = try makeMac("b", role: .adoptsVaultSettings, runsV342: bRunsV342)
        for mac in [a, b] { try saveModesWithOldDefaultPrompt(on: mac) }
        try await settle(a, b)
        return (a, b)
    }

    private func saveModesWithOldDefaultPrompt(on mac: Mac) throws {
        var modes = ProcessingMode.defaults
        modes[try XCTUnwrap(modes.firstIndex { $0.id == ProcessingMode.formalWritingId })].prompt = Self.oldDefault
        try modeStorage(mac).save(modes)
    }

    private func modeStorage(_ mac: Mac) -> ModeStorage {
        mac.defaults.set(true, forKey: "tf_agentModeSeeded")
        mac.defaults.set(true, forKey: "tf_shortTextExemptionMigrated")
        return ModeStorage(
            fileURL: mac.directory.appendingPathComponent("modes.json"), userDefaults: mac.defaults
        )
    }

    /// What the settings page does: read every mode, change one, save them all.
    private func editMode(_ id: UUID, on mac: Mac, _ change: (inout ProcessingMode) -> Void) throws {
        let storage = modeStorage(mac)
        var modes = storage.load()
        change(&modes[try XCTUnwrap(modes.firstIndex { $0.id == id })])
        try storage.save(modes)
    }

    private func loadedMode(_ id: UUID, on mac: Mac) throws -> ProcessingMode {
        try XCTUnwrap(modeStorage(mac).load().first { $0.id == id })
    }

    private func storedPolishPrompt(_ mac: Mac) throws -> String? {
        let data = try Data(contentsOf: mac.directory.appendingPathComponent("modes.json"))
        let modes = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        return modes.first { $0["id"] as? String == ProcessingMode.formalWritingId.uuidString }?["prompt"] as? String
    }

    private func settle(_ a: Mac, _ b: Mac) async throws {
        for _ in 0..<2 {
            try await a.sync(); time.advance(1)
            try await b.sync(); time.advance(1)
        }
    }

    /// The prompt edited on one Mac has not arrived yet when the other one, already
    /// on the new default, saves something unrelated.
    func testMovingToTheNewDefaultPromptDoesNotUndoAnEditOnAnotherMac() async throws {
        let (a, b) = try await makeMacsWithOldDefaultPrompt()
        try editMode(ProcessingMode.formalWritingId, on: b) { $0.prompt = "mine: {text}" }
        try await b.sync(); time.advance(60)
        try editMode(ProcessingMode.directId, on: a) { $0.punctuationMode = .removeAll }
        try await a.sync(); time.advance(1)
        try await settle(b, a)

        for mac in [a, b] {
            XCTAssertEqual(try loadedMode(ProcessingMode.formalWritingId, on: mac).prompt, "mine: {text}", mac.name)
            XCTAssertEqual(try loadedMode(ProcessingMode.directId, on: mac).punctuationMode, .removeAll, mac.name)
        }
    }

    func testBothMacsMoveToTheNewDefaultPromptWhenNeitherEditedIt() async throws {
        let (a, b) = try await makeMacsWithOldDefaultPrompt()
        try editMode(ProcessingMode.directId, on: a) { $0.punctuationMode = .removeAll }
        try await settle(a, b)
        try editMode(ProcessingMode.formalWritingId, on: b) { $0.shortTextExemption = 7 }
        try await settle(b, a)

        for mac in [a, b] {
            let polish = try loadedMode(ProcessingMode.formalWritingId, on: mac)
            XCTAssertEqual(polish.prompt, Self.newDefault, mac.name)
            XCTAssertEqual(polish.shortTextExemption, 7, mac.name)
            // The QR code for the iPhone leaves an unedited prompt out.
            XCTAssertNil(MobileConfigExporter.transferMode(for: polish)?.prompt, mac.name)
        }
    }

    /// The usual update: v3.4.2 has already synced, and the new release goes on with
    /// its sync state and files.
    func testUpdatingAMacInPlaceDoesNotSendTheNewDefaultPrompt() async throws {
        let before = try makeMac("a", appVersion: "3.4.2", runsV342: true)
        try saveModesWithOldDefaultPrompt(on: before)
        let first = try await before.sync()
        XCTAssertGreaterThan(first.exported, 0)
        time.advance(60)

        let updated = try makeMac("a", role: nil, appVersion: "3.4.3", keepingData: before)
        let report = try await updated.sync()
        XCTAssertEqual(report.exported, 0)
        XCTAssertEqual(try loadedMode(ProcessingMode.formalWritingId, on: updated).prompt, Self.newDefault)

        // Saving another mode writes the new default to the file, but sends only that mode.
        time.advance(60)
        try editMode(ProcessingMode.directId, on: updated) { $0.punctuationMode = .removeAll }
        XCTAssertEqual(try storedPolishPrompt(updated), Self.newDefault)
        let next = try await updated.sync()
        XCTAssertEqual(next.exported, 1)
    }

    /// Whichever default the file holds, such as after restoring an older backup,
    /// there is nothing to send. An edit and going back to the default still are.
    func testOnlyRealPromptEditsAreSent() async throws {
        let (a, b) = try await makeMacsWithOldDefaultPrompt()
        for prompt in [Self.newDefault, Self.oldDefault, Self.newDefault] {
            var modes = modeStorage(a).load()
            modes[try XCTUnwrap(modes.firstIndex { $0.id == ProcessingMode.formalWritingId })].prompt = prompt
            try modeStorage(a).save(modes)
            XCTAssertEqual(try storedPolishPrompt(a), prompt)
            let report = try await a.sync()
            XCTAssertEqual(report.exported, 0)
        }

        for prompt in ["mine: {text}", Self.newDefault + "\n", Self.newDefault] {
            time.advance(60)
            try editMode(ProcessingMode.formalWritingId, on: a) { $0.prompt = prompt }
            let report = try await a.sync()
            XCTAssertEqual(report.exported, 1)
            try await b.sync()
            XCTAssertEqual(try loadedMode(ProcessingMode.formalWritingId, on: b).prompt, prompt)
        }
    }

    /// A Mac still on v3.4.2 only ever sees its own default, so it goes on treating
    /// the prompt as unedited, and edits travel both ways.
    func testAMacOnTheOldReleaseKeepsItsOwnDefaultPrompt() async throws {
        let (a, b) = try await makeMacsWithOldDefaultPrompt(bRunsV342: true)
        // v3.4.2 reads and writes the prompt as it is in the file.
        func editOnB(_ prompt: String) throws {
            var modes = try JSONDecoder().decode(
                [ProcessingMode].self, from: Data(contentsOf: b.directory.appendingPathComponent("modes.json"))
            )
            modes[try XCTUnwrap(modes.firstIndex { $0.id == ProcessingMode.formalWritingId })].prompt = prompt
            try modeStorage(b).save(modes)
        }

        try editMode(ProcessingMode.formalWritingId, on: a) { $0.shortTextExemption = 7 }
        try await settle(a, b)
        XCTAssertEqual(try storedPolishPrompt(b), Self.oldDefault)
        XCTAssertEqual(try loadedMode(ProcessingMode.formalWritingId, on: b).shortTextExemption, 7)

        time.advance(60)
        try editOnB("mine: {text}")
        try await settle(b, a)
        XCTAssertEqual(try loadedMode(ProcessingMode.formalWritingId, on: a).prompt, "mine: {text}")

        time.advance(60)
        try editOnB(Self.oldDefault) // "Restore official version" there
        try await settle(b, a)
        XCTAssertEqual(try loadedMode(ProcessingMode.formalWritingId, on: a).prompt, Self.newDefault)

        time.advance(60)
        try editMode(ProcessingMode.formalWritingId, on: a) { $0.prompt = "from a: {text}" }
        try await settle(a, b)
        XCTAssertEqual(try storedPolishPrompt(b), "from a: {text}")

        time.advance(60)
        try editMode(ProcessingMode.formalWritingId, on: a) { $0.prompt = Self.newDefault }
        try await settle(a, b)
        XCTAssertEqual(try storedPolishPrompt(b), Self.oldDefault)
        XCTAssertEqual(try loadedMode(ProcessingMode.formalWritingId, on: a).prompt, Self.newDefault)
    }

    // MARK: - Credentials

    func testCredentialsSyncAndDeletionFollows() async throws {
        let a = try makeMac("a"), b = try makeMac("b", role: .adoptsVaultSettings)
        a.credentials.values["tf_asr_soniox"] = .init(plain: ["model": "rt"], secure: ["apiKey": "secret-value"])
        try await a.sync(); time.advance(1)
        try await b.sync(); time.advance(1)
        XCTAssertEqual(b.credentials.values, a.credentials.values)
        b.credentials.values = [:]
        try await b.sync(); time.advance(1)
        try await a.sync()
        XCTAssertTrue(a.credentials.values.isEmpty)
    }

    func testLockedKeychainDoesNotEraseKeysOnOtherMacs() async throws {
        let a = try makeMac("a"), b = try makeMac("b", role: .adoptsVaultSettings)
        a.credentials.values["tf_asr_soniox"] = .init(plain: [:], secure: ["apiKey": "k"])
        try await a.sync(); time.advance(1)
        try await b.sync(); time.advance(1)
        b.credentials.isLocked = true
        await b.history.insert(record("still syncs"))
        let report = try await b.sync(); time.advance(1)
        XCTAssertEqual(report.failedCollections, ["credential"])
        try await a.sync()
        XCTAssertEqual(a.credentials.values["tf_asr_soniox"]?.secure["apiKey"], "k")
        let onA = await a.texts()
        XCTAssertEqual(onA, ["still syncs"])
    }

    // MARK: - Folder

    func testAPIKeysNeverReachTheFolderUnsealed() async throws {
        let a = try makeMac("a")
        await a.history.insert(record("a sentence"))
        a.credentials.values["tf_asr_soniox"] = .init(plain: [:], secure: ["apiKey": "secret-value"])
        try await a.sync()
        XCTAssertTrue(try unpackedFolder().contains("a sentence"))
        XCTAssertTrue(try unpackedFolder().contains("tf_asr_soniox"))
        XCTAssertFalse(try unpackedFolder().contains("secret-value"))

        // Without a key they stay on this Mac altogether.
        let b = try makeMac("b", role: .keepsOwnSettings, hasSecretKey: false)
        b.credentials.values["tf_asr_openai"] = .init(plain: [:], secure: ["apiKey": "other-value"])
        let report = try await b.sync()
        XCTAssertEqual(report.failedCollections, [])
        XCTAssertFalse(try unpackedFolder().contains("tf_asr_openai"))
    }

    /// iCloud Keychain can be slower than iCloud Drive.
    func testAPIKeysArriveOnceTheSecretKeyDoes() async throws {
        let a = try makeMac("a")
        await a.history.insert(record("hello"))
        a.credentials.values["tf_asr_soniox"] = .init(plain: [:], secure: ["apiKey": "k"])
        try await a.sync(); time.advance(1)

        let waiting = try makeMac("b", role: .adoptsVaultSettings, hasSecretKey: false)
        let report = try await waiting.sync(); time.advance(1)
        let texts = await waiting.texts()
        XCTAssertEqual(texts, ["hello"])
        XCTAssertEqual(report.unreadableFiles, [])
        XCTAssertTrue(waiting.credentials.values.isEmpty)

        let ready = try makeMac("b", role: nil, keepingData: waiting)
        try await ready.engine.rereadEverything()
        try await ready.sync(full: false)
        XCTAssertEqual(ready.credentials.values, a.credentials.values)
    }

    func testMergingFilesKeepsAPIKeysThatNoLongerSync() async throws {
        let a = try makeMac("a", compactionThreshold: 2)
        a.credentials.values["tf_asr_soniox"] = .init(plain: [:], secure: ["apiKey": "k"])
        try await a.sync(); time.advance(1)

        let off = try makeMac("a", role: nil, compactionThreshold: 2, keepingData: a, credentials: false)
        for index in 0..<4 {
            await off.history.insert(record("text \(index)"))
            try await off.sync(); time.advance(1)
        }
        XCTAssertLessThanOrEqual(try folder.list().segments.count, 2)

        let b = try makeMac("b", role: .adoptsVaultSettings)
        try await b.sync()
        XCTAssertEqual(b.credentials.values["tf_asr_soniox"]?.secure["apiKey"], "k")
    }

    private func unpackedFolder() throws -> String {
        try XCTUnwrap(FileManager.default.enumerator(at: folder.devicesURL, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { !$0.hasDirectoryPath }
            .map { String(decoding: try SyncFile.unpack(Data(contentsOf: $0), vaultID: vault.vaultID), as: UTF8.self) }
            .joined()
    }

    // MARK: - Preferences added by an update

    private static let newPreference = "tf_addedLater"

    /// Version 2 syncs a preference that version 1 does not know.
    private func updated(_ mac: Mac, to version: String = "2") throws -> Mac {
        try makeMac(mac.name, appVersion: version, keepingData: mac, newPreferences: [Self.newPreference])
    }

    /// Two Macs on version 1 that are in sync.
    private func syncedPair() async throws -> (Mac, Mac) {
        let a = try makeMac("a"), b = try makeMac("b", role: .adoptsVaultSettings)
        try await settle([a, b])
        return (a, b)
    }

    private func settle(_ macs: [Mac], rounds: Int = 3) async throws {
        for _ in 0..<rounds {
            for mac in macs { try await mac.sync(); time.advance(60) }
        }
    }

    private func choose(_ value: String?, on mac: Mac) async throws {
        mac.defaults.set(value, forKey: Self.newPreference)
        try await mac.sync(); time.advance(60)
    }

    private func newPreferenceValues(_ macs: Mac...) -> [String?] {
        macs.map { $0.defaults.string(forKey: Self.newPreference) }
    }

    func testANewPreferenceSurvivesTheOtherMacUpdatingLater() async throws {
        let (oldA, oldB) = try await syncedPair()
        try await checkChoice(on: oldA, survivesUpdating: oldB)
    }

    /// The device ID breaks ties between stamps, so the other way round differs.
    func testANewPreferenceSurvivesTheVaultsCreatorUpdatingLater() async throws {
        let (oldA, oldB) = try await syncedPair()
        try await checkChoice(on: oldB, survivesUpdating: oldA)
    }

    private func checkChoice(on first: Mac, survivesUpdating second: Mac) async throws {
        let chooser = try updated(first)
        try await chooser.sync(); time.advance(60)
        try await choose("3m", on: chooser)
        try await second.sync(); time.advance(86_400)
        let other = try updated(second)
        try await settle([other, chooser])
        XCTAssertEqual(newPreferenceValues(chooser, other), ["3m", "3m"])
    }

    /// iCloud can deliver the choice after the other Mac has updated and synced.
    func testANewPreferenceSurvivesArrivingLate() async throws {
        let (oldA, oldB) = try await syncedPair()
        let files = FileManager.default, sent = folder.deviceURL("dev-a")
        let known = Set(try files.contentsOfDirectory(atPath: sent.path))
        let a = try updated(oldA)
        try await choose("3m", on: a)
        let late = Set(try files.contentsOfDirectory(atPath: sent.path)).subtracting(known)
        XCTAssertFalse(late.isEmpty)
        for name in late { try files.moveItem(at: sent.appendingPathComponent(name), to: root.appendingPathComponent(name)) }

        let b = try updated(oldB)
        try await b.sync(); time.advance(60)
        for name in late { try files.moveItem(at: root.appendingPathComponent(name), to: sent.appendingPathComponent(name)) }
        try await settle([b, a])
        XCTAssertEqual(newPreferenceValues(a, b), ["3m", "3m"])
    }

    /// A local build can have the version of the app it replaces. The folder is
    /// not read again then, unless the engine notices what it had to skip.
    func testANewPreferenceArrivesWhenTheVersionStaysTheSame() async throws {
        let (oldA, oldB) = try await syncedPair()
        let a = try updated(oldA, to: "1")
        try await choose("3m", on: a)
        try await oldB.sync(); time.advance(60)
        let b = try updated(oldB, to: "1")
        try await settle([b, a])
        XCTAssertEqual(newPreferenceValues(a, b), ["3m", "3m"])
        try await assertFoldersStayRead([a, b])
    }

    /// The previous version records a preference it does not know as deleted.
    func testANewPreferenceDeletedByAnOlderVersionIsNotReadOverAndOver() async throws {
        let (oldA, oldB) = try await syncedPair()
        let a = try updated(oldA), attempt = try updated(oldB)
        try await settle([a, attempt])
        let back = try makeMac("b", keepingData: attempt)
        try await back.sync(); time.advance(60)
        try await settle([a, back])
        try await assertFoldersStayRead([a, back])
    }

    private func assertFoldersStayRead(_ macs: [Mac], line: UInt = #line) async throws {
        for mac in macs {
            try await mac.sync(); time.advance(60)
            let unread = try await mac.engine.unreadFiles()
            XCTAssertTrue(unread.isEmpty, "\(mac.name) reads the folder again", line: line)
        }
    }

    func testAChoiceMadeAfterUpdatingWins() async throws {
        let (oldA, oldB) = try await syncedPair()
        let a = try updated(oldA)
        try await a.sync(); time.advance(60)
        try await choose("3m", on: a)
        try await oldB.sync(); time.advance(86_400)
        let b = try updated(oldB)
        b.defaults.set("6m", forKey: Self.newPreference) // Before its first sync.
        try await settle([b, a])
        XCTAssertEqual(newPreferenceValues(a, b), ["6m", "6m"])
    }

    func testANewPreferenceCanBeUnsetAgain() async throws {
        let (oldA, oldB) = try await syncedPair()
        let a = try updated(oldA), b = try updated(oldB)
        try await settle([a, b])
        try await choose("3m", on: a)
        try await settle([b, a])
        XCTAssertEqual(newPreferenceValues(a, b), ["3m", "3m"])
        try await choose(nil, on: b)
        try await settle([a, b])
        XCTAssertEqual(newPreferenceValues(a, b), [nil, nil])
    }

    /// "Not set" is part of the settings a Mac takes over or brings along.
    func testNewPreferencesFollowTheChoiceMadeWhenJoining() async throws {
        let (oldA, oldB) = try await syncedPair()
        let a = try updated(oldA), b = try updated(oldB)
        try await settle([a, b])
        let c = try makeMac("c", role: .adoptsVaultSettings, appVersion: "2", newPreferences: [Self.newPreference])
        c.defaults.set("6m", forKey: Self.newPreference)
        try await settle([c, a, b])
        XCTAssertEqual(newPreferenceValues(a, b, c), [nil, nil, nil], "takes over the vault's")

        try await choose("3m", on: a)
        let d = try makeMac("d", role: .keepsOwnSettings, appVersion: "2", newPreferences: [Self.newPreference])
        try await settle([d, a, b, c])
        XCTAssertEqual(newPreferenceValues(a, b, c, d), [nil, nil, nil, nil], "brings its own along")
    }

    /// The updater puts the previous version back when the new one does not
    /// start. That version drops the preference it no longer knows.
    func testANewPreferenceSurvivesAFailedUpdateOnTheOtherMac() async throws {
        try await checkFailedUpdate(syncsBeforeTheNextUpdate: true)
    }

    func testANewPreferenceSurvivesAFailedUpdateThatIsRetriedAtOnce() async throws {
        try await checkFailedUpdate(syncsBeforeTheNextUpdate: false)
    }

    private func checkFailedUpdate(syncsBeforeTheNextUpdate: Bool) async throws {
        let (oldA, oldB) = try await syncedPair()
        let a = try updated(oldA), attempt = try updated(oldB)
        try await settle([a, attempt])
        let back = try makeMac("b", keepingData: attempt)
        try await back.sync(); time.advance(60)
        try await choose("3m", on: a)
        if syncsBeforeTheNextUpdate { try await back.sync(); time.advance(60) }
        let b = try updated(back, to: "3")
        try await settle([b, a])
        XCTAssertEqual(newPreferenceValues(a, b), ["3m", "3m"])
    }

    /// A Mac that joined with the shared settings gives up its own value, also
    /// when the others only learn about the preference later.
    func testAJoiningMacsOwnValueIsNotAChoice() async throws {
        let (oldA, oldB) = try await syncedPair()
        let c = try makeMac("c", role: .adoptsVaultSettings, appVersion: "2", newPreferences: [Self.newPreference])
        c.defaults.set("6m", forKey: Self.newPreference)
        try await settle([c, oldA, oldB])
        let a = try updated(oldA)
        try await settle([a, c])
        XCTAssertEqual(newPreferenceValues(a, c), [nil, nil])

        try await choose("3m", on: c)
        let b = try updated(oldB)
        try await settle([b, a, c])
        XCTAssertEqual(newPreferenceValues(a, b, c), ["3m", "3m", "3m"])
    }

    func testANewPreferenceSettlesWithoutFurtherWrites() async throws {
        let (oldA, oldB) = try await syncedPair()
        let a = try updated(oldA)
        try await choose("3m", on: a)
        let b = try updated(oldB)
        try await settle([b, a])
        for mac in [a, b, a, b] {
            time.advance(60)
            let exported = try await mac.sync().exported
            XCTAssertEqual(exported, 0)
        }
    }

    func testIdleRoundsWriteNothing() async throws {
        let a = try makeMac("a"), b = try makeMac("b", role: .adoptsVaultSettings)
        await a.history.insert(record("hello"))
        try a.write(["1", "2"], to: "hotwords.json")
        try b.write(["3"], to: "hotwords.json")
        for _ in 0..<3 {
            try await a.sync(); time.advance(1)
            try await b.sync(); time.advance(1)
        }
        let before = try folder.list().segments
        for _ in 0..<3 {
            let onA = try await a.sync(), onB = try await b.sync()
            XCTAssertEqual(onA, SyncEngine.Report())
            XCTAssertEqual(onB, SyncEngine.Report())
        }
        XCTAssertEqual(try folder.list().segments, before)
        let unread = try await a.engine.unreadFiles()
        XCTAssertTrue(unread.isEmpty)
    }

    func testCompactionKeepsEverythingForAMacThatJoinsLater() async throws {
        let a = try makeMac("a", compactionThreshold: 4), b = try makeMac("b", role: .adoptsVaultSettings)
        try a.write(["1"], to: "hotwords.json")
        for index in 0..<8 {
            await a.history.insert(record("text \(index)", id: "r\(index)"))
            try await a.sync(full: index == 7); time.advance(1)
            if index == 2 {
                try b.write(["2"], to: "hotwords.json")
                try await b.sync()
            }
        }
        await a.history.delete(id: "r0")
        try await a.sync()
        let own = try folder.list().segments.filter { $0.device == "dev-a" }
        XCTAssertLessThanOrEqual(own.count, 4)

        time.advance(1)
        let c = try makeMac("c", role: .adoptsVaultSettings)
        try await c.sync(); try await b.sync(); try await a.sync()
        let onA = await a.texts(), onB = await b.texts(), onC = await c.texts()
        XCTAssertEqual(onA.count, 7)
        XCTAssertEqual(onB, onA)
        XCTAssertEqual(onC, onA)
        XCTAssertEqual(Set(try c.words()), ["1", "2"])
    }

    func testLosingTheStateFileChangesNothing() async throws {
        let a = try makeMac("a"), b = try makeMac("b", role: .adoptsVaultSettings)
        await a.history.insert(record("one", id: "r1"))
        await a.history.insert(record("two", id: "r2"))
        try await a.sync(); time.advance(1)
        try await b.sync(); time.advance(1)
        await a.history.delete(id: "r2")
        try await a.sync(); time.advance(1)

        // b never saw the deletion, and then loses its state.
        SyncStateStore.removeFiles(at: b.directory.appendingPathComponent("state.db"))
        let restored = try makeMac("b", role: nil, keepingData: b)
        try await restored.sync(); time.advance(1)
        try await a.sync()
        let onA = await a.texts(), onB = await restored.texts()
        XCTAssertEqual(onA, ["one"])
        XCTAssertEqual(onB, ["one"])
    }

    func testReplacedOrMissingVaultStopsSync() async throws {
        let a = try makeMac("a")
        try await a.sync()
        try JSONEncoder().encode(SyncVault()).write(to: folder.vaultURL)
        await assertThrows(.vaultChanged) { try await a.sync() }
        try folder.removeEverything()
        await assertThrows(.vaultMissing) { try await a.sync() }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.root.path))
        try FileManager.default.removeItem(at: root.appendingPathComponent("iCloud"))
        await assertThrows(.folderUnavailable) { try await a.sync() }
    }

    func testDamagedFileIsSkippedAndReported() async throws {
        let a = try makeMac("a"), b = try makeMac("b", role: .adoptsVaultSettings)
        await a.history.insert(record("hello"))
        try await a.sync()
        try Data("junk".utf8).write(to: folder.deviceURL("dev-a").appendingPathComponent("0000000000001-x.t4sync"))
        let report = try await b.sync()
        XCTAssertEqual(report.unreadableFiles, ["dev-a/0000000000001-x.t4sync"])
        let onB = await b.texts()
        XCTAssertEqual(onB, ["hello"])
    }

    func testDevicesAreListedByName() async throws {
        let a = try makeMac("Studio"), b = try makeMac("Book", role: .adoptsVaultSettings)
        try await a.sync(); try await b.sync()
        let devices = try await a.engine.devices()
        XCTAssertEqual(devices.map(\.name), ["Studio", "Book"])
        XCTAssertEqual(devices.map(\.isThisMac), [true, false])
    }

    private func assertThrows(
        _ expected: SyncError, file: StaticString = #filePath, line: UInt = #line,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch { XCTAssertEqual(error as? SyncError, expected, file: file, line: line) }
    }
}

final class SyncFileTests: XCTestCase {
    func testDamagedOrForeignFilesAreRejected() throws {
        let file = try SyncFile.pack(Data("text".utf8), vaultID: "one")
        XCTAssertEqual(try SyncFile.unpack(file, vaultID: "one"), Data("text".utf8))
        XCTAssertEqual(try SyncFile.unpack(SyncFile.pack(Data(), vaultID: "one"), vaultID: "one"), Data())
        XCTAssertThrowsError(try SyncFile.unpack(file, vaultID: "two"))
        XCTAssertThrowsError(try SyncFile.unpack(file.dropLast(), vaultID: "one"))
        XCTAssertThrowsError(try SyncFile.unpack(Data("T4MS1".utf8), vaultID: "one"))
    }

    func testSealedValueOnlyOpensAsItsOwnRecord() throws {
        let key = SymmetricKey(size: .bits256)
        let sealed = try SyncSecretKey.seal(Data("sk-1".utf8), key: key, context: "a")
        XCTAssertEqual(try SyncSecretKey.open(sealed, key: key, context: "a"), Data("sk-1".utf8))
        XCTAssertThrowsError(try SyncSecretKey.open(sealed, key: key, context: "b"))
        XCTAssertThrowsError(try SyncSecretKey.open(sealed, key: SymmetricKey(size: .bits256), context: "a"))
    }

    func testContainerFolderPath() {
        XCTAssertEqual(
            SyncFolder.containerPath("iCloud.com.type4me.app"), "iCloud~com~type4me~app/Documents"
        )
    }
}

final class SyncedPreferencesTests: XCTestCase {
    func testNoPreferenceIsBothSyncedAndLocal() {
        XCTAssertEqual(SyncedPreferences.synced.intersection(SyncedPreferences.localOnly), [])
    }

    /// A new preference has to be put on one of the two lists.
    func testEveryPreferenceIsClassified() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Type4Me")
        let pattern = try NSRegularExpression(pattern: #""(tf_[A-Za-z0-9_]+)""#)
        var keys = Set<String>()
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        for case let file as URL in files where file.pathExtension == "swift" && file.lastPathComponent != "SyncedPreferences.swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                keys.insert(String(text[Range(match.range(at: 1), in: text)!]))
            }
        }
        XCTAssertGreaterThan(keys.count, 50)
        let known = SyncedPreferences.synced.union(SyncedPreferences.localOnly)
        XCTAssertEqual(keys.subtracting(known), [], "add these to SyncedPreferences")
    }

    func testValuesKeepTheirType() throws {
        for value in [true, 3, 0.5, "text", Data([1, 2]), ["a", "b"]] as [Any] {
            let decoded = try XCTUnwrap(SyncPreferencesSource.decode(SyncPreferencesSource.encode(value)))
            XCTAssertEqual(decoded.value as? NSObject, value as? NSObject)
        }
        let unset = try XCTUnwrap(SyncPreferencesSource.decode(SyncPreferencesSource.encode(nil)))
        XCTAssertNil(unset.value)
    }
}

@MainActor
final class SyncStatusTextTests: XCTestCase {
    func testEveryMessageFollowsTheLanguage() {
        let previous = UserDefaults.standard.string(forKey: "tf_language")
        defer { UserDefaults.standard.set(previous, forKey: "tf_language") }
        let errors: [SyncError] = [
            .folderUnavailable, .accessDenied, .vaultMissing, .vaultChanged, .vaultAlreadyExists,
            .vaultDownloading, .unsupportedVersion, .keychainUnavailable, .backupFailed,
            .stateUnavailable, .corruptData("x"),
        ]
        let statuses: [SyncController.Status] =
            [.notSetUp, .paused, .idle, .syncing, .waitingForDownload(2), .incomplete] + errors.map { .failed($0) }
        let credentials: [SyncController.CredentialStatus] = [.ready, .waitingForKeychain, .unsupported]
        func texts() -> [String] {
            statuses.map { SyncStatusText.status($0, lastSync: nil) } + credentials.map(SyncStatusText.credentials)
        }
        UserDefaults.standard.set("zh", forKey: "tf_language")
        let chinese = texts()
        UserDefaults.standard.set("en", forKey: "tf_language")
        let english = texts()
        for (zh, en) in zip(chinese, english) {
            XCTAssertNotNil(zh.range(of: #"\p{Han}"#, options: .regularExpression), zh)
            XCTAssertNil(en.range(of: #"\p{Han}"#, options: .regularExpression), en)
        }
    }
}
