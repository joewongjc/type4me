import AppKit
import XCTest
@testable import Type4Me

/// AppKit's part, the displays and Reduce Motion are replaced, so the result does not
/// depend on the state of the Mac.
@MainActor
final class WindowFaderTests: XCTestCase {
    private var reduceMotion = false
    private var restoreReduceMotion: (() -> Void)?
    private let originalAnimate = WindowFader.animate
    private let originalIsDisplayAsleep = WindowFader.isDisplayAsleep

    override func setUp() async throws {
        stall()
        WindowFader.isDisplayAsleep = { _ in false }
        try replaceReduceMotion()
    }
    override func tearDown() async throws {
        WindowFader.animate = originalAnimate
        WindowFader.isDisplayAsleep = originalIsDisplayAsleep
        restoreReduceMotion?()
    }

    /// Only what this process reads, not the setting itself.
    private func replaceReduceMotion() throws {
        let method = try XCTUnwrap(class_getInstanceMethod(
            NSWorkspace.self, #selector(getter: NSWorkspace.accessibilityDisplayShouldReduceMotion)
        ))
        let value: @convention(block) (NSWorkspace) -> Bool = { [unowned self] _ in
            MainActor.assumeIsolated { self.reduceMotion }
        }
        let replacement = imp_implementationWithBlock(value)
        let original = method_setImplementation(method, replacement)
        restoreReduceMotion = {
            method_setImplementation(method, original)
            imp_removeBlock(replacement)
        }
    }

    /// What AppKit does once the display is asleep: nothing, not even an end.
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

    func testNothingIsAnimatedWhileTheDisplayIsAsleep() async throws {
        let window = makeWindow(), fader = WindowFader()
        var ends = 0, animations = 0, asked: [NSWindow] = []
        WindowFader.animate = { _, _ in animations += 1 }
        WindowFader.isDisplayAsleep = { asked.append($0); return true }
        fader.fade(window, to: 1, duration: 0.1, timing: .easeOut) {
            XCTAssertEqual(window.alphaValue, 1)
            ends += 1
        }
        XCTAssertEqual(ends, 1)
        XCTAssertEqual(animations, 0)
        XCTAssertEqual(asked, [window])
        window.alphaValue = 0.5
        try await waitUntilChecked()
        XCTAssertEqual(ends, 1)
        XCTAssertEqual(window.alphaValue, 0.5)
    }

    /// The display goes to sleep during a fade, and another one follows.
    func testFadeOnASleepingDisplayReplacesTheOneThatStalled() async throws {
        let window = makeWindow(), fader = WindowFader()
        var ends: [String] = [], endOfAnimation: (() -> Void)?
        WindowFader.animate = { _, completion in endOfAnimation = completion }
        fader.fade(window, to: 1, duration: 0.1, timing: .easeOut) { ends.append("in") }
        WindowFader.isDisplayAsleep = { _ in true }
        fader.fade(window, to: 0, duration: 0.1, timing: .easeIn) { ends.append("out") }
        endOfAnimation?()
        try await waitUntilChecked()
        XCTAssertEqual(ends, ["out"])
        XCTAssertEqual(window.alphaValue, 0)
    }

    func testAppKitGetsTheDurationAndTiming() {
        for (duration, timing) in [(0.3, CAMediaTimingFunctionName.easeOut), (0.16, .easeIn), (0.1, .linear)] {
            let window = RecordingWindow()
            WindowFader.animateWithAppKit(.init(window: window, alpha: 0.5, duration: duration, timing: timing)) {}
            XCTAssertEqual(window.durations, [duration])
            XCTAssertEqual(window.timings, [CAMediaTimingFunction(name: timing)])
            XCTAssertEqual(window.alphaValue, 0.5)
        }
    }

    func testAppKitAnimatesUnlessReplaced() {
        let window = RecordingWindow()
        originalAnimate(.init(window: window, alpha: 0.5, duration: 0.2, timing: .easeOut)) {}
        XCTAssertEqual(window.durations, [0.2])
    }

    // MARK: - Displays

    func testDisplayIsAsleepIfTheOneOfTheWindowOrTheMainOneIs() {
        let main: CGDirectDisplayID = 1, other: CGDirectDisplayID = 2
        let cases: [(windowOn: CGDirectDisplayID?, asleep: Set<CGDirectDisplayID>, expected: Bool)] = [
            (other, [], false),
            // Mirrored displays can be reported like this.
            (other, [main], true),
            (other, [other], true),
            (other, [main, other], true),
            (main, [], false),
            (main, [main], true),
            (main, [other], false),
            // On none of them.
            (nil, [], false),
            (nil, [main], true),
            (nil, [other], false),
        ]
        for item in cases {
            let window = WindowOnDisplay(item.windowOn)
            XCTAssertEqual(
                WindowFader.displayIsAsleep(of: window, main: main, isAsleep: item.asleep.contains), item.expected, "\(item)"
            )
        }
    }

    /// What the app passes on, without asking for the state of a real display.
    func testAsksTheSystemAboutTheMainDisplay() {
        var asked: [CGDirectDisplayID] = []
        XCTAssertFalse(WindowFader.displayIsAsleep(of: WindowOnDisplay(nil)) { asked.append($0); return false })
        XCTAssertEqual(asked, [CGMainDisplayID()])
        // The system has no such display, and says so with an error, which counts as asleep.
        XCTAssertTrue(originalIsDisplayAsleep(WindowOnDisplay(0xFFFF_FFF0)))
    }

    // MARK: - The app's windows

    func testWindowsAppearAndCloseAtOnceWhileTheDisplayIsAsleep() throws {
        let windows = try makeWindows()
        defer { windows.forEach { $0.window.orderOut(nil) } }
        WindowFader.isDisplayAsleep = { _ in true }
        WindowFader.animate = { _, _ in XCTFail("must not animate") }
        for item in windows {
            for _ in 1...2 {
                item.show()
                XCTAssertTrue(item.window.isVisible, item.name)
                XCTAssertEqual(item.window.alphaValue, 1, item.name)
                item.hide?()
                XCTAssertEqual(item.window.isVisible, item.hide == nil, item.name)
            }
        }
    }

    func testStalledWindowsAppearAndClose() async throws { try await checkStalledWindows() }

    func testStalledWindowsAppearAndCloseWithReduceMotion() async throws {
        reduceMotion = true
        try await checkStalledWindows()
    }

    private func checkStalledWindows() async throws {
        let windows = try makeWindows()
        defer { windows.forEach { $0.window.orderOut(nil) } }
        // The guide does not fade with Reduce Motion.
        func fades(_ item: Item) -> Bool { !(reduceMotion && item.name == "guide") }
        for item in windows {
            item.show()
            XCTAssertTrue(item.window.isVisible, item.name)
            XCTAssertEqual(item.window.alphaValue, fades(item) ? 0 : 1, item.name)
        }
        try await waitUntilChecked()
        for item in windows {
            XCTAssertTrue(item.window.isVisible, item.name)
            XCTAssertEqual(item.window.alphaValue, 1, item.name)
        }

        for item in windows { item.hide?() }
        for item in windows {
            XCTAssertEqual(item.window.isVisible, fades(item), "\(item.name) must get time to fade out")
        }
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

    func testFadesLookTheSameAsBefore() throws { try checkFades() }

    func testFadesLookTheSameAsBeforeWithReduceMotion() throws {
        reduceMotion = true
        try checkFades()
    }

    private func checkFades() throws {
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
        ] + (reduceMotion ? [] : ["0.0 to 1.0 in 0.12 easeOut", "1.0 to 0.0 in 0.2 easeIn"]) + [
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

/// Keeps what AppKit would animate with, and animates nothing.
private final class RecordingWindow: NSPanel {
    private(set) var durations: [TimeInterval] = []
    private(set) var timings: [CAMediaTimingFunction?] = []

    convenience init() {
        self.init(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
    }

    override func animator() -> Self {
        durations.append(NSAnimationContext.current.duration)
        timings.append(NSAnimationContext.current.timingFunction)
        return self
    }
}

private final class WindowOnDisplay: NSPanel {
    private var display: Display?

    convenience init(_ id: CGDirectDisplayID?) {
        self.init(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        display = id.map(Display.init)
    }

    override var screen: NSScreen? { display }

    private final class Display: NSScreen {
        private let id: CGDirectDisplayID
        init(id: CGDirectDisplayID) {
            self.id = id
            super.init()
        }
        override var deviceDescription: [NSDeviceDescriptionKey: Any] {
            [NSDeviceDescriptionKey("NSScreenNumber"): NSNumber(value: id)]
        }
    }
}
