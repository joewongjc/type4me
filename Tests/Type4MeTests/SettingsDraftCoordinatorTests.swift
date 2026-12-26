import SwiftUI
import XCTest
@testable import Type4Me

@MainActor
final class SettingsDraftCoordinatorTests: XCTestCase {
    func testCleanParticipantsDoNotBlockNavigation() {
        let coordinator = SettingsDraftCoordinator()
        coordinator.register(.modes, isDirty: { false }, save: { false }, discard: {})

        XCTAssertFalse(coordinator.hasUnsavedChanges)
        XCTAssertTrue(coordinator.saveAll())
    }

    func testSaveOnlyRunsDirtyParticipants() {
        let coordinator = SettingsDraftCoordinator()
        var saveCount = 0
        coordinator.register(
            .modes,
            isDirty: { true },
            save: {
                saveCount += 1
                return true
            },
            discard: {}
        )
        coordinator.register(
            .asrCredentials,
            isDirty: { false },
            save: {
                XCTFail("Clean participant should not be saved")
                return false
            },
            discard: {}
        )

        XCTAssertTrue(coordinator.hasUnsavedChanges)
        XCTAssertTrue(coordinator.saveAll())
        XCTAssertEqual(saveCount, 1)
    }

    func testSaveFailureKeepsTransitionBlocked() {
        let coordinator = SettingsDraftCoordinator()
        coordinator.register(.llmCredentials, isDirty: { true }, save: { false }, discard: {})

        XCTAssertFalse(coordinator.saveAll())
        XCTAssertTrue(coordinator.hasUnsavedChanges)
    }

    func testDiscardRunsDirtyParticipantsAndUnregisterRemovesThem() {
        let coordinator = SettingsDraftCoordinator()
        var dirty = true
        var discardCount = 0
        let registration = coordinator.register(
            .modes,
            isDirty: { dirty },
            save: { true },
            discard: {
                dirty = false
                discardCount += 1
            }
        )

        coordinator.discardAll()

        XCTAssertEqual(discardCount, 1)
        XCTAssertFalse(coordinator.hasUnsavedChanges)
        coordinator.unregister(registration)
        XCTAssertTrue(coordinator.saveAll())
    }

    func testReRegisterParticipantOverridesPreviousClosures() {
        let coordinator = SettingsDraftCoordinator()
        var savedProvider: String?

        // Initial registration for OpenAI
        coordinator.register(
            .llmCredentials,
            isDirty: { true },
            save: {
                savedProvider = "openai"
                return true
            },
            discard: {}
        )

        // Re-registration when switching to Gemini
        coordinator.register(
            .llmCredentials,
            isDirty: { true },
            save: {
                savedProvider = "gemini"
                return true
            },
            discard: {}
        )

        XCTAssertTrue(coordinator.hasUnsavedChanges)
        XCTAssertTrue(coordinator.saveAll())
        XCTAssertEqual(savedProvider, "gemini", "Re-registering participant must override the previous save closure")
    }

    func testUnregisteringAReplacedParticipantKeepsTheNewOne() {
        let coordinator = SettingsDraftCoordinator()
        let old = coordinator.register(.asrCredentials, isDirty: { false }, save: { true }, discard: {})
        let new = coordinator.register(.asrCredentials, isDirty: { true }, save: { true }, discard: {})

        coordinator.unregister(old)
        XCTAssertTrue(coordinator.hasUnsavedChanges)
        coordinator.unregister(nil)
        XCTAssertTrue(coordinator.hasUnsavedChanges)
        coordinator.unregister(new)
        XCTAssertFalse(coordinator.hasUnsavedChanges)
    }

    /// The same with the order in which SwiftUI really calls the pages.
    func testUnsavedChangesAreKnownAfterSwitchingProviders() {
        let coordinator = SettingsDraftCoordinator()
        let host = NSHostingView(rootView: Page(coordinator: coordinator, provider: 1).id(1))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 50, height: 50), styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        for provider in 1...4 {
            host.rootView = Page(coordinator: coordinator, provider: provider).id(provider)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            XCTAssertTrue(coordinator.hasUnsavedChanges, "on page \(provider)")
        }
        XCTAssertFalse(window.isVisible)
    }

    /// Registers like the provider pages.
    private struct Page: View {
        let coordinator: SettingsDraftCoordinator
        let provider: Int
        @State private var registration: SettingsDraftCoordinator.Registration?

        var body: some View {
            Text("\(provider)")
                .onAppear {
                    registration = coordinator.register(.asrCredentials, isDirty: { true }, save: { true }, discard: {})
                }
                .onDisappear { coordinator.unregister(registration) }
        }
    }

    // MARK: - Quitting for an update

    func testTheAppIsBusyForAnUpdateWithUnsavedSettingsOrAnOpenSheet() {
        _ = NSApplication.shared
        let app = AppDelegate()
        XCTAssertFalse(app.appUpdater.isBusy())

        var dirty = true
        let registration = SettingsDraftCoordinator.shared.register(.modes, isDirty: { dirty }, save: { true }, discard: {})
        defer { SettingsDraftCoordinator.shared.unregister(registration) }
        XCTAssertTrue(app.appUpdater.isBusy())
        dirty = false
        XCTAssertFalse(app.appUpdater.isBusy())

        // Never shown.
        let window = WindowWithSheet(contentRect: .init(x: 0, y: 0, width: 50, height: 50), styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.fakeSheet = NSWindow()
        XCTAssertTrue(app.appUpdater.isBusy())
        window.fakeSheet = nil
        XCTAssertFalse(app.appUpdater.isBusy())

        HistoryStore.shared.oldestUnsavedWrite.withLock { $0 = .now }
        XCTAssertTrue(app.appUpdater.isBusy())
        HistoryStore.shared.oldestUnsavedWrite.withLock { $0 = nil }
        XCTAssertFalse(app.appUpdater.isBusy())

        app.appState.barPhase = .recording
        XCTAssertTrue(app.appUpdater.isBusy())
    }

    private final class WindowWithSheet: NSWindow {
        var fakeSheet: NSWindow?
        override var attachedSheet: NSWindow? { fakeSheet }
    }
}
