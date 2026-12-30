import XCTest
@testable import Type4Me
import Type4MeReviseCore

@MainActor
final class AppStateTests: XCTestCase {

    private func makeDefaults() -> UserDefaults {
        let suite = "Type4MeTests.AppState.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    func testFreshInstallStartsInQuickMode() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("type4me-fresh-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }

        let appState = AppState(modeStorage: ModeStorage(fileURL: url), userDefaults: makeDefaults())

        XCTAssertEqual(appState.currentMode.id, ProcessingMode.directId)
    }

    func testExistingInstallWithoutSelectionPreservesLegacySmartModeStartup() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("type4me-existing-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let storage = ModeStorage(fileURL: url)
        try storage.save([.direct, .smartDirect])

        let appState = AppState(modeStorage: storage, userDefaults: makeDefaults())

        XCTAssertEqual(appState.currentMode.id, ProcessingMode.smartDirectId)
    }

    func testRecordingSelectionPersistsAndRestoresLastValidMode() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("type4me-selection-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let storage = ModeStorage(fileURL: url)
        try storage.save(ProcessingMode.defaults)
        let defaults = makeDefaults()
        let first = AppState(modeStorage: storage, userDefaults: defaults)

        first.selectModeForRecording(.intelliSense)
        let restored = AppState(modeStorage: storage, userDefaults: defaults)

        XCTAssertEqual(restored.currentMode.id, ProcessingMode.intelliSenseId)
    }

    func testStartRecordingTransitionsToPreparing() {
        let appState = AppState()
        appState.startRecording()

        XCTAssertEqual(appState.barPhase, .preparing)
    }

    func testStopRecordingIgnoredWhenNotRecording() {
        let appState = AppState()
        appState.currentMode = .smartDirect
        appState.cancel()

        appState.stopRecording()

        XCTAssertEqual(appState.barPhase, .hidden)
    }

    func testStopRecordingCancelsWhenPreparing() {
        let appState = AppState()
        appState.startRecording()

        appState.stopRecording()

        XCTAssertEqual(appState.barPhase, .hidden)
    }

    func testStopRecordingTransitionsToProcessingWhenRecording() {
        let appState = AppState()
        appState.currentMode = .smartDirect
        appState.startRecording()
        appState.recordingFinishHint = RecordingFinishHint(
            waitsForFullAudioRecognition: false,
            performsCalibration: false,
            runsLLM: true,
            shortTextExemption: 0
        )
        appState.markRecordingReady()

        appState.stopRecording()

        XCTAssertEqual(appState.barPhase, .processing)
        XCTAssertEqual(appState.effectiveProcessingLabel, appState.currentMode.processingLabel)
    }

    func testStopRecordingEntersProcessingImmediatelyWhenQuickFinishExpected() {
        let appState = AppState()
        appState.currentMode = .direct
        appState.startRecording()
        appState.markRecordingReady()

        appState.stopRecording()

        XCTAssertEqual(appState.barPhase, .processing)
        XCTAssertNil(appState.processingLabelOverride)
        XCTAssertTrue(appState.usesFinishingLabel)
        XCTAssertEqual(appState.effectiveProcessingLabel, L("识别中", "Recognizing"))
    }

    func testStopRecordingBatchRecognitionEntersProcessingDirectly() {
        let appState = AppState()
        appState.currentMode = .direct
        appState.startRecording()
        appState.recordingFinishHint = RecordingFinishHint(
            waitsForFullAudioRecognition: true,
            performsCalibration: false,
            runsLLM: false,
            shortTextExemption: 0
        )
        appState.markRecordingReady()

        appState.stopRecording()

        XCTAssertEqual(appState.barPhase, .processing)
        XCTAssertTrue(appState.usesFinishingLabel)
        XCTAssertEqual(appState.effectiveProcessingLabel, L("识别中", "Recognizing"))
    }

    func testStopRecordingShortTextExemptionShowsRecognizing() {
        let appState = AppState()
        appState.currentMode = .smartDirect
        appState.startRecording()
        appState.recordingFinishHint = RecordingFinishHint(
            waitsForFullAudioRecognition: false,
            performsCalibration: false,
            runsLLM: true,
            shortTextExemption: 10
        )
        appState.markRecordingReady()
        appState.appendSegment("短文本", isConfirmed: true)

        appState.stopRecording()

        XCTAssertEqual(appState.barPhase, .processing)
        XCTAssertTrue(appState.usesFinishingLabel)
    }

    func testQuickFinishWithCalibrationShowsCalibratingImmediately() {
        let appState = AppState()
        appState.currentMode = .direct
        appState.startRecording()
        appState.recordingFinishHint = RecordingFinishHint(
            waitsForFullAudioRecognition: false,
            performsCalibration: true,
            runsLLM: false,
            shortTextExemption: 0
        )
        appState.markRecordingReady()
        appState.stopRecording()

        XCTAssertEqual(appState.barPhase, .processing)
        XCTAssertTrue(appState.usesFinishingLabel)
        XCTAssertEqual(appState.effectiveProcessingLabel, L("校准中", "Calibrating"))
    }

    func testQuickProcessingDismissesImmediatelyAfterOutput() {
        let appState = AppState()
        appState.currentMode = .direct
        appState.startRecording()
        appState.markRecordingReady()
        appState.stopRecording()
        XCTAssertEqual(appState.barPhase, .processing)

        var hideStyle: FloatingBarHideStyle?
        appState.onHidePanel = { style in hideStyle = style }

        appState.finalize(text: "最终出字", outcome: .inserted)

        XCTAssertEqual(appState.barPhase, .hidden)
        XCTAssertEqual(hideStyle, .output)
        XCTAssertEqual(appState.transcriptionText, "最终出字")
    }

    func testProcessingDismissesImmediatelyAfterOutput() {
        let appState = AppState()
        appState.barPhase = .processing

        var hideStyle: FloatingBarHideStyle?
        appState.onHidePanel = { style in hideStyle = style }

        appState.finalize(text: "最终出字", outcome: .inserted)

        XCTAssertEqual(appState.barPhase, .hidden)
        XCTAssertEqual(hideStyle, .output)
    }

    func testHidePanelOrderingPreservesStateDuringExitSnapshot() {
        let appState = AppState()
        appState.barPhase = .finishing
        appState.appendSegment("正在退场", isConfirmed: true)

        var observedPhaseDuringHide: FloatingBarPhase?
        var observedSegmentsDuringHide: [TranscriptionSegment] = []
        appState.onHidePanel = { _ in
            observedPhaseDuringHide = appState.barPhase
            observedSegmentsDuringHide = appState.segments
        }

        appState.finalize(text: "正在退场", outcome: .inserted)

        XCTAssertEqual(observedPhaseDuringHide, .finishing)
        XCTAssertEqual(observedSegmentsDuringHide.map(\.text).joined(), "正在退场")
        XCTAssertEqual(appState.barPhase, .hidden)
    }

    func testStopRecordingMaxDuration() {
        let appState = AppState()
        appState.currentMode = .direct
        appState.startRecording()
        appState.markRecordingReady()

        appState.stopRecording(reason: .maxDuration)

        XCTAssertEqual(appState.barPhase, .processing)
        XCTAssertEqual(appState.processingLabelOverride, L("已达最大时长", "Max duration reached"))
    }

    func testLanguageSwitchUpdatesEffectiveProcessingLabel() {
        let appState = AppState()
        appState.usesFinishingLabel = true
        appState.finishingLabel = .recognizing

        UserDefaults.standard.set("en", forKey: "tf_language")
        defer { UserDefaults.standard.removeObject(forKey: "tf_language") }

        XCTAssertEqual(appState.effectiveProcessingLabel, "Recognizing")

        UserDefaults.standard.set("zh", forKey: "tf_language")
        XCTAssertEqual(appState.effectiveProcessingLabel, "识别中")
    }

    func testTransientNotificationPreemptsDirectHide() {
        let appState = AppState()
        appState.barPhase = .finishing
        appState.showTransientNotification("麦克风已切换")

        appState.finalize(text: "完成文本", outcome: .inserted)

        XCTAssertEqual(appState.barPhase, .done)
        XCTAssertEqual(appState.feedbackMessage, "麦克风已切换")
    }

    func testStopRecordingManualInputEntersProcessingDirectly() {
        let appState = AppState()
        appState.currentMode = .smartDirect
        appState.startRecording(showsPanel: false)
        XCTAssertEqual(appState.barPhase, .preparing)

        appState.stopRecording(reason: .manualInput)

        XCTAssertEqual(appState.barPhase, .processing)
        XCTAssertFalse(appState.usesFinishingLabel)
        XCTAssertEqual(appState.effectiveProcessingLabel, appState.currentMode.processingLabel)
    }

    func testStopRecordingManualInputIgnoredWhenHidden() {
        let appState = AppState()
        appState.currentMode = .smartDirect
        XCTAssertEqual(appState.barPhase, .hidden)

        appState.stopRecording(reason: .manualInput)

        XCTAssertEqual(appState.barPhase, .hidden)
    }

    func testCrossModeFinishUpdatesFinishHintAndEntersProcessing() {
        let appState = AppState()
        appState.currentMode = .direct
        appState.startRecording()
        appState.markRecordingReady()

        // Cross-mode finish switches to smartDirect (which runs LLM)
        appState.currentMode = .smartDirect
        appState.updateFinishHint(for: .smartDirect)

        appState.stopRecording()

        XCTAssertEqual(appState.barPhase, .processing)
        XCTAssertEqual(appState.effectiveProcessingLabel, appState.currentMode.processingLabel)
    }

    func testEnterProcessingSwitchesFinishingToProcessingForLLM() {
        let appState = AppState()
        appState.currentMode = .smartDirect
        appState.barPhase = .finishing

        appState.showProcessing()

        XCTAssertEqual(appState.barPhase, .processing)
        XCTAssertFalse(appState.usesFinishingLabel)
        XCTAssertEqual(appState.effectiveProcessingLabel, appState.currentMode.processingLabel)
    }

    func testShowRecoveryDisplaysPartialTextAndStatus() {
        let appState = AppState()

        appState.showRecovery(
            text: "已经识别的文字",
            message: "连接中断，已保留当前文字，正在用整段录音重试"
        )

        XCTAssertEqual(appState.barPhase, .recovering)
        XCTAssertEqual(appState.transcriptionText, "已经识别的文字")
        XCTAssertEqual(appState.effectiveProcessingLabel, "连接中断，已保留当前文字，正在用整段录音重试")
    }

    func testRecoveryPromptKeepsPartialTextVisible() {
        let appState = AppState()
        appState.showRecovery(
            text: "已经识别的文字",
            message: "连接中断，已保留当前文字，正在用整段录音重试"
        )

        appState.showRecoveryPrompt(
            text: "已经识别的文字",
            message: "正在恢复上一次识别。继续按下将打断当前恢复并重新开始录音。"
        )

        XCTAssertEqual(appState.barPhase, .recovering)
        XCTAssertEqual(appState.transcriptionText, "已经识别的文字")
        XCTAssertEqual(appState.effectiveProcessingLabel, "正在恢复上一次识别。继续按下将打断当前恢复并重新开始录音。")
    }

    func testRecoveryResultPinsTranscriptPopup() {
        let appState = AppState()

        appState.showRecoveryResult(text: "完整识别文字", message: "已恢复完整识别")

        XCTAssertEqual(appState.barPhase, .done)
        XCTAssertEqual(appState.transcriptionText, "完整识别文字")
        XCTAssertTrue(appState.pinsTranscriptPopup)
    }

    func testStaticRecordingVisualKeepsHostPanelAliveForLivePreferenceChanges() {
        let previousStyle = UserDefaults.standard.string(forKey: RecordingVisualStyle.storageKey)
        UserDefaults.standard.set(RecordingVisualStyle.staticGlass.rawValue, forKey: RecordingVisualStyle.storageKey)
        defer {
            if let previousStyle {
                UserDefaults.standard.set(previousStyle, forKey: RecordingVisualStyle.storageKey)
            } else {
                UserDefaults.standard.removeObject(forKey: RecordingVisualStyle.storageKey)
            }
        }

        let appState = AppState()
        var showCount = 0
        var hideCount = 0
        appState.onShowPanel = { showCount += 1 }
        appState.onHidePanel = { _ in hideCount += 1 }

        appState.startRecording()
        appState.markRecordingReady()

        XCTAssertEqual(appState.barPhase, .recording)
        XCTAssertEqual(showCount, 1)
        XCTAssertEqual(hideCount, 0)

        appState.stopRecording()

        XCTAssertEqual(appState.barPhase, .processing)
        XCTAssertEqual(showCount, 2)
        XCTAssertEqual(hideCount, 0)
    }

    func testRecordingVisualStylesInclude11LiquidGlassPresets() {
        XCTAssertEqual(RecordingVisualStyle.allCases.count, 11)
        XCTAssertEqual(RecordingVisualStyle.defaultValue, "siri")
        XCTAssertTrue(RecordingVisualStyle.allCases.contains(.siri))
        XCTAssertTrue(RecordingVisualStyle.allCases.contains(.blueDrop))
        XCTAssertTrue(RecordingVisualStyle.allCases.contains(.chromaticMetal))
        XCTAssertTrue(RecordingVisualStyle.allCases.contains(.frost))
        XCTAssertTrue(RecordingVisualStyle.allCases.contains(.opal))
        XCTAssertTrue(RecordingVisualStyle.allCases.contains(.voiceWave))
        XCTAssertTrue(RecordingVisualStyle.allCases.contains(.violetEmber))
        XCTAssertTrue(RecordingVisualStyle.allCases.contains(.aurora))
        XCTAssertTrue(RecordingVisualStyle.allCases.contains(.chrome))
        XCTAssertTrue(RecordingVisualStyle.allCases.contains(.spectrum))
        XCTAssertTrue(RecordingVisualStyle.allCases.contains(.staticGlass))

        XCTAssertFalse(RecordingVisualStyle.staticGlass.isAnimated)
        XCTAssertTrue(RecordingVisualStyle.siri.isAnimated)
        XCTAssertTrue(RecordingVisualStyle.blueDrop.isAnimated)
    }

    func testRecordingVisualStyleMigrationFromLegacySchema() {
        let suite = "Type4MeTests.VisualMigration.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        // 1. classic -> siri
        defaults.set(0, forKey: RecordingVisualStyle.schemaVersionKey)
        defaults.set("classic", forKey: RecordingVisualStyle.storageKey)
        RecordingVisualStyle.migrateLegacyPreferenceIfNeeded(userDefaults: defaults)
        XCTAssertEqual(defaults.string(forKey: RecordingVisualStyle.storageKey), RecordingVisualStyle.siri.rawValue)
        XCTAssertEqual(defaults.integer(forKey: RecordingVisualStyle.schemaVersionKey), 2)

        // 2. dual -> voiceWave
        defaults.set(0, forKey: RecordingVisualStyle.schemaVersionKey)
        defaults.set("dual", forKey: RecordingVisualStyle.storageKey)
        RecordingVisualStyle.migrateLegacyPreferenceIfNeeded(userDefaults: defaults)
        XCTAssertEqual(defaults.string(forKey: RecordingVisualStyle.storageKey), RecordingVisualStyle.voiceWave.rawValue)

        // 3. timeline -> spectrum
        defaults.set(0, forKey: RecordingVisualStyle.schemaVersionKey)
        defaults.set("timeline", forKey: RecordingVisualStyle.storageKey)
        RecordingVisualStyle.migrateLegacyPreferenceIfNeeded(userDefaults: defaults)
        XCTAssertEqual(defaults.string(forKey: RecordingVisualStyle.storageKey), RecordingVisualStyle.spectrum.rawValue)

        // 4. effectless -> static
        defaults.set(0, forKey: RecordingVisualStyle.schemaVersionKey)
        defaults.set("effectless", forKey: RecordingVisualStyle.storageKey)
        RecordingVisualStyle.migrateLegacyPreferenceIfNeeded(userDefaults: defaults)
        XCTAssertEqual(defaults.string(forKey: RecordingVisualStyle.storageKey), RecordingVisualStyle.staticGlass.rawValue)

        // 5. hidden -> static
        defaults.set(0, forKey: RecordingVisualStyle.schemaVersionKey)
        defaults.set("hidden", forKey: RecordingVisualStyle.storageKey)
        RecordingVisualStyle.migrateLegacyPreferenceIfNeeded(userDefaults: defaults)
        XCTAssertEqual(defaults.string(forKey: RecordingVisualStyle.storageKey), RecordingVisualStyle.staticGlass.rawValue)

        // 6. Schema 2 does not overwrite user changes
        defaults.set("chrome", forKey: RecordingVisualStyle.storageKey)
        RecordingVisualStyle.migrateLegacyPreferenceIfNeeded(userDefaults: defaults)
        XCTAssertEqual(defaults.string(forKey: RecordingVisualStyle.storageKey), "chrome")
    }

    func testFloatingIndicatorDesignDimensionsMatchSpecification() {
        XCTAssertEqual(TF.barHeight, 55)
        XCTAssertEqual(TF.barWidthCompact, 180)
        XCTAssertEqual(TF.barWidth, 400)
        XCTAssertEqual(TF.floatingPanelShadowInset, 8)
        XCTAssertEqual(TF.recordingFinishControlSize, 45)
        XCTAssertEqual(TF.recordingCancelControlSize, 35)
        XCTAssertEqual(TF.recordingLeadingInset, 5)
        XCTAssertEqual(TF.recordingTrailingInset, 10)
        XCTAssertEqual(TF.recordingEdgeInset, 10)
        XCTAssertEqual(TF.recordingTooltipGap, 5)
        XCTAssertEqual(TF.transcriptPopupWidth, 350)
        XCTAssertEqual(TF.transcriptPopupMaxHeight, 120)
        XCTAssertEqual(TF.transcriptPopupCorner, TF.cornerLG)
        XCTAssertEqual(TF.transcriptPopupGap, 10)
    }

    func testFloatingPanelLayoutTracksOnlyVisibleBounds() {
        XCTAssertEqual(FloatingBarPanelLayout.hidden.panelSize, NSSize(width: 1, height: 1))

        let shortBar = FloatingBarPanelLayout(
            contentSize: NSSize(width: TF.barWidthCompact, height: TF.barHeight)
        )
        XCTAssertEqual(shortBar.panelSize, NSSize(width: 196, height: 71))
        XCTAssertEqual(
            FloatingBarPanelLayout.fallback(for: .compact, showsLiveTranscript: false).panelSize,
            NSSize(width: 196, height: 40)
        )
        XCTAssertEqual(
            FloatingBarPanelLayout.fallback(for: .compact, showsLiveTranscript: true).panelSize,
            NSSize(width: 196, height: 64)
        )

        let fullBar = FloatingBarPanelLayout(
            contentSize: NSSize(width: TF.barWidth, height: TF.barHeight)
        )
        XCTAssertEqual(fullBar.panelSize, NSSize(width: 416, height: 71))

        let transcript = FloatingBarPanelLayout(
            contentSize: NSSize(
                width: TF.transcriptPopupWidth,
                height: TF.barHeight + TF.transcriptPopupGap + 60
            )
        )
        XCTAssertEqual(transcript.panelSize, NSSize(width: 366, height: 141))

        let action = FloatingBarPanelLayout(
            contentSize: NSSize(width: TF.barWidthCompact, height: TF.barHeight + 5 + 35),
            horizontalOverflow: 60
        )
        XCTAssertEqual(action.panelSize, NSSize(width: 316, height: 111))
    }

    func testFloatingPanelKeepsCapsulePositionWhenOverlayResizesPanel() {
        let visibleFrame = NSRect(x: 100, y: 50, width: 1000, height: 800)
        let capsuleSize = NSSize(width: TF.barWidthCompact, height: TF.barHeight)

        // Hovering a control adds a tooltip whose bubble overflows the capsule by
        // a fractional amount. The capsule is centered in the panel, so its left
        // edge must not move as the panel grows around it.
        let overflows: [CGFloat] = [0, 12.5, 37.25, 60, 73.9]
        let capsuleOrigins: [CGFloat] = overflows.map { overflow in
            let layout = FloatingBarPanelLayout(
                contentSize: capsuleSize,
                horizontalOverflow: overflow,
                capsuleSize: capsuleSize
            )
            let size = layout.panelSize
            XCTAssertEqual(size.width.truncatingRemainder(dividingBy: 2), 0, "panel width must stay even")

            let frame = FloatingBarPanel.bottomCenteredFrame(size: size, visibleFrame: visibleFrame)
            return frame.minX + (size.width - capsuleSize.width) / 2
        }

        for origin in capsuleOrigins {
            XCTAssertEqual(origin, capsuleOrigins[0], accuracy: 0.001)
        }
    }

    func testFloatingPanelFrameKeepsBarBottomCentered() {
        let visibleFrame = NSRect(x: 100, y: 50, width: 1000, height: 800)
        let frame = FloatingBarPanel.bottomCenteredFrame(
            size: NSSize(width: 180, height: 55),
            visibleFrame: visibleFrame
        )

        XCTAssertEqual(frame.midX, visibleFrame.midX)
        XCTAssertEqual(
            frame.minY + TF.floatingPanelShadowInset,
            visibleFrame.minY + TF.barBottomOffset
        )

        let expandedFrame = FloatingBarPanel.bottomCenteredFrame(
            size: NSSize(width: 400, height: 185),
            visibleFrame: visibleFrame
        )
        XCTAssertEqual(expandedFrame.minY, frame.minY)
    }

    func testRecordingActionHintsAreCenteredOverTheirControls() {
        let width: CGFloat = 180
        let finishOffset = recordingActionHorizontalOffset(
            .finish,
            capsuleWidth: width,
            usesCompactLayout: false
        )
        let cancelOffset = recordingActionHorizontalOffset(
            .cancel,
            capsuleWidth: width,
            usesCompactLayout: false
        )

        XCTAssertEqual(width / 2 + finishOffset, TF.recordingLeadingInset + TF.recordingFinishControlSize / 2)
        XCTAssertEqual(width / 2 + cancelOffset, width - TF.recordingTrailingInset - TF.recordingCancelControlSize / 2)
        XCTAssertEqual(
            width / 2 + recordingActionHorizontalOffset(.finish, capsuleWidth: width, usesCompactLayout: true),
            16
        )
        XCTAssertEqual(
            width / 2 + recordingActionHorizontalOffset(.cancel, capsuleWidth: width, usesCompactLayout: true),
            width - 16
        )
    }

    func testFloatingPanelControllerEnablesMouseOnlyForVisibleContent() async throws {
        let appState = AppState()
        let controller = FloatingBarController(state: appState)
        // This test injects layouts directly; detach the live SwiftUI reporter.
        controller.panel.contentView = nil
        appState.barPhase = .recording

        let visibleLayout = FloatingBarPanelLayout(
            contentSize: NSSize(width: TF.barWidthCompact, height: TF.barHeight),
            capsuleSize: NSSize(width: TF.barWidthCompact, height: TF.barHeight)
        )
        controller.updatePanelLayout(visibleLayout)
        XCTAssertFalse(controller.panel.ignoresMouseEvents)
        XCTAssertEqual(controller.panel.frame.size, visibleLayout.panelSize)
        XCTAssertFalse(controller.panel.hasShadow)

        let previewLayout = FloatingBarPanelLayout(
            contentSize: NSSize(
                width: TF.transcriptPopupWidth,
                height: TF.barHeight + TF.transcriptPopupGap + TF.transcriptPopupMaxHeight
            ),
            capsuleSize: NSSize(width: TF.barWidthCompact, height: TF.barHeight)
        )
        controller.updatePanelLayout(previewLayout)
        XCTAssertEqual(controller.panel.frame.size, previewLayout.panelSize)

        controller.panel.alphaValue = 0
        controller.panel.orderFrontRegardless()
        defer { controller.panel.orderOut(nil) }

        controller.updatePanelLayout(visibleLayout)
        XCTAssertEqual(controller.panel.frame.size, visibleLayout.panelSize)

        let wideCapsuleLayout = FloatingBarPanelLayout(
            contentSize: NSSize(
                width: TF.barWidth,
                height: TF.barHeight + TF.transcriptPopupGap + TF.transcriptPopupMaxHeight
            ),
            capsuleSize: NSSize(width: TF.barWidth, height: TF.barHeight)
        )
        controller.updatePanelLayout(wideCapsuleLayout)
        XCTAssertEqual(controller.panel.frame.size, wideCapsuleLayout.panelSize)

        let animatedCapsuleLayout = FloatingBarPanelLayout(
            contentSize: visibleLayout.contentSize,
            capsuleSize: visibleLayout.capsuleSize
        )
        controller.updatePanelLayout(animatedCapsuleLayout)
        XCTAssertEqual(
            controller.panel.frame.size,
            NSSize(width: wideCapsuleLayout.panelSize.width, height: animatedCapsuleLayout.panelSize.height)
        )

        try await waitForAnimation("Panel must shrink once the capsule animation is over") {
            controller.panel.frame.size == animatedCapsuleLayout.panelSize
        }

        controller.panel.orderOut(nil)
        appState.barPhase = .hidden
        controller.updatePanelLayout(.hidden)
        XCTAssertTrue(controller.panel.ignoresMouseEvents)
        XCTAssertEqual(controller.panel.frame.size, FloatingBarPanelLayout.hidden.panelSize)
    }

    func testFloatingIndicatorHoverTrackingDoesNotInterceptControls() {
        let panel = FloatingBarPanel(contentRect: NSRect(x: 0, y: 0, width: 432, height: 217))
        let tracker = HoverTrackingNSView(frame: NSRect(x: 0, y: 0, width: 45, height: 45))
        let buttonTarget = FloatingBarButtonNSView(frame: NSRect(x: 0, y: 0, width: 45, height: 45))
        var clickCount = 0
        buttonTarget.onClick = { clickCount += 1 }

        XCTAssertTrue(panel.ignoresMouseEvents)
        panel.ignoresMouseEvents = false
        XCTAssertTrue(panel.acceptsMouseMovedEvents)
        XCTAssertNil(tracker.hitTest(NSPoint(x: 22, y: 22)))
        XCTAssertTrue(buttonTarget.acceptsFirstMouse(for: nil))
        XCTAssertTrue(buttonTarget.hitTest(NSPoint(x: 22, y: 22)) === buttonTarget)

        let downEvent = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 22, y: 22),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        )
        let upEvent = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: NSPoint(x: 22, y: 22),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 0
        )
        buttonTarget.mouseDown(with: try! XCTUnwrap(downEvent))
        XCTAssertEqual(clickCount, 0) // Does not trigger on mouseDown alone
        buttonTarget.mouseUp(with: try! XCTUnwrap(upEvent))
        XCTAssertEqual(clickCount, 1) // Triggers on mouseUp inside bounds

        // Test drag-to-cancel: release outside bounds should not trigger click
        var pressStates: [Bool] = []
        buttonTarget.onPressChanged = { pressStates.append($0) }
        buttonTarget.mouseDown(with: try! XCTUnwrap(downEvent))
        XCTAssertEqual(pressStates.last, true)

        let outsideDragEvent = NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: NSPoint(x: 100, y: 100),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 3,
            clickCount: 1,
            pressure: 1
        )
        buttonTarget.mouseDragged(with: try! XCTUnwrap(outsideDragEvent))
        XCTAssertEqual(pressStates.last, true) // stays pressed during drag across screen

        let outsideUpEvent = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: NSPoint(x: 100, y: 100),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 4,
            clickCount: 1,
            pressure: 0
        )
        buttonTarget.mouseUp(with: try! XCTUnwrap(outsideUpEvent))
        XCTAssertEqual(pressStates.last, false) // unpressed on mouseUp
        XCTAssertEqual(clickCount, 1) // clickCount still 1 (release outside bounds does not trigger click)
    }

    func testFloatingIndicatorActionCallbacksAreForwarded() {
        let appState = AppState()
        var actions: [RecordingControlAction] = []
        appState.onRecordingControlAction = { actions.append($0) }

        appState.performRecordingControlAction(.finish)
        appState.performRecordingControlAction(.cancel)

        XCTAssertEqual(actions, [.finish, .cancel])
    }

    func testDisabledLiveTranscriptOnlyHidesTextWhileRecording() {
        XCTAssertFalse(
            LiveTranscriptDisplayPreference.showsTranscript(
                isEnabled: false,
                phase: .recording
            )
        )
        XCTAssertTrue(
            LiveTranscriptDisplayPreference.showsTranscript(
                isEnabled: false,
                phase: .recovering
            )
        )
        XCTAssertTrue(
            LiveTranscriptDisplayPreference.showsTranscript(
                isEnabled: false,
                phase: .done
            )
        )
    }

    func testEnabledLiveTranscriptShowsTextWhileRecording() {
        XCTAssertTrue(
            LiveTranscriptDisplayPreference.showsTranscript(
                isEnabled: true,
                phase: .recording
            )
        )
    }

    func testSetLiveTranscriptReplacesExistingConfirmedSegments() {
        let appState = AppState()
        appState.setLiveTranscript(
            RecognitionTranscript(
                confirmedSegments: ["我想", "买咖"],
                partialText: "",
                authoritativeText: "我想买咖",
                isFinal: false
            )
        )
        appState.setLiveTranscript(
            RecognitionTranscript(
                confirmedSegments: ["我想", "买咖啡"],
                partialText: "",
                authoritativeText: "我想买咖啡",
                isFinal: false
            )
        )

        XCTAssertEqual(appState.segments.map(\.text), ["我想", "买咖啡"])
        XCTAssertEqual(appState.transcriptionText, "我想买咖啡")
    }

    func testSetLiveTranscriptUsesAuthoritativeFinalTextWhenDifferent() {
        let appState = AppState()
        appState.setLiveTranscript(
            RecognitionTranscript(
                confirmedSegments: ["deep seek"],
                partialText: "",
                authoritativeText: "DeepSeek",
                isFinal: true
            )
        )

        XCTAssertEqual(appState.segments.count, 1)
        XCTAssertEqual(appState.segments.first?.text, "DeepSeek")
        XCTAssertTrue(appState.segments.first?.isConfirmed == true)
    }

    func testSetLiveTranscriptDropsStalePartialUpdates() {
        let appState = AppState()
        appState.setLiveTranscript(
            RecognitionTranscript(
                confirmedSegments: ["new"],
                partialText: "",
                authoritativeText: "new",
                isFinal: false
            )
        )

        appState.setLiveTranscript(
            RecognitionTranscript(
                confirmedSegments: ["old"],
                partialText: "",
                authoritativeText: "old",
                isFinal: false,
                emitTime: ContinuousClock.now - .seconds(1)
            )
        )

        XCTAssertEqual(appState.transcriptionText, "new")
    }

    func testFinalizeShowsClipboardFallbackMessage() {
        let appState = AppState()
        appState.barPhase = .processing

        appState.finalize(text: "测试文本", outcome: .copiedToClipboard)

        XCTAssertEqual(appState.barPhase, .done)
        XCTAssertEqual(appState.feedbackMessage, InjectionOutcome.copiedToClipboard.completionMessage)
        XCTAssertEqual(appState.transcriptionText, "测试文本")
    }

    func testShowErrorDisplaysErrorPhaseAndMessage() {
        let appState = AppState()

        appState.showError("找不到麦克风")

        XCTAssertEqual(appState.barPhase, .error)
        XCTAssertEqual(appState.feedbackMessage, "找不到麦克风")
    }

    func testUnclearDeletionErrorsSayWhatToSayInstead() {
        let previousLanguage = UserDefaults.standard.string(forKey: "tf_language")
        defer { UserDefaults.standard.set(previousLanguage, forKey: "tf_language") }
        let appState = AppState()

        for (language, rejection, message) in [
            ("zh", ReviseRejection.severalParagraphs, "原文有多段，要全删请说「全部删除」"),
            ("en", .severalParagraphs, "To delete all paragraphs, say “delete everything”"),
            ("zh", .unclearDeletion, "请说清要删什么，要全删请说「全部删除」"),
            ("en", .unclearDeletion, "Say what to delete, or “delete everything”"),
        ] {
            UserDefaults.standard.set(language, forKey: "tf_language")
            appState.showReviseError(ReviseFailure(rejection))
            XCTAssertEqual(appState.barPhase, .error)
            XCTAssertEqual(appState.feedbackMessage, message)
            XCTAssertEqual(AppState.reviseErrorDuration(ReviseFailure(rejection)), .seconds(3))
        }
    }

    func testTransientNotificationUsesExistingCompletionPresentationWhenIdle() {
        let appState = AppState()
        var showCount = 0
        appState.onShowPanel = { showCount += 1 }

        appState.showTransientNotification("输入设备已切换至 AirPods Pro")

        XCTAssertEqual(appState.barPhase, .done)
        XCTAssertEqual(appState.feedbackMessage, "输入设备已切换至 AirPods Pro")
        XCTAssertEqual(showCount, 1)
    }

    /// Not a success: the compact bar puts a green checkmark in front of those.
    func testMissingCancelledTextIsShownAsAWarning() {
        let appState = AppState()
        appState.showCancelledTextMissing(keptFirstWords: true)
        XCTAssertEqual(appState.barPhase, .done)
        XCTAssertEqual(appState.feedbackKind, .warning)

        appState.showTransientNotification("输入设备已切换至 AirPods Pro")
        appState.cancel()
        XCTAssertEqual(appState.feedbackMessage, "输入设备已切换至 AirPods Pro")
        XCTAssertEqual(appState.feedbackKind, .standard)
    }

    func testTransientNotificationDefersUntilRecordingEnds() {
        let appState = AppState()
        appState.barPhase = .recording

        appState.showTransientNotification("输入设备已切换至 AirPods Pro")

        XCTAssertEqual(appState.barPhase, .recording)

        appState.cancel()

        XCTAssertEqual(appState.barPhase, .done)
        XCTAssertEqual(appState.feedbackMessage, "输入设备已切换至 AirPods Pro")
    }

    func testDeferredWarningKeepsItsStyleUntilTheNextNotice() {
        let appState = AppState()
        appState.barPhase = .recording
        appState.showTransientNotification("历史还没存上", kind: .warning, delay: .seconds(5))
        appState.cancel()
        XCTAssertEqual(appState.feedbackMessage, "历史还没存上")
        XCTAssertEqual(appState.feedbackKind, .warning)

        appState.showReviseUndone(text: "原文")
        XCTAssertEqual(appState.feedbackKind, .standard)

        appState.barPhase = .hidden
        appState.showTransientNotification("历史已补存")
        XCTAssertEqual(appState.feedbackKind, .standard)
    }

    /// It is given only once, and nothing else says that quitting would lose text.
    func testWaitingHistoryWarningGivesWayOnlyToTheSavedNotice() {
        let appState = AppState()
        appState.barPhase = .recording
        appState.showTransientNotification("输入设备已切换至 AirPods Pro")
        appState.showHistorySaveDelayed()
        appState.showCancelledTextMissing(keptFirstWords: false)
        appState.showTransientNotification("输入设备已切换至 AirPods Pro")
        appState.cancel()
        XCTAssertEqual(appState.barPhase, .done)
        XCTAssertEqual(appState.feedbackMessage, HistoryStore.saveDelayedMessage)
        XCTAssertEqual(appState.feedbackKind, .warning)

        // Once it is on screen, the next notice waits its turn as usual.
        appState.showCancelledTextMissing(keptFirstWords: false)
        appState.cancel()
        XCTAssertNotEqual(appState.feedbackMessage, HistoryStore.saveDelayedMessage)

        appState.barPhase = .recording
        appState.showHistorySaveDelayed()
        appState.showHistorySaved()
        appState.cancel()
        XCTAssertEqual(appState.feedbackMessage, HistoryStore.saveRecoveredMessage)
        XCTAssertEqual(appState.feedbackKind, .standard)

        // The saved notice is an ordinary one: the newest replaces it.
        appState.barPhase = .recording
        appState.showHistorySaved()
        appState.showTransientNotification("输入设备已切换至 AirPods Pro")
        appState.cancel()
        XCTAssertEqual(appState.feedbackMessage, "输入设备已切换至 AirPods Pro")
    }

    func testReconcileCurrentModeKeepsSupportedCustomModeForQuickOnlyProvider() {
        let appState = AppState()
        let customMode = ProcessingMode(
            id: UUID(),
            name: "结构化",
            prompt: "Rewrite {text}",
            isBuiltin: false
        )
        appState.availableModes.append(customMode)
        appState.currentMode = customMode

        appState.reconcileCurrentMode(for: .bailian)

        XCTAssertEqual(appState.currentMode.id, customMode.id)
    }

    func testCrossModeFinishPreferenceDefaultsToDisabled() {
        let suiteName = "CrossModeFinishPreferenceTests.default.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertFalse(CrossModeFinishPreference.isEnabled(userDefaults: defaults))
    }

    func testCrossModeFinishPreferenceReadsChangesImmediately() {
        let suiteName = "CrossModeFinishPreferenceTests.changes.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(true, forKey: CrossModeFinishPreference.storageKey)
        XCTAssertTrue(CrossModeFinishPreference.isEnabled(userDefaults: defaults))

        defaults.set(false, forKey: CrossModeFinishPreference.storageKey)
        XCTAssertFalse(CrossModeFinishPreference.isEnabled(userDefaults: defaults))
    }

    func testCrossModeFinishPreferenceSelectsExpectedProcessingMode() {
        let startingMode = ProcessingMode.direct
        let endingMode = ProcessingMode.smartDirect

        let retainedMode = CrossModeFinishPreference.processingMode(
            startingMode: startingMode,
            endingMode: endingMode,
            isEnabled: false
        )
        XCTAssertEqual(retainedMode.id, startingMode.id)

        let switchedMode = CrossModeFinishPreference.processingMode(
            startingMode: startingMode,
            endingMode: endingMode,
            isEnabled: true
        )
        XCTAssertEqual(switchedMode.id, endingMode.id)
    }

    func testFinalizeShowsNoDestinationMessage() {
        let appState = AppState()
        appState.barPhase = .processing

        appState.finalize(text: "测试文本", outcome: .notInserted)

        XCTAssertEqual(appState.barPhase, .done)
        XCTAssertEqual(appState.feedbackMessage, InjectionOutcome.notInserted.completionMessage)
    }

    func testFinalizeShowsCancelledMessageWhenResultIsNotRetained() {
        let appState = AppState()
        appState.barPhase = .processing

        appState.finalize(text: "测试文本", outcome: .discarded)

        XCTAssertEqual(appState.barPhase, .done)
        XCTAssertEqual(appState.feedbackMessage, InjectionOutcome.discarded.completionMessage)
    }

    func testSuppressedCancellationHidesProcessingUntilItFinalizes() {
        let appState = AppState()
        appState.barPhase = .recording

        appState.stopRecording(suppressProcessingUI: true)

        XCTAssertEqual(appState.barPhase, .hidden)
        XCTAssertNil(appState.processingLabelOverride)

        appState.finalize(text: "原始识别", outcome: .copiedToClipboard)

        XCTAssertEqual(appState.barPhase, .done)
        XCTAssertEqual(appState.feedbackMessage, InjectionOutcome.copiedToClipboard.completionMessage)
    }

    func testEndOfAHiddenCancellationKeepsTheNextRecordingVisible() {
        let appState = AppState()
        appState.barPhase = .recording
        appState.stopRecording(suppressProcessingUI: true)
        appState.startRecording()

        let events: [RecognitionEvent] = [
            .processingResult(text: ""), .completed, .error(AudioCaptureError.converterCreationFailed),
            .finalized(text: "原始识别", injection: .copiedToClipboard, llmFailed: false),
        ]
        for event in events { XCTAssertFalse(appState.accepts(event), "\(event)") }

        let requestID = appState.recordingRequestID
        XCTAssertTrue(appState.accepts(.recordingStarted(requestID: requestID)))
        for event in events { XCTAssertTrue(appState.accepts(event), "\(event)") }
        appState.markRecordingReady(generation: 2)
        XCTAssertEqual(appState.barPhase, .recording)
    }

    /// Pressed, released and pressed again: the first request can still reach the session.
    func testAnswerToAnEarlierRequestIsNotTakenForTheLatest() {
        let appState = AppState()
        appState.startRecording()
        let first = appState.recordingRequestID
        appState.cancel()
        appState.startReviseRecording()

        XCTAssertFalse(appState.accepts(.recordingStarted(requestID: first)))
        XCTAssertFalse(appState.accepts(.startBlocked(requestID: first)))
        XCTAssertFalse(appState.accepts(.completed))
        XCTAssertTrue(appState.awaitsRecordingStart)
        XCTAssertTrue(appState.accepts(.startBlocked(requestID: appState.recordingRequestID)))
        XCTAssertTrue(appState.accepts(.recordingStarted(requestID: appState.recordingRequestID)))
        XCTAssertFalse(appState.awaitsRecordingStart)
    }

    func testBlockedStartShowsABriefHintThenCloses() async throws {
        let previousLanguage = UserDefaults.standard.string(forKey: "tf_language")
        defer { UserDefaults.standard.set(previousLanguage, forKey: "tf_language") }
        let expected = [("zh", "上一段还在识别"), ("en", "Still transcribing the last one")]
        for (language, message) in expected {
            UserDefaults.standard.set(language, forKey: "tf_language")
            let appState = AppState()
            var hideCount = 0
            appState.onHidePanel = { _ in hideCount += 1 }
            appState.startRecording()

            XCTAssertTrue(appState.showStartBlocked())
            XCTAssertEqual(appState.barPhase, .error)
            XCTAssertEqual(appState.feedbackMessage, message)
            XCTAssertEqual(appState.feedbackKind, .standard)
            XCTAssertEqual(hideCount, 0)

            try await Task.sleep(for: .milliseconds(2300))
            XCTAssertEqual(appState.barPhase, .hidden)
            XCTAssertEqual(hideCount, 1)

            appState.startRecording()
            appState.markRecordingReady(generation: 1)
            XCTAssertEqual(appState.barPhase, .recording)
        }
    }

    func testBlockedStartHintDoesNotCloseARecordingStartedMeanwhile() async throws {
        let appState = AppState()
        appState.startRecording()
        XCTAssertTrue(appState.showStartBlocked())

        appState.startRecording()
        appState.markRecordingReady(generation: 1)
        try await Task.sleep(for: .milliseconds(2300))

        XCTAssertEqual(appState.barPhase, .recording)
    }

    /// Released or cancelled while waiting, or showing something else by now.
    func testBlockedStartIsIgnoredUnlessTheBarWaitsForIt() {
        for phase in [FloatingBarPhase.hidden, .recording, .finishing, .processing, .recovering, .done, .error] {
            let appState = AppState()
            appState.barPhase = phase
            let message = appState.feedbackMessage

            XCTAssertFalse(appState.showStartBlocked())
            XCTAssertEqual(appState.barPhase, phase)
            XCTAssertEqual(appState.feedbackMessage, message)
        }
    }

    func testFinalizeWithLLMFailureShowsWarningAndFallbackMessage() {
        let appState = AppState()
        appState.barPhase = .processing

        appState.finalize(text: "原始识别文本", outcome: .inserted, llmFailed: true)

        XCTAssertEqual(appState.barPhase, .done)
        XCTAssertEqual(appState.feedbackKind, .warning)
        XCTAssertEqual(appState.feedbackMessage, L("处理失败，已输出原文", "Processing failed; raw text output"))
        XCTAssertEqual(appState.transcriptionText, "原始识别文本")
    }

    func testFinalizeWithLLMFailureAndClipboardRetentionShowsClipboardWarning() {
        let appState = AppState()
        appState.barPhase = .processing

        appState.finalize(text: "原始识别文本", outcome: .copiedToClipboard, llmFailed: true)

        XCTAssertEqual(appState.barPhase, .done)
        XCTAssertEqual(appState.feedbackKind, .warning)
        XCTAssertEqual(appState.feedbackMessage, L("处理失败，原文已保留至剪贴板", "Processing failed; raw text copied to clipboard"))
    }

    func testFinalizeWithLLMFailureAndPasteAttemptedShowsPasteAttemptedWarning() {
        let appState = AppState()
        appState.barPhase = .processing

        appState.finalize(text: "原始识别文本", outcome: .pasteAttemptedClipboardRetained, llmFailed: true)

        XCTAssertEqual(appState.barPhase, .done)
        XCTAssertEqual(appState.feedbackKind, .warning)
        XCTAssertEqual(
            appState.feedbackMessage,
            L("处理失败，已尝试输入，原文已保留至剪贴板", "Processing failed; paste attempted, raw text kept in clipboard")
        )
    }


    func testFinalizeWithLLMFailureAndNotInsertedShowsNoDestinationWarning() {
        let appState = AppState()
        appState.barPhase = .processing

        appState.finalize(text: "原始识别文本", outcome: .notInserted, llmFailed: true)

        XCTAssertEqual(appState.barPhase, .done)
        XCTAssertEqual(appState.feedbackKind, .warning)
        XCTAssertEqual(appState.feedbackMessage, L("处理失败，未找到输入位置", "Processing failed; no editable field found"))
    }

    func testFinalizeWithLLMFailureAndDiscardedShowsCancelledMessage() {
        let appState = AppState()
        appState.barPhase = .processing

        appState.finalize(text: "原始识别文本", outcome: .discarded, llmFailed: true)

        XCTAssertEqual(appState.barPhase, .done)
        XCTAssertEqual(appState.feedbackKind, .warning)
        XCTAssertEqual(appState.feedbackMessage, InjectionOutcome.discarded.completionMessage)
    }
    func testFinalizeSuccessDismissesAfterOutput() {
        let appState = AppState()
        appState.barPhase = .processing
        appState.feedbackKind = .warning
        var hideStyleReceived: FloatingBarHideStyle?
        appState.onHidePanel = { style in
            hideStyleReceived = style
        }

        appState.finalize(text: "处理后的文本", outcome: .inserted, llmFailed: false)

        XCTAssertEqual(appState.barPhase, .hidden)
        XCTAssertEqual(hideStyleReceived, .output)
        XCTAssertEqual(appState.transcriptionText, "处理后的文本")
    }

    /// Window fades start and do not get anywhere, whether the display is on or asleep.
    private func stallWindowFades(displayAsleep: Bool = false) {
        let animate = WindowFader.animate, isDisplayAsleep = WindowFader.isDisplayAsleep
        WindowFader.animate = { _, _ in }
        WindowFader.isDisplayAsleep = { _ in displayAsleep }
        addTeardownBlock { @MainActor in
            WindowFader.animate = animate
            WindowFader.isDisplayAsleep = isDisplayAsleep
        }
    }

    func testFloatingBarControllerCapturesExitSnapshotOnHide() {
        stallWindowFades()
        let appState = AppState()
        let controller = FloatingBarController(state: appState)
        controller.panel.contentView = nil
        appState.barPhase = .finishing
        appState.appendSegment("快照文本", isConfirmed: true)
        controller.panel.alphaValue = 1
        controller.panel.orderFrontRegardless()
        defer { controller.panel.orderOut(nil) }

        controller.hide(style: .output)

        let snapshot = controller.chrome.exitSnapshot
        XCTAssertNotNil(snapshot)
        XCTAssertEqual(snapshot?.phase, .finishing)
        XCTAssertEqual(snapshot?.segments.map(\.text).joined(), "快照文本")
        XCTAssertEqual(snapshot?.generation, controller.panelGeneration)

        controller.finishHide(generation: controller.panelGeneration)
        XCTAssertNil(controller.chrome.exitSnapshot)
        XCTAssertFalse(controller.panel.isVisible)
    }

    /// Without a layer to collapse there is nothing to wait for on a sleeping display.
    func testFloatingBarControllerClosesAndClearsExitSnapshotAtOnceWhileDisplayIsAsleep() {
        stallWindowFades(displayAsleep: true)
        let appState = AppState()
        let controller = FloatingBarController(state: appState)
        controller.panel.contentView = nil
        appState.barPhase = .finishing
        appState.appendSegment("快照文本", isConfirmed: true)
        controller.panel.alphaValue = 1
        controller.panel.orderFrontRegardless()
        defer { controller.panel.orderOut(nil) }

        controller.hide(style: .output)

        XCTAssertNil(controller.chrome.exitSnapshot)
        XCTAssertFalse(controller.panel.isVisible)
    }

    func testFloatingBarControllerExitCollapsesContentLayerUntilOffscreen() throws {
        let appState = AppState()
        let controller = FloatingBarController(state: appState)
        appState.barPhase = .finishing
        controller.panel.alphaValue = 1
        controller.panel.orderFrontRegardless()
        defer { controller.panel.orderOut(nil) }
        controller.panel.contentView?.wantsLayer = true
        let layer = try XCTUnwrap(controller.panel.contentView?.layer)

        controller.hide(style: .output)

        XCTAssertEqual(controller.panel.alphaValue, 1, accuracy: 0.01, "The collapse animates the content layer, not the window alpha")
        XCTAssertEqual(layer.animationKeys()?.contains("type4me.exitCollapse"), true)

        controller.finishHide(generation: controller.panelGeneration)
        XCTAssertFalse(controller.panel.isVisible)
        XCTAssertNil(layer.animation(forKey: "type4me.exitCollapse"))
    }

    func testFloatingBarControllerShowClearsExitSnapshotImmediately() {
        stallWindowFades()
        let appState = AppState()
        let controller = FloatingBarController(state: appState)
        controller.panel.contentView = nil
        appState.barPhase = .finishing
        controller.panel.alphaValue = 1
        controller.panel.orderFrontRegardless()
        defer { controller.panel.orderOut(nil) }

        controller.hide(style: .output)
        let oldGen = controller.panelGeneration
        XCTAssertNotNil(controller.chrome.exitSnapshot)

        appState.barPhase = .preparing
        controller.show()

        XCTAssertNil(controller.chrome.exitSnapshot)
        XCTAssertNotEqual(controller.panelGeneration, oldGen)

        // Stale completion handler with old generation should be ignored
        controller.finishHide(generation: oldGen)
        XCTAssertTrue(controller.panel.isVisible)
    }

    func testFloatingBarControllerRepeatedHideDoesNotOverwriteSnapshot() {
        stallWindowFades()
        let appState = AppState()
        let controller = FloatingBarController(state: appState)
        controller.panel.contentView = nil
        appState.barPhase = .finishing
        appState.appendSegment("第一份文本", isConfirmed: true)
        controller.panel.alphaValue = 1
        controller.panel.orderFrontRegardless()
        defer { controller.panel.orderOut(nil) }

        controller.hide(style: .output)
        let firstSnapshot = controller.chrome.exitSnapshot
        XCTAssertNotNil(firstSnapshot)

        appState.barPhase = .hidden
        appState.segments = [TranscriptionSegment(text: "第二份文本", isConfirmed: true)]

        controller.hide(style: .standard)
        XCTAssertEqual(controller.chrome.exitSnapshot, firstSnapshot)
    }

    func testFloatingBarControllerDragRetainDoesNotCaptureSnapshot() {
        let appState = AppState()
        let controller = FloatingBarController(state: appState)
        controller.panel.contentView = nil
        appState.barPhase = .finishing
        controller.panel.alphaValue = 1
        controller.panel.orderFrontRegardless()
        defer { controller.panel.orderOut(nil) }

        controller.dragLifecycle.dragBegan()
        controller.hide(style: .output)

        XCTAssertNil(controller.chrome.exitSnapshot)
        XCTAssertTrue(controller.chrome.isRetainedForDrag)
    }

    func testFloatingBarControllerCapturesPinsTranscriptPopupInExitSnapshot() {
        stallWindowFades()
        let appState = AppState()
        let controller = FloatingBarController(state: appState)
        controller.panel.contentView = nil
        appState.barPhase = .done
        appState.pinsTranscriptPopup = true
        appState.appendSegment("气泡文本", isConfirmed: true)
        controller.panel.alphaValue = 1
        controller.panel.orderFrontRegardless()
        defer { controller.panel.orderOut(nil) }

        controller.hide(style: .standard)

        XCTAssertEqual(controller.chrome.exitSnapshot?.pinsTranscriptPopup, true)
    }

    func testLocalASREngineSelectionNeverDisablesBothEngines() {
        let qwenOnly = LocalASREngineSelection(
            senseVoiceEnabled: true,
            qwen3Enabled: false
        ).settingSenseVoice(false, qwen3Available: true)
        XCTAssertEqual(qwenOnly, LocalASREngineSelection(senseVoiceEnabled: false, qwen3Enabled: true))

        let senseVoiceOnly = LocalASREngineSelection(
            senseVoiceEnabled: false,
            qwen3Enabled: true
        ).settingQwen3(false)
        XCTAssertEqual(senseVoiceOnly, LocalASREngineSelection(senseVoiceEnabled: true, qwen3Enabled: false))
    }

    func testLocalASREngineSelectionRejectsLastEngineDisableWhenQwenUnavailable() {
        let selection = LocalASREngineSelection(
            senseVoiceEnabled: true,
            qwen3Enabled: false
        ).settingSenseVoice(false, qwen3Available: false)

        XCTAssertEqual(selection, LocalASREngineSelection(senseVoiceEnabled: true, qwen3Enabled: false))
    }

    func testIsNonRealtimeASR_followsProviderCapabilitiesAndHint() {
        let appState = AppState()

        // Streaming providers
        appState.recordingProvider = .volcano
        XCTAssertFalse(appState.isNonRealtimeASR)

        appState.recordingProvider = .apple
        XCTAssertFalse(appState.isNonRealtimeASR)

        // Batch providers
        appState.recordingProvider = .openai
        XCTAssertTrue(appState.isNonRealtimeASR)

        appState.recordingProvider = .mimo
        XCTAssertTrue(appState.isNonRealtimeASR)

        appState.recordingProvider = .groq
        XCTAssertTrue(appState.isNonRealtimeASR)

        appState.recordingProvider = .mistral
        XCTAssertTrue(appState.isNonRealtimeASR)

        // Finish hint overrides provider default via supportsRealtimeRecognition
        appState.recordingFinishHint = RecordingFinishHint(
            waitsForFullAudioRecognition: true,
            performsCalibration: false,
            runsLLM: false,
            shortTextExemption: 0,
            supportsRealtimeRecognition: false
        )
        XCTAssertTrue(appState.isNonRealtimeASR)

        appState.recordingFinishHint = RecordingFinishHint(
            waitsForFullAudioRecognition: true,
            performsCalibration: false,
            runsLLM: false,
            shortTextExemption: 0,
            supportsRealtimeRecognition: true
        )
        XCTAssertFalse(appState.isNonRealtimeASR)
    }

    func testIsQwen3OnlyMode_andSherpaNonRealtime() {
        let appState = AppState()
        appState.recordingProvider = .sherpa

        let previous = UserDefaults.standard.object(forKey: "tf_sensevoiceEnabled")
        defer {
            if let previous {
                UserDefaults.standard.set(previous, forKey: "tf_sensevoiceEnabled")
            } else {
                UserDefaults.standard.removeObject(forKey: "tf_sensevoiceEnabled")
            }
        }

        // When sensevoice is enabled (default), not Qwen3-only and is realtime
        UserDefaults.standard.set(true, forKey: "tf_sensevoiceEnabled")
        XCTAssertFalse(appState.isQwen3OnlyMode)
        XCTAssertFalse(appState.isNonRealtimeASR)

        // Critical: Even when Sherpa's finish hint arrives with waitsForFullAudioRecognition: true,
        // SenseVoice real-time streaming must NOT be misclassified as non-realtime.
        appState.recordingFinishHint = RecordingFinishHint(
            waitsForFullAudioRecognition: true,
            performsCalibration: true,
            runsLLM: false,
            shortTextExemption: 0,
            supportsRealtimeRecognition: true
        )
        XCTAssertFalse(appState.isNonRealtimeASR)

        // When sensevoice is disabled before session starts (hint == nil), Qwen3-only and is non-realtime
        appState.recordingFinishHint = nil
        UserDefaults.standard.set(false, forKey: "tf_sensevoiceEnabled")
        XCTAssertTrue(appState.isQwen3OnlyMode)
        XCTAssertTrue(appState.isNonRealtimeASR)

        // Mid-session setting change protection: if a recording started with SenseVoice (hint.supportsRealtimeRecognition = true),
        // changing tf_sensevoiceEnabled mid-recording must NOT cause the active session to switch to batch placeholder.
        appState.recordingFinishHint = RecordingFinishHint(
            waitsForFullAudioRecognition: true,
            performsCalibration: true,
            runsLLM: false,
            shortTextExemption: 0,
            supportsRealtimeRecognition: true
        )
        // Setting is false, but active session hint is true -> stays realtime (isNonRealtimeASR == false)
        XCTAssertFalse(appState.isNonRealtimeASR)
    }
}
