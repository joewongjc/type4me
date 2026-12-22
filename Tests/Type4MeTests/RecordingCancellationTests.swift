import XCTest
import os
@testable import Type4Me

final class RecordingCancellationTests: XCTestCase {
    func testCancelledEmptyStreamFinishesWithoutReplayingAudio() async throws {
        for policy in ClipboardOutputPolicy.allCases {
            try await assertCancelledEmptyStreamCompletes(policy: policy)
        }
    }

    private func assertCancelledEmptyStreamCompletes(policy: ClipboardOutputPolicy) async throws {
        let client = FinishingASRStub()
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let completed = expectation(description: "empty cancellation completed")
        let cleared = expectation(description: "processing indicator cleared")
        let session = try await makeSession(client: client, retryCount: retryCount, policy: policy)
        await session.setOnASREvent { event in
            if case .completed = event { completed.fulfill() }
            if case .processingResult(let text) = event, text.isEmpty { cleared.fulfill() }
        }

        await session.abortInjection()
        await session.stopRecording()

        await fulfillment(of: [completed, cleared], timeout: 1)
        XCTAssertEqual(retryCount.withLock { $0 }, 0,
                       "An empty cancelled stream must not start a second 90-second recognition")
        let canStart = await session.canStartRecording
        let disconnects = await client.disconnectCount
        XCTAssertTrue(canStart)
        XCTAssertEqual(disconnects, 1)
    }

    func testNormalStopOfEmptyStreamStillRetriesAndRetainsRecoveredText() async throws {
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(
            client: FinishingASRStub(), retryCount: retryCount, retryResult: "recovered speech"
        )

        await session.stopRecording()

        XCTAssertEqual(retryCount.withLock { $0 }, 1)
        let text = await session.stoppedTextForTesting()
        XCTAssertEqual(text, "recovered speech")
    }

    func testCancellationDuringFinalizationAlsoSkipsEmptyRetry() async throws {
        let endAudioCalled = expectation(description: "original finalization started")
        let client = FinishingASRStub(onEndAudio: { endAudioCalled.fulfill() })
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(client: client, retryCount: retryCount)
        let stopTask = Task { await session.stopRecording() }
        await fulfillment(of: [endAudioCalled], timeout: 2)

        await session.abortInjection()
        await stopTask.value

        XCTAssertEqual(retryCount.withLock { $0 }, 0)
        let canStart = await session.canStartRecording
        XCTAssertTrue(canStart)
    }

    func testLateFinalTextDuringDrainIsStillRetainedAfterCancellation() async throws {
        // Deliberately arrive after the original 2-second final-result wait.
        let client = FinishingASRStub(finalText: "late speech", finalDelay: .milliseconds(2200))
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(client: client, retryCount: retryCount)

        await session.abortInjection()
        await session.stopRecording()

        XCTAssertEqual(retryCount.withLock { $0 }, 0)
        let text = await session.stoppedTextForTesting()
        XCTAssertEqual(text, "late speech")
    }

    func testEarlierTextIsNotForgottenWhenProviderClearsTranscript() async throws {
        let transcripts = [
            RecognitionTranscript(confirmedSegments: [], partialText: "partial speech", authoritativeText: "", isFinal: false),
            RecognitionTranscript(confirmedSegments: [], partialText: "", authoritativeText: "authoritative speech", isFinal: false),
            // A whitespace-only authoritative update must not mask composed text.
            RecognitionTranscript(confirmedSegments: [], partialText: "composed speech", authoritativeText: " ", isFinal: false),
        ]
        for (transcript, spoken) in zip(transcripts, ["partial speech", "authoritative speech", "composed speech"]) {
            let retryCount = OSAllocatedUnfairLock(initialState: 0)
            let session = try await makeSession(
                client: FinishingASRStub(), retryCount: retryCount, retryResult: "recovered speech"
            )
            await session.ingestASREventForTesting(.transcript(transcript))
            await session.ingestASREventForTesting(.transcript(.empty))

            await session.abortInjection()
            await session.stopRecording()

            XCTAssertEqual(retryCount.withLock { $0 }, 0)
            let text = await session.stoppedTextForTesting()
            XCTAssertEqual(text, spoken)
        }
    }

    func testWhitespaceOnlyUpdatesDoNotTriggerCancelledRetry() async throws {
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(client: FinishingASRStub(), retryCount: retryCount)
        await session.ingestASREventForTesting(.transcript(RecognitionTranscript(
            confirmedSegments: [], partialText: " \n", authoritativeText: "\t ", isFinal: false
        )))

        await session.abortInjection()
        await session.stopRecording()

        XCTAssertEqual(retryCount.withLock { $0 }, 0)
        let canStart = await session.canStartRecording
        XCTAssertTrue(canStart)
    }

    func testCancelledStreamDoesNotRetryWhenEndAudioFails() async throws {
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(
            client: FinishingASRStub(endAudioFails: true), retryCount: retryCount
        )

        await session.abortInjection()
        await session.stopRecording()

        XCTAssertEqual(retryCount.withLock { $0 }, 0)
        let canStart = await session.canStartRecording
        XCTAssertTrue(canStart)
    }

    func testCancelledStreamDoesNotRetryAfterExplicitStreamingError() async throws {
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(
            client: FinishingASRStub(emitsError: true), retryCount: retryCount
        )

        await session.abortInjection()
        await session.stopRecording()

        XCTAssertEqual(retryCount.withLock { $0 }, 0)
        let canStart = await session.canStartRecording
        XCTAssertTrue(canStart)
    }

    func testCancelledStreamDoesNotRetryAfterUploadFailure() async throws {
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(
            client: FinishingASRStub(), retryCount: retryCount, uploadFailed: true
        )

        await session.abortInjection()
        await session.stopRecording()

        XCTAssertEqual(retryCount.withLock { $0 }, 0)
        let canStart = await session.canStartRecording
        XCTAssertTrue(canStart)
    }

    func testCancelledStreamDoesNotRetryIfAudioUploadDidNotDrain() async throws {
        let sender = Task<Void, Never> { try? await Task.sleep(for: .seconds(30)) }
        defer { sender.cancel() }
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(
            client: FinishingASRStub(), retryCount: retryCount, audioSender: sender
        )

        await session.abortInjection()
        await session.stopRecording()

        XCTAssertEqual(retryCount.withLock { $0 }, 0)
        let canStart = await session.canStartRecording
        XCTAssertTrue(canStart)
    }

    func testCancelledStreamDoesNotRetryWhenItNeverConnected() async throws {
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(client: FinishingASRStub(), retryCount: retryCount, connected: false)

        await session.abortInjection()
        await session.stopRecording()

        XCTAssertEqual(retryCount.withLock { $0 }, 0)
        let canStart = await session.canStartRecording
        XCTAssertTrue(canStart)
    }

    func testCancelledBatchProviderStillRetriesWithoutStreamingText() async throws {
        // Batch providers are not expected to return text during recording.
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(
            client: FinishingASRStub(), retryCount: retryCount, recognitionMode: .batch
        )

        await session.abortInjection()
        await session.stopRecording()

        XCTAssertEqual(retryCount.withLock { $0 }, 1)
    }

    // MARK: - Limit after Escape

    func testTextArrivingWithinTheLimitIsKept() async throws {
        for provider in [ASRProvider.volcano, .stepfun] {
            let retryCount = OSAllocatedUnfairLock(initialState: 0)
            let client = FinishingASRStub(finalText: "late speech", finalDelay: .milliseconds(2600))
            let session = try await makeSession(client: client, retryCount: retryCount, provider: provider)

            await session.abortInjection()
            await session.stopRecording()

            let text = await session.stoppedTextForTesting()
            XCTAssertEqual(text, "late speech", "\(provider)")
            XCTAssertEqual(retryCount.withLock { $0 }, 0)
        }
    }

    /// Neither a quiet server, one that keeps sending text, nor an end packet
    /// that is stuck may hold a cancelled recording any longer.
    func testWaitingEndsAfterTheLimitWithTheTextSoFar() async throws {
        let clients: [(ASRProvider, FinishingASRStub)] = [
            (.volcano, FinishingASRStub()),
            (.stepfun, FinishingASRStub()),
            (.volcano, FinishingASRStub(partialEvery: .milliseconds(400))),
            (.volcano, FinishingASRStub(endAudioTime: .seconds(20))),
        ]
        try await inParallel(Array(clients.enumerated())) { index, item in
            let (provider, client) = item
            let retryCount = OSAllocatedUnfairLock(initialState: 0)
            let session = try await self.makeSession(
                client: client, retryCount: retryCount, provider: provider, retryResult: "retried"
            )
            await session.ingestASREventForTesting(.transcript(Self.partial("text so far")))

            let start = ContinuousClock.now
            await session.abortInjection()
            await session.stopRecording()

            self.assertEndedAtLimit(since: start, "case \(index)")
            let text = await session.stoppedTextForTesting()
            XCTAssertEqual(text, "text so far", "case \(index)")
            XCTAssertEqual(retryCount.withLock { $0 }, 0, "case \(index)")
        }
    }

    func testShortRecordingWithoutTextEndsAtTheLimitToo() async throws {
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(
            client: FinishingASRStub(endAudioTime: .seconds(20)), retryCount: retryCount, provider: .volcano
        )
        // `.ready` restarts the recording clock, which makes it a short recording.
        await session.ingestASREventForTesting(.ready)

        let start = ContinuousClock.now
        await session.abortInjection()
        await session.stopRecording()

        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(3700))
        XCTAssertEqual(retryCount.withLock { $0 }, 0)
        let canStart = await session.canStartRecording
        XCTAssertTrue(canStart)
    }

    /// The limit counts from the key press, and pressing again does not extend it.
    func testEscapeWhileAlreadyWaitingStartsTheLimit() async throws {
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(client: FinishingASRStub(), retryCount: retryCount, provider: .volcano)
        await session.ingestASREventForTesting(.transcript(Self.partial("text so far")))
        let stopTask = Task { await session.stopRecording() }
        try await Task.sleep(for: .milliseconds(1500))

        let start = ContinuousClock.now
        await session.abortInjection()
        try await Task.sleep(for: .seconds(1))
        await session.abortInjection()
        await stopTask.value

        assertEndedAtLimit(since: start)
        let text = await session.stoppedTextForTesting()
        XCTAssertEqual(text, "text so far")
        XCTAssertEqual(retryCount.withLock { $0 }, 0)
    }

    func testEscapeDuringARetryWaitsNoLongerThanTheLimit() async throws {
        for (retryTime, expected) in [(Duration.seconds(30), "text so far"), (.milliseconds(1500), "retried")] {
            let retryCount = OSAllocatedUnfairLock(initialState: 0)
            let retryStarted = expectation(description: "retry started")
            let session = try await makeSession(
                client: FinishingASRStub(emitsError: true), retryCount: retryCount,
                retryResult: "retried", retryTime: retryTime, onRetry: { retryStarted.fulfill() }
            )
            await session.ingestASREventForTesting(.transcript(Self.partial("text so far")))
            let stopTask = Task { await session.stopRecording() }
            await fulfillment(of: [retryStarted], timeout: 5)

            let start = ContinuousClock.now
            await session.abortInjection()
            await stopTask.value

            XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(3700))
            let text = await session.stoppedTextForTesting()
            XCTAssertEqual(text, expected)
        }
    }

    func testNewRecordingStartsRightAfterACancelledOne() async throws {
        let cases = ClipboardOutputPolicy.allCases.flatMap { [($0, true), ($0, false)] }
        try await inParallel(cases) { policy, hasText in
            let session = try await self.makeSession(
                client: FinishingASRStub(), retryCount: OSAllocatedUnfairLock(initialState: 0), provider: .volcano,
                policy: policy, retryResult: "retried", retryTime: .seconds(5), audioEngine: MockAudioCaptureEngine()
            )
            if hasText { await session.ingestASREventForTesting(.transcript(Self.partial("text so far"))) }
            await session.abortInjection()
            let stopTask = Task { await session.stopRecording() }
            try await Task.sleep(for: .milliseconds(100))
            await session.setOnASREvent { event in
                if case .startBlocked = event { XCTFail("\(policy) hasText=\(hasText)") }
            }

            // As the app does when a shortcut is pressed.
            let ready = await session.awaitIdle()
            XCTAssertTrue(ready, "\(policy) hasText=\(hasText)")
            await session.setInjectedASRClientForTesting(FinishingASRStub())
            await session.startRecording(mode: .direct)
            let state = await session.state
            XCTAssertEqual(state, .recording, "\(policy) hasText=\(hasText)")

            // Nothing left over from the cancelled recording may end the new one.
            await stopTask.value
            try await Task.sleep(for: .milliseconds(300))
            let later = await session.state
            XCTAssertEqual(later, .recording)
            await session.cancelRecording()
        }
    }

    /// An upload can take longer than a new recording waits. The bar then says so
    /// instead of pretending to record, and the next attempt records.
    @MainActor
    func testStartWhileAnUploadIsStillRunningShowsAHint() async throws {
        let client = FinishingASRStub(finalText: "uploaded speech", endAudioTime: .milliseconds(6500))
        let session = try await makeSession(
            client: client, retryCount: OSAllocatedUnfairLock(initialState: 0), recognitionMode: .batch,
            policy: .cancelRawTranscript, audioEngine: MockAudioCaptureEngine()
        )
        let blockedCount = OSAllocatedUnfairLock(initialState: 0)
        await session.setOnASREvent { event in
            if case .startBlocked = event { blockedCount.withLock { $0 += 1 } }
        }
        let appState = AppState()
        appState.barPhase = .recording
        appState.stopRecording(suppressProcessingUI: true)
        await session.abortInjection()
        let stopTask = Task { await session.stopRecording() }
        try await Task.sleep(for: .milliseconds(100))

        appState.startRecording()
        let ready = await session.awaitIdle()
        XCTAssertFalse(ready)
        await session.startRecording(mode: .direct)
        XCTAssertEqual(blockedCount.withLock { $0 }, 1)
        XCTAssertTrue(appState.showStartBlocked())
        XCTAssertEqual(appState.barPhase, .error)

        await stopTask.value
        let text = await session.stoppedTextForTesting()
        XCTAssertEqual(text, "uploaded speech")
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(appState.barPhase, .hidden)

        appState.startRecording()
        let readyAgain = await session.awaitIdle()
        XCTAssertTrue(readyAgain)
        await session.setInjectedASRClientForTesting(FinishingASRStub())
        await session.startRecording(mode: .direct)
        let state = await session.state
        XCTAssertEqual(state, .recording)
        XCTAssertEqual(blockedCount.withLock { $0 }, 1)
        await session.cancelRecording()
    }

    /// With these settings the bar is hidden right away. A partial result would
    /// make the hotkey busy again.
    func testHiddenCancellationKeepsTheTextAndStaysQuiet() async throws {
        for policy in [ClipboardOutputPolicy.cancelRawTranscript, .neverCopy] {
            let retryCount = OSAllocatedUnfairLock(initialState: 0)
            let shown = OSAllocatedUnfairLock(initialState: [String]())
            let session = try await makeSession(
                client: FinishingASRStub(), retryCount: retryCount, provider: .volcano, policy: policy
            )
            await session.ingestASREventForTesting(.transcript(Self.partial("text so far")))
            await session.setOnASREvent { event in
                if case .processingResult(let text) = event { shown.withLock { $0.append(text) } }
            }
            let hidden = await session.cancellationHidesProcessingUI()
            XCTAssertTrue(hidden)

            await session.abortInjection()
            await session.stopRecording()

            let text = await session.stoppedTextForTesting()
            XCTAssertEqual(text, "text so far")
            XCTAssertEqual(shown.withLock { $0 }, [])
            XCTAssertEqual(retryCount.withLock { $0 }, 0)
        }
    }

    /// Its only result comes from this one upload.
    func testBatchProviderIsNotLimited() async throws {
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let client = FinishingASRStub(finalText: "uploaded speech", finalDelay: .milliseconds(3800))
        let session = try await makeSession(client: client, retryCount: retryCount, recognitionMode: .batch)

        await session.abortInjection()
        await session.stopRecording()

        let text = await session.stoppedTextForTesting()
        XCTAssertEqual(text, "uploaded speech")
    }

    // MARK: - The bar during the change from one recording to the next

    /// Escape hides the bar, then a shortcut requests the next recording. The
    /// answer to Escape has not arrived by then.
    @MainActor
    private func requestNextRecording(
        after session: RecognitionSession, bar: BarStub
    ) async throws -> Task<Void, Never> {
        bar.app.barPhase = .recording
        bar.app.stopRecording(suppressProcessingUI: true)
        await session.abortInjection()
        let stopTask = Task { await session.stopRecording() }
        try await Task.sleep(for: .milliseconds(100))
        bar.app.startRecording()
        return stopTask
    }

    @MainActor
    func testErrorOfAnEarlierRecordingDoesNotHideTheNextOne() async throws {
        let client = FinishingASRStub(emitsError: true, endAudioTime: .seconds(1))
        let session = try await makeSession(
            client: client, retryCount: OSAllocatedUnfairLock(initialState: 0),
            policy: .cancelRawTranscript, audioEngine: MockAudioCaptureEngine()
        )
        await session.ingestASREventForTesting(.transcript(Self.partial("text so far")))
        let bar = BarStub()
        await bar.follow(session)
        let stopTask = try await requestNextRecording(after: session, bar: bar)

        let ready = await session.awaitIdle()
        XCTAssertTrue(ready)
        await session.setInjectedASRClientForTesting(FinishingASRStub())
        await session.startRecording(mode: .direct, requestID: bar.app.recordingRequestID)
        await stopTask.value
        // An error notice would have closed the bar by now.
        try await Task.sleep(for: .milliseconds(2300))

        XCTAssertTrue(bar.ignored.contains { if case .error = $0 { true } else { false } })
        XCTAssertEqual(bar.app.barPhase, .recording)
        let state = await session.state
        XCTAssertEqual(state, .recording)
        await session.cancelRecording()
    }

    /// The other side of the rule above.
    @MainActor
    func testErrorOfTheNextRecordingItselfIsShown() async throws {
        let client = FinishingASRStub(emitsError: true, endAudioTime: .seconds(1))
        let session = try await makeSession(
            client: client, retryCount: OSAllocatedUnfairLock(initialState: 0),
            policy: .cancelRawTranscript, audioEngine: MockAudioCaptureEngine()
        )
        let bar = BarStub()
        await bar.follow(session)
        let stopTask = try await requestNextRecording(after: session, bar: bar)

        _ = await session.awaitIdle()
        await stopTask.value
        XCTAssertEqual(bar.app.barPhase, .preparing)
        var mode = ProcessingMode.translation()
        mode.translationTargetLanguageCode = "invalid-lang-code"
        await session.startRecording(mode: mode, requestID: bar.app.recordingRequestID)
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(bar.app.barPhase, .error)
        XCTAssertTrue(bar.app.feedbackMessage.contains("unsupportedTarget"), bar.app.feedbackMessage)
        let state = await session.state
        XCTAssertEqual(state, .idle)
    }

    @MainActor
    func testLateTextOfAnEarlierRecordingIsNotShownInTheNextOne() async throws {
        let client = FinishingASRStub(finalText: "earlier speech", finalDelay: .seconds(1))
        let session = try await makeSession(
            client: client, retryCount: OSAllocatedUnfairLock(initialState: 0),
            policy: .cancelRawTranscript, audioEngine: MockAudioCaptureEngine()
        )
        let bar = BarStub()
        await bar.follow(session)
        let stopTask = try await requestNextRecording(after: session, bar: bar)

        _ = await session.awaitIdle()
        await session.setInjectedASRClientForTesting(FinishingASRStub())
        await session.startRecording(mode: .direct, requestID: bar.app.recordingRequestID)
        await stopTask.value
        try await Task.sleep(for: .milliseconds(100))

        let kept = await session.stoppedTextForTesting()
        XCTAssertEqual(kept, "earlier speech")
        XCTAssertEqual(bar.app.barPhase, .recording)
        XCTAssertEqual(bar.app.transcriptionText, "")

        await session.ingestASREventForTesting(.transcript(Self.partial("new speech")))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(bar.app.transcriptionText, "new speech")
        await session.cancelRecording()
    }

    /// The end of a cancelled recording without text used to end the question too,
    /// which was then never recorded.
    @MainActor
    func testAskAnythingQuestionRecordsRightAfterACancelledRecording() async throws {
        let session = try await makeSession(
            client: FinishingASRStub(), retryCount: OSAllocatedUnfairLock(initialState: 0), provider: .volcano,
            policy: .cancelRawTranscript, audioEngine: MockAudioCaptureEngine()
        )
        let database = FileManager.default.temporaryDirectory.appendingPathComponent("ask-\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: database) }
        let ask = AskAnythingCoordinator(store: AskAnythingStore(path: database.path), historyEnabled: true)
        let bar = BarStub(ask: ask)
        await bar.follow(session)
        var gate = SelectionAskFollowUpStartGate()
        var token = 0
        ask.configureRuntime(
            onStartFollowUp: { _ in false },
            onStartNewQuestion: { _ in
                token = gate.begin()
                bar.app.startRecording()
                return true
            },
            onFinishFollowUp: {}, onCancelFollowUp: {}
        )
        bar.app.barPhase = .recording
        bar.app.stopRecording(suppressProcessingUI: true)
        await session.abortInjection()
        let stopTask = Task { await session.stopRecording() }
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertTrue(ask.startNewQuestionRecording())
        let ready = await session.awaitIdle()
        XCTAssertTrue(ready)
        await stopTask.value
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(gate.allowsStart(
            token: token, isFollowUpActive: ask.isRecordingFollowUp, phase: bar.app.barPhase
        ))
        await session.setInjectedASRClientForTesting(FinishingASRStub())
        await session.startRecording(mode: .selectionAsk, requestID: bar.app.recordingRequestID)
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(bar.app.barPhase, .recording)
        let state = await session.state
        XCTAssertEqual(state, .recording)
        await session.cancelRecording()
    }

    /// A refused account ends the session at once, while the stop flow of that
    /// recording is still waiting. It must not touch the recording started since.
    func testStopFlowOfARejectedRecordingLeavesTheNextOneAlone() async throws {
        let rejected = VolcProtocolError.serverError(code: 45_000_292, message: "quota exceeded")
        for shortWithoutText in [true, false] {
            let session = try await makeSession(
                client: FinishingASRStub(), retryCount: OSAllocatedUnfairLock(initialState: 0), provider: .volcano,
                policy: .cancelRawTranscript, audioEngine: MockAudioCaptureEngine(),
                recordedFor: shortWithoutText ? 2 : 10
            )
            if !shortWithoutText {
                await session.ingestASREventForTesting(.transcript(Self.partial("text so far")))
            }
            await session.abortInjection()
            let stopTask = Task { await session.stopRecording() }
            try await Task.sleep(for: .milliseconds(200))
            await session.ingestASREventForTesting(.error(rejected))
            let ready = await session.awaitIdle()
            XCTAssertTrue(ready)

            let next = FinishingASRStub()
            await session.setInjectedASRClientForTesting(next)
            await session.startRecording(mode: .direct)
            let ended = OSAllocatedUnfairLock(initialState: 0)
            await session.setOnASREvent { event in
                if case .completed = event { ended.withLock { $0 += 1 } }
            }
            await stopTask.value

            let state = await session.state
            XCTAssertEqual(state, .recording)
            let hasClient = await session.hasASRClientForTesting()
            XCTAssertTrue(hasClient, "short=\(shortWithoutText)")
            let disconnects = await next.disconnectCount
            XCTAssertEqual(disconnects, 0)
            XCTAssertEqual(ended.withLock { $0 }, 0, "short=\(shortWithoutText)")
            await session.cancelRecording()
        }
    }

    func testRetryOfARejectedRecordingDoesNotReplaceTheNextText() async throws {
        let retryStarted = expectation(description: "retry started")
        let session = try await makeSession(
            client: FinishingASRStub(endAudioTime: .milliseconds(500)),
            retryCount: OSAllocatedUnfairLock(initialState: 0), retryResult: "earlier speech",
            retryTime: .seconds(1), onRetry: { retryStarted.fulfill() }, audioEngine: MockAudioCaptureEngine()
        )
        let stopTask = Task { await session.stopRecording() }
        try await Task.sleep(for: .milliseconds(200))
        await session.ingestASREventForTesting(.error(
            VolcProtocolError.serverError(code: 45_000_292, message: "quota exceeded")
        ))
        await fulfillment(of: [retryStarted], timeout: 12)

        await session.setInjectedASRClientForTesting(FinishingASRStub())
        await session.startRecording(mode: .direct)
        await session.ingestASREventForTesting(.transcript(Self.partial("new speech")))
        await stopTask.value

        let text = await session.transcriptForTesting()
        XCTAssertEqual(text, "new speech")
        await session.cancelRecording()
    }

    /// Three seconds is what a cancelled recording may take by itself. A new one
    /// has to wait longer than that, or it just misses the end.
    func testNewRecordingWaitsLongerThanACancelledOneMayTake() async throws {
        let client = FinishingASRStub(finalText: "uploaded speech", endAudioTime: .seconds(4))
        let session = try await makeSession(
            client: client, retryCount: OSAllocatedUnfairLock(initialState: 0), recognitionMode: .batch
        )
        await session.abortInjection()
        let stopTask = Task { await session.stopRecording() }
        try await Task.sleep(for: .milliseconds(100))

        let ready = await session.awaitIdle()
        XCTAssertTrue(ready)
        await stopTask.value
    }

    func testEscapeInTwoRecordingsInARowWaitsTheLimitEachTime() async throws {
        let session = try await makeSession(
            client: FinishingASRStub(), retryCount: OSAllocatedUnfairLock(initialState: 0), provider: .volcano,
            audioEngine: MockAudioCaptureEngine()
        )
        for round in 1...2 {
            if round == 2 {
                await session.setInjectedASRClientForTesting(FinishingASRStub())
                await session.startRecording(mode: .direct)
                try await prepareStop(
                    of: session, client: FinishingASRStub(), retryCount: OSAllocatedUnfairLock(initialState: 0),
                    provider: .volcano
                )
            }
            await session.ingestASREventForTesting(.transcript(Self.partial("text \(round)")))
            let start = ContinuousClock.now
            await session.abortInjection()
            await session.stopRecording()

            assertEndedAtLimit(since: start, "round \(round)")
            let text = await session.stoppedTextForTesting()
            XCTAssertEqual(text, "text \(round)")
        }
    }

    func testEscapeDuringARetryKeepsTextTheProviderClearedBefore() async throws {
        let retryStarted = expectation(description: "retry started")
        let session = try await makeSession(
            client: FinishingASRStub(emitsError: true), retryCount: OSAllocatedUnfairLock(initialState: 0),
            retryResult: "retried", retryTime: .seconds(30), onRetry: { retryStarted.fulfill() }
        )
        await session.ingestASREventForTesting(.transcript(Self.partial("spoken words")))
        await session.ingestASREventForTesting(.transcript(Self.partial("")))
        let stopTask = Task { await session.stopRecording() }
        await fulfillment(of: [retryStarted], timeout: 5)

        await session.abortInjection()
        await stopTask.value

        let text = await session.stoppedTextForTesting()
        XCTAssertEqual(text, "spoken words")
    }

    func testRefusedReviseDoesNotStayBusy() async throws {
        let prepared = RevisePreparedTarget(
            transactionID: UUID(), targetID: UUID(), targetGeneration: 0, sourceRecordID: "record",
            currentText: "text", currentFullValue: "text", currentRange: NSRange(location: 0, length: 4),
            confidence: .exact, controlKind: .multiLine, sourceModeKind: .direct,
            learningResumePlan: nil, isDeletionTombstone: false
        )
        await ReviseCoordinator.shared.beginTransactionForTesting(prepared)
        let session = try await makeSession(
            client: FinishingASRStub(), retryCount: OSAllocatedUnfairLock(initialState: 0), recognitionMode: .batch
        )
        let blocked = expectation(description: "start refused")
        await session.setOnASREvent { event in
            if case .startBlocked = event { blocked.fulfill() }
        }
        await session.abortInjection()
        let stopTask = Task { await session.stopRecording() }
        try await Task.sleep(for: .milliseconds(100))

        await session.startReviseRecording(prepared)
        await fulfillment(of: [blocked], timeout: 1)
        let busy = await ReviseCoordinator.shared.isBusyForTesting()
        XCTAssertFalse(busy)
        await stopTask.value
    }

    private func inParallel<Item>(
        _ items: [Item], _ body: @escaping @Sendable (Item) async throws -> Void
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for item in items { group.addTask { try await body(item) } }
            try await group.waitForAll()
        }
    }

    private func assertEndedAtLimit(since start: ContinuousClock.Instant, _ message: String = "") {
        let elapsed = ContinuousClock.now - start
        XCTAssertGreaterThan(elapsed, .milliseconds(2900), message)
        XCTAssertLessThan(elapsed, .milliseconds(3700), message)
    }

    private static func partial(_ text: String) -> RecognitionTranscript {
        RecognitionTranscript(confirmedSegments: [], partialText: text, authoritativeText: "", isFinal: false)
    }

    private func makeSession(
        client: FinishingASRStub,
        retryCount: OSAllocatedUnfairLock<Int>,
        provider: ASRProvider = .stepfun,
        recognitionMode: ASRRecognitionMode = .streaming,
        policy: ClipboardOutputPolicy = .cancelProcessed,
        uploadFailed: Bool = false,
        audioSender: Task<Void, Never>? = nil,
        connected: Bool = true,
        retryResult: String? = nil,
        retryTime: Duration = .zero,
        onRetry: @escaping @Sendable () -> Void = {},
        audioEngine: MockAudioCaptureEngine? = nil,
        recordedFor: TimeInterval = 10
    ) async throws -> RecognitionSession {
        let session = audioEngine.map { RecognitionSession(audioEngine: $0) } ?? RecognitionSession()
        try await prepareStop(
            of: session, client: client, retryCount: retryCount, provider: provider,
            recognitionMode: recognitionMode, policy: policy, uploadFailed: uploadFailed, audioSender: audioSender,
            connected: connected, retryResult: retryResult, retryTime: retryTime, onRetry: onRetry,
            recordedFor: recordedFor
        )
        return session
    }

    private func prepareStop(
        of session: RecognitionSession,
        client: FinishingASRStub,
        retryCount: OSAllocatedUnfairLock<Int>,
        provider: ASRProvider = .stepfun,
        recognitionMode: ASRRecognitionMode = .streaming,
        policy: ClipboardOutputPolicy = .cancelProcessed,
        uploadFailed: Bool = false,
        audioSender: Task<Void, Never>? = nil,
        connected: Bool = true,
        retryResult: String? = nil,
        retryTime: Duration = .zero,
        onRetry: @escaping @Sendable () -> Void = {},
        recordedFor: TimeInterval = 10
    ) async throws {
        let credentials = ["apiKey": "test-not-used", "recognitionMode": recognitionMode.rawValue]
        let config: any ASRProviderConfig = provider == .volcano
            ? try XCTUnwrap(VolcanoASRConfig(credentials: credentials))
            : try XCTUnwrap(StepFunASRConfig(credentials: credentials))
        await session.prepareRecordingStopForTesting(
            client: client, config: config, provider: provider, policy: policy,
            uploadFailed: uploadFailed, audioSender: audioSender, connected: connected,
            recordedFor: recordedFor
        ) {
            retryCount.withLock { $0 += 1 }
            onRetry()
            try? await Task.sleep(for: retryTime)
            return retryResult
        }
    }
}

/// Handles the session's events like `Type4MeApp`, as far as the bar is concerned.
@MainActor
private final class BarStub {
    let app = AppState()
    private let ask: AskAnythingCoordinator?
    private(set) var ignored: [RecognitionEvent] = []

    init(ask: AskAnythingCoordinator? = nil) { self.ask = ask }

    func follow(_ session: RecognitionSession) async {
        let (events, continuation) = AsyncStream<RecognitionEvent>.makeStream()
        await session.setOnASREvent { continuation.yield($0) }
        Task { for await event in events { handle(event) } }
    }

    private func handle(_ event: RecognitionEvent) {
        guard app.accepts(event) else {
            ignored.append(event)
            return
        }
        switch event {
        case .sessionReady(let generation): app.markRecordingReady(generation: generation)
        case .startBlocked: if app.showStartBlocked() { ask?.recordingDidEnd(.cancel) }
        case .transcript(let transcript): app.setLiveTranscript(transcript)
        case .completed:
            ask?.recordingDidEnd(.finish)
            app.stopRecording()
        case .processingResult(let text): app.showProcessingResult(text)
        case .finalized(let text, let injection, let llmFailed):
            app.finalize(text: text, outcome: injection, llmFailed: llmFailed)
        case .error(let error):
            app.showError("\(error)")
            ask?.recordingDidEnd(.cancel)
        default: break
        }
    }
}

/// A provider that accepts endAudio but may omit its final event, matching the
/// reported StepFun trace. No microphone, network, or credentials are used.
private actor FinishingASRStub: SpeechRecognizer {
    private enum StubError: Error { case transportFailure }
    private let stream: AsyncStream<RecognitionEvent>
    private let continuation: AsyncStream<RecognitionEvent>.Continuation
    private let endAudioFails: Bool
    private let emitsError: Bool
    private let finalText: String?
    private let finalDelay: Duration
    private let endAudioTime: Duration
    private let partialEvery: Duration?
    private let onEndAudio: @Sendable () -> Void
    private var finalTask: Task<Void, Never>?
    private(set) var disconnectCount = 0

    init(
        endAudioFails: Bool = false,
        emitsError: Bool = false,
        finalText: String? = nil,
        finalDelay: Duration = .zero,
        endAudioTime: Duration = .zero,
        partialEvery: Duration? = nil,
        onEndAudio: @escaping @Sendable () -> Void = {}
    ) {
        (stream, continuation) = AsyncStream.makeStream()
        self.endAudioFails = endAudioFails
        self.emitsError = emitsError
        self.finalText = finalText
        self.finalDelay = finalDelay
        self.endAudioTime = endAudioTime
        self.partialEvery = partialEvery
        self.onEndAudio = onEndAudio
    }

    var events: AsyncStream<RecognitionEvent> { stream }
    func connect(config: any ASRProviderConfig, options: ASRRequestOptions) async throws {}
    func sendAudio(_ data: Data) async throws {}
    func endAudio() async throws {
        onEndAudio()
        if endAudioFails { throw StubError.transportFailure }
        try? await Task.sleep(for: endAudioTime)
        if let partialEvery {
            let continuation = continuation
            finalTask = Task {
                while !Task.isCancelled {
                    continuation.yield(.transcript(RecognitionTranscript(
                        confirmedSegments: [], partialText: "text so far", authoritativeText: "", isFinal: false
                    )))
                    try? await Task.sleep(for: partialEvery)
                }
            }
        }
        if emitsError {
            continuation.yield(.error(StubError.transportFailure))
            continuation.finish()
        }
        if let finalText {
            let continuation = continuation
            let delay = finalDelay
            finalTask = Task {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                continuation.yield(.transcript(RecognitionTranscript(
                    confirmedSegments: [], partialText: "", authoritativeText: finalText, isFinal: true
                )))
                continuation.yield(.completed)
                continuation.finish()
            }
        }
    }
    func disconnect() async {
        disconnectCount += 1
        finalTask?.cancel()
        finalTask = nil
        continuation.finish()
    }
}
