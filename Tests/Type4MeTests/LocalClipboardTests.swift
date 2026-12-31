import AppKit
import TestBootstrap
import XCTest
@testable import Type4Me

/// Dictated text must not reach the user's other devices through Universal
/// Clipboard. Every pasteboard here belongs to the test.
final class LocalClipboardTests: XCTestCase {
    private var pasteboard: NSPasteboard!

    override func setUp() {
        super.setUp()
        pasteboard = NSPasteboard(name: .init("Type4MeTests.local.\(UUID().uuidString)"))
        pasteboard.clearContents()
        pasteboard.setString("original", forType: .string)
    }

    override func tearDown() {
        pasteboard.releaseGlobally()
        super.tearDown()
    }

    private var staysHere: Bool { type4me_pasteboard_stays_on_this_mac(pasteboard) }
    private var isTransient: Bool { pasteboard.types?.contains(PasteboardHistoryPolicy.transientType) ?? false }

    /// The other tests rely on this telling the two apart.
    func testRecordsWhetherContentsStayOnThisMac() {
        XCTAssertFalse(staysHere)
        LocalClipboard.write("text", to: pasteboard)
        XCTAssertTrue(staysHere)
        pasteboard.clearContents()
        XCTAssertFalse(staysHere)
        LocalClipboard.write("text", to: pasteboard)
        pasteboard.declareTypes([.string], owner: nil)
        XCTAssertFalse(staysHere)
    }

    func testWriteMarksOnlyTemporaryTextAsTransient() {
        for transient in [true, false] {
            let before = pasteboard.changeCount
            LocalClipboard.write("text", transient: transient, to: pasteboard)
            XCTAssertGreaterThan(pasteboard.changeCount, before)
            XCTAssertEqual(pasteboard.pasteboardItems?.count, 1)
            XCTAssertEqual(pasteboard.string(forType: .string), "text")
            XCTAssertEqual(isTransient, transient)
            XCTAssertTrue(staysHere)
        }
    }

    // MARK: - Dictation

    private func engine(
        app: NSRunningApplication? = StubRunningApplication(bundleIdentifier: "com.test.editor", isTerminated: false),
        insertsIntoOwnView: Bool = false,
        paste: @escaping () -> Bool = { true }
    ) -> TextInjectionEngine {
        TextInjectionEngine(
            pasteboard: pasteboard,
            frontmostApplication: { app },
            insertIntoOwnView: { _ in insertsIntoOwnView },
            returnFocusCheck: { _ in nil },
            postKeyPair: { _, _ in paste() }
        )
    }

    /// Dictation, translation and every other mode, recovery of an interrupted
    /// recording and "paste last result" all paste through `inject`.
    func testTemporaryPasteAndRestoreStayOnThisMac() {
        var pasted = false
        let engine = engine {
            pasted = true
            XCTAssertEqual(self.pasteboard.string(forType: .string), "dictated")
            XCTAssertTrue(self.staysHere)
            XCTAssertTrue(self.isTransient)
            return true
        }
        XCTAssertEqual(engine.inject("dictated"), .inserted)
        XCTAssertTrue(pasted)

        engine.finishClipboardRestore()
        XCTAssertEqual(pasteboard.string(forType: .string), "original")
        XCTAssertTrue(staysHere)
        XCTAssertTrue(isTransient)
    }

    func testAlwaysCopyStaysOnThisMac() {
        for insertsIntoOwnView in [false, true] {
            pasteboard.clearContents()
            let engine = engine(app: insertsIntoOwnView ? nil : StubRunningApplication(
                bundleIdentifier: "com.test.editor", isTerminated: false
            ), insertsIntoOwnView: insertsIntoOwnView)
            engine.clipboardRetention = .retainResult
            XCTAssertEqual(engine.inject("dictated"), .inserted)
            engine.finishClipboardRestore()
            XCTAssertEqual(pasteboard.string(forType: .string), "dictated")
            XCTAssertTrue(staysHere)
            XCTAssertFalse(isTransient)
        }
    }

    /// Kept after Esc, after an interrupted recording was recovered, or because
    /// the target app is gone: `RecognitionSession` calls this for all three.
    func testKeptResultStaysOnThisMac() {
        engine().copyToClipboard("dictated")
        XCTAssertEqual(pasteboard.string(forType: .string), "dictated")
        XCTAssertTrue(staysHere)
        XCTAssertFalse(isTransient)
    }

    /// The rest of a recording that was cancelled, recognized in the background.
    func testTextOfACancelledRecordingStaysOnThisMac() {
        let engine = engine()
        let atEscape = engine.clipboardChangeCount
        for text in ["first words", "first words and the rest"] {
            XCTAssertTrue(engine.copyCancelled(text, recording: 1, ifUnchangedSince: atEscape))
            XCTAssertEqual(pasteboard.string(forType: .string), text)
            XCTAssertTrue(staysHere)
            XCTAssertFalse(isTransient)
        }
    }

    func testNoTextLeavesTheClipboardAlone() {
        let before = pasteboard.changeCount
        engine().copyToClipboard("")
        XCTAssertEqual(pasteboard.changeCount, before)
        XCTAssertEqual(pasteboard.string(forType: .string), "original")
    }

    func testResultThatCouldNotBePastedStaysOnThisMac() {
        for engine in [engine(app: nil), engine(paste: { false })] {
            pasteboard.clearContents()
            XCTAssertEqual(engine.inject("dictated"), .copiedToClipboard)
            XCTAssertEqual(pasteboard.string(forType: .string), "dictated")
            XCTAssertTrue(staysHere)
            XCTAssertFalse(isTransient)
        }
    }

    func testClipboardActionStaysOnThisMac() async {
        let result = await ClipboardWriteAction(pasteboard: pasteboard).execute(args: ["text": "dictated"])
        XCTAssertTrue(result.success)
        XCTAssertEqual(pasteboard.string(forType: .string), "dictated")
        XCTAssertTrue(staysHere)
        XCTAssertFalse(isTransient)
    }

    // MARK: - Restoring

    func testRestoreKeepsEveryItemAndTextType() throws {
        let contents: [[NSPasteboard.PasteboardType: Data]] = [
            [.string: Data("一".utf8), .html: Data("<b>一</b>".utf8)],
            [.string: Data("https://example.com".utf8), .URL: Data("https://example.com".utf8)],
        ]
        fill(with: contents)
        let snapshot = ClipboardSnapshot.capture(from: pasteboard)
        LocalClipboard.write("dictated", transient: true, to: pasteboard)
        snapshot.restore(to: pasteboard, expectedChangeCount: pasteboard.changeCount)
        try assertRestored(contents)
    }

    /// Reading the selection of an app without Accessibility support copies it,
    /// then puts back everything that was there, images and private types too.
    @MainActor
    func testRestoreAfterReadingTheSelectionKeepsEveryType() throws {
        let contents: [[NSPasteboard.PasteboardType: Data]] = [
            [.string: Data("一".utf8), .rtf: Data(#"{\rtf1 a}"#.utf8), .init("com.test.private"): Data([0, 1, 255])],
            [.png: Data([0x89, 0x50, 0x4E, 0x47]), .html: Data("<i>b</i>".utf8)],
        ]
        fill(with: contents)
        let snapshot = PromptContext.PasteboardSnapshot.capture(from: pasteboard)
        pasteboard.clearContents()
        pasteboard.setString("selection", forType: .string)
        snapshot.restore(to: pasteboard, expectedChangeCount: pasteboard.changeCount)
        try assertRestored(contents)
    }

    @MainActor
    func testRestoringAnEmptyClipboardEmptiesItOnThisMac() {
        pasteboard.clearContents()
        let snapshot = ClipboardSnapshot.capture(from: pasteboard)
        let selection = PromptContext.PasteboardSnapshot.capture(from: pasteboard)
        for restore in [snapshot.restore, selection.restore] as [(NSPasteboard, Int) -> Void] {
            LocalClipboard.write("dictated", transient: true, to: pasteboard)
            restore(pasteboard, pasteboard.changeCount)
            XCTAssertEqual(pasteboard.pasteboardItems?.count ?? 0, 0)
            XCTAssertTrue(staysHere)
        }
    }

    private func fill(with contents: [[NSPasteboard.PasteboardType: Data]]) {
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects(contents.map { types in
            let item = NSPasteboardItem()
            for (type, data) in types { item.setData(data, forType: type) }
            return item
        }))
    }

    private func assertRestored(_ contents: [[NSPasteboard.PasteboardType: Data]], line: UInt = #line) throws {
        let items = try XCTUnwrap(pasteboard.pasteboardItems)
        XCTAssertEqual(items.count, contents.count, line: line)
        for (item, types) in zip(items, contents) {
            for (type, data) in types { XCTAssertEqual(item.data(forType: type), data, type.rawValue, line: line) }
            XCTAssertTrue(item.types.contains(PasteboardHistoryPolicy.transientType), line: line)
        }
        XCTAssertTrue(staysHere, line: line)
    }

    // MARK: - Guard

    /// Writes that may still reach the user's other devices. None of them
    /// copies a dictation result, but some can contain pieces of dictated text:
    /// the description in an issue report may have been dictated, and the log,
    /// which the report can include, has the arguments of Mac actions. Add a
    /// line only for diagnostics or fixed text; everything else goes through
    /// `LocalClipboard`.
    private static let sharedWrites: [String: [String]] = [
        "DebugSettingsTab.swift": [
            "NSPasteboard.general.clearContents()",
            "NSPasteboard.general.setString(recentLog, forType: .string)",
        ],
        "IssueReportSheet.swift": [
            "copyToPasteboard(inputs.report)",
            "copyToPasteboard(inputs.report)",
            "copyToPasteboard(authorization.userCode)",
            "copyToPasteboard(authorization.userCode)",
            "private func copyToPasteboard(_ text: String) {",
            "NSPasteboard.general.clearContents()",
            "NSPasteboard.general.setString(text, forType: .string)",
        ],
        "MagpieProviderSection.swift": [
            "NSPasteboard.general.clearContents()",
            #"NSPasteboard.general.setString("curl -fsSL https://usemagpie.ai/install.sh | sh", forType: .string)"#,
            "NSPasteboard.general.clearContents()",
            "NSPasteboard.general.setString(MagpieInstallation.agentPluginInstallCommand, forType: .string)",
        ],
    ]

    /// Reads the sources line by line, so it misses dictated text that is passed
    /// to a write listed above without changing its line, a `#selector` split
    /// over lines, and a copy command whose name is put together at run time.
    func testDictatedTextIsWrittenInOnePlace() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        // No \b: Swift sees no word boundary at the dot of `general.clearContents`.
        let write = #/
            (clearContents|prepareForNewContents|declareTypes|addTypes|writeObjects|writeSelection
            |setString|setPropertyList|setData|copyToPasteboard)\s*[(:]
            | pbcopy | set\ the\ clipboard | \#selector\(NS\w+\.(copy|cut)\(
            | "(copy|cut):" | PasteboardClear | PasteboardPutItemFlavor
        /#
        var writes: [String: [String]] = [:]
        var scanned = 0
        for case let file as URL in files where ["swift", "m", "mm", "py"].contains(file.pathExtension) {
            if file.lastPathComponent == "LocalClipboard.swift" { continue }
            scanned += 1
            for line in try String(contentsOf: file, encoding: .utf8).split(whereSeparator: \.isNewline)
            where line.contains(write) {
                writes[file.lastPathComponent, default: []].append(line.trimmingCharacters(in: .whitespaces))
            }
        }
        XCTAssertGreaterThan(scanned, 100)
        XCTAssertEqual(writes, Self.sharedWrites, "Write dictated text with LocalClipboard, or it reaches the user's other devices")
    }
}
