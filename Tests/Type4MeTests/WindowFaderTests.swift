import AppKit
import XCTest
@testable import Type4Me

/// AppKit's part is replaced, so these pass with the display on and asleep.
@MainActor
final class WindowFaderTests: XCTestCase {
    override func setUp() async throws { stall() }
    override func tearDown() async throws { WindowFader.animate = WindowFader.animateWithAppKit }

    /// What AppKit does while the display is asleep: nothing, not even an end.
    private func stall() { WindowFader.animate = { _, _ in } }
    private func finishAtOnce() {
        WindowFader.animate = { fade, completion in
            fade.window.alphaValue = fade.alpha
            completion()
        }
    }

    // MARK: - One fade

    func testStalledFadeGetsThereAfterItsTimeAndEndsOnce() async throws {
        let window = makeWindow(), fader = WindowFader()
        var ends = 0, endOfAnimation: (() -> Void)?
        WindowFader.animate = { _, completion in endOfAnimation = completion }
        let start = ContinuousClock.now
        fader.fade(window, to: 1, duration: 0.2, timing: .easeOut) {
            ends += 1
            XCTAssertEqual(window.alphaValue, 1)
            XCTAssertGreaterThan(ContinuousClock.now - start, .milliseconds(490), "must leave the animation its time")
        }
        XCTAssertEqual(window.alphaValue, 0)
        try await waitForAnimation("The fade must get there") { ends > 0 }

        // The display comes on, and the animation ends after all.
        endOfAnimation?()
        try await waitUntilChecked()
        XCTAssertEqual(ends, 1)
    }

    func testFadeThatGetsThereByItselfIsLeftAlone() async throws {
        let window = makeWindow(), fader = WindowFader()
        var ends = 0
        finishAtOnce()
        fader.fade(window, to: 1, duration: 0.1, timing: .easeOut) { ends += 1 }
        XCTAssertEqual(ends, 1)
        window.alphaValue = 0.5
        try await waitUntilChecked()
        XCTAssertEqual(window.alphaValue, 0.5)
        XCTAssertEqual(ends, 1)
    }

    /// AppKit ends the first animation of a window early when another one replaces it.
    func testOnlyTheLatestFadeCounts() async throws {
        let window = makeWindow(), fader = WindowFader()
        var ends: [String] = [], endsOfAnimations: [() -> Void] = []
        WindowFader.animate = { _, completion in endsOfAnimations.append(completion) }
        fader.fade(window, to: 0, duration: 0.1, timing: .easeIn) { ends.append("out") }
        fader.fade(window, to: 1, duration: 0.1, timing: .easeOut) { ends.append("in") }
        endsOfAnimations[0]()
        XCTAssertEqual(ends, [])
        try await waitUntilChecked()
        XCTAssertEqual(ends, ["in"])
        XCTAssertEqual(window.alphaValue, 1)
    }

    /// Takes no time here, as AppKit would not get anywhere on a sleeping display.
    func testAppKitAnimationReportsItsEnd() async throws {
        let window = makeWindow()
        var ends = 0
        try withInstantWindowAnimations {
            WindowFader.animateWithAppKit(.init(window: window, alpha: 1, duration: 0.2, timing: .easeOut)) { ends += 1 }
        }
        try await waitForAnimation("AppKit must report the end") { ends > 0 }
        XCTAssertEqual(window.alphaValue, 1)
        XCTAssertEqual(ends, 1)
    }

    // MARK: - The app's windows

    func testStalledWindowsAppearAndClose() async throws {
        let windows = try makeWindows()
        defer { windows.forEach { $0.window.orderOut(nil) } }
        for item in windows {
            item.show()
            XCTAssertTrue(item.window.isVisible, item.name)
            XCTAssertEqual(item.window.alphaValue, 0, item.name)
        }
        try await waitUntilChecked()
        for item in windows {
            XCTAssertTrue(item.window.isVisible, item.name)
            XCTAssertEqual(item.window.alphaValue, 1, item.name)
        }

        for item in windows { item.hide?() }
        for item in windows { XCTAssertTrue(item.window.isVisible, "\(item.name) must get time to fade out") }
        try await waitUntilChecked()
        for item in windows where item.hide != nil { XCTAssertFalse(item.window.isVisible, item.name) }
    }

    /// The check of the first fade must not close a window that is shown again.
    func testWindowShownAgainRightAfterHidingStays() async throws {
        let windows = try makeWindows().filter { $0.hide != nil }
        defer { windows.forEach { $0.window.orderOut(nil) } }
        finishAtOnce()
        for item in windows { item.show() }
        stall()
        for item in windows {
            item.hide?()
            item.show()
        }
        try await waitUntilChecked()
        for item in windows {
            XCTAssertTrue(item.window.isVisible, item.name)
            XCTAssertEqual(item.window.alphaValue, 1, item.name)
        }
    }

    func testFadesLookTheSameAsBefore() throws {
        let windows = try makeWindows()
        defer { windows.forEach { $0.window.orderOut(nil) } }
        var fades: [String] = []
        WindowFader.animate = { fade, completion in
            fades.append("\(fade.window.alphaValue) to \(fade.alpha) in \(fade.duration) \(fade.timing.rawValue)")
            fade.window.alphaValue = fade.alpha
            completion()
        }
        for item in windows {
            item.show()
            item.hide?()
        }
        XCTAssertEqual(fades, [
            "0.0 to 1.0 in 0.3 easeOut", "1.0 to 0.0 in 0.25 easeIn",
            "0.0 to 1.0 in 0.2 easeOut", "1.0 to 0.0 in 0.16 easeIn",
            "0.0 to 1.0 in 0.12 easeOut", "1.0 to 0.0 in 0.2 easeIn",
            "0.0 to 1.0 in 0.18 easeOut",
        ])

        // The bar has a shorter fade when there is little left, and one for the output.
        fades = []
        let bar = FloatingBarController(state: AppState())
        defer { bar.panel.orderOut(nil) }
        bar.panel.contentView = nil
        bar.show()
        bar.panel.alphaValue = 0.5
        bar.show()
        bar.panel.alphaValue = 0.9
        bar.show()
        bar.show()
        bar.hide(style: .output)
        XCTAssertEqual(fades, [
            "0.0 to 1.0 in 0.3 easeOut", "0.5 to 1.0 in 0.15 easeOut", "0.9 to 1.0 in 0.1 easeOut",
            "1.0 to 0.0 in 0.15 easeOut",
        ])
    }

    // MARK: - Helpers

    private struct Item {
        let name: String
        let window: NSWindow
        let show: () -> Void
        /// The question window closes without a fade.
        var hide: (() -> Void)?
    }

    private func makeWindows() throws -> [Item] {
        let bar = FloatingBarController(state: AppState())
        // Without a layer to collapse the bar fades out as a window.
        bar.panel.contentView = nil
        let card = CorrectionLearningPanelController()
        let candidate = CorrectionCandidate(
            wrongText: "wrong", correctedText: "right", sourceRecordID: "record", bundleIdentifier: "com.example.editor"
        )
        let guide = FloatingBarPlacementGuideWindow()
        guide.isReleasedWhenClosed = false
        let question = SelectionAskController()
        return [
            Item(name: "bar", window: bar.panel, show: { bar.show() }, hide: { bar.hide() }),
            Item(name: "card", window: try panel(of: card),
                 show: { card.show(candidate: candidate, onLearn: {}, onIgnore: {}) }, hide: { card.hide() }),
            Item(name: "guide", window: guide, show: { guide.show(relativeTo: 0) }, hide: { guide.dismiss() }),
            Item(name: "question", window: try panel(of: question),
                 show: { question.begin(question: "Question", selectedText: "Context") }),
        ]
    }

    private func panel(of controller: Any) throws -> NSWindow {
        try XCTUnwrap(Mirror(reflecting: controller).children.first { $0.label == "panel" }?.value as? NSWindow)
    }

    private func makeWindow() -> NSWindow {
        let window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        return window
    }

    /// Longer than the longest fade and the time after which it is checked.
    private func waitUntilChecked() async throws {
        try await Task.sleep(for: .seconds(0.3 + WindowFader.grace + 0.3))
    }
}
