import XCTest
import os
@testable import Type4Me
import Type4MeIntelliSenseCore

final class RecordingCancellationTests: XCTestCase {
    /// It takes some 0.05 s, but the first recording in a process 0.5 s, and longer on
    /// a busy machine. One that waits for the cancelled recording takes 2.6 s or more.
    private static let atOnce: Duration = .milliseconds(1500)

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

    /// Whoever pressed Escape gets the text so far at once. Without any text the
    /// recording would be lost, so it is recognized again.
    func testCancelledStreamIsRecognizedAgainOnlyWithoutText() async throws {
        let failures: [(String, FinishingASRStub, FinishingASRStub, Bool, Bool, Bool)] = [
            ("end packet failed", .init(endAudioFails: true), .init(endAudioFails: true), false, false, true),
            ("stream error", .init(emitsError: true), .init(emitsError: true), false, false, true),
            ("upload failed", .init(), .init(), true, false, true),
            ("audio left unsent", .init(), .init(), false, true, true),
            ("never connected", .init(), .init(), false, false, false),
        ]
        try await inParallel(failures) { name, client, otherClient, uploadFailed, isStuck, connected in
            for (client, spoken) in [(client, "text so far"), (otherClient, nil)] {
                let retryCount = OSAllocatedUnfairLock(initialState: 0)
                let session = try await self.makeSession(
                    client: client, retryCount: retryCount, uploadFailed: uploadFailed,
                    audioSender: isStuck ? Self.stuckSender() : nil, connected: connected,
                    retryResult: "recovered speech"
                )
                if let spoken { await session.ingestASREventForTesting(.transcript(Self.partial(spoken))) }

                await session.abortInjection()
                await session.stopRecording()

                XCTAssertEqual(retryCount.withLock { $0 }, spoken == nil ? 1 : 0, name)
                let text = await session.stoppedTextForTesting()
                XCTAssertEqual(text, spoken ?? "recovered speech", name)
                let canStart = await session.canStartRecording
                XCTAssertTrue(canStart, name)
            }
        }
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

    /// The end packet is stuck. At the limit the recording is recognized again.
    func testShortRecordingWithoutTextEndsAtTheLimitToo() async throws {
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(
            client: FinishingASRStub(endAudioTime: .seconds(20)), retryCount: retryCount, provider: .volcano,
            retryResult: "recovered speech"
        )
        // `.ready` restarts the recording clock, which makes it a short recording.
        await session.ingestASREventForTesting(.ready)

        let start = ContinuousClock.now
        await session.abortInjection()
        await session.stopRecording()

        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(3700))
        XCTAssertEqual(retryCount.withLock { $0 }, 1)
        let text = await session.stoppedTextForTesting()
        XCTAssertEqual(text, "recovered speech")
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

    /// Nothing else brings any text, so the limit does not end this retry. The next
    /// recording does not wait for it: the text follows in the background.
    func testEscapeDuringARetryWithoutTextWaitsForItsResult() async throws {
        for pressedAgain in [false, true] {
            let retryStarted = expectation(description: "retry started")
            let session = try await makeSession(
                client: FinishingASRStub(emitsError: true), retryCount: OSAllocatedUnfairLock(initialState: 0),
                retryResult: "retried", retryTime: .milliseconds(3600), onRetry: { retryStarted.fulfill() }
            )
            let stopTask = Task { await session.stopRecording() }
            await fulfillment(of: [retryStarted], timeout: 5)

            await session.abortInjection()
            if pressedAgain { await session.finishCancelledRecordingEarly() }
            let start = ContinuousClock.now
            await stopTask.value

            guard pressedAgain else {
                let text = await session.stoppedTextForTesting()
                XCTAssertEqual(text, "retried")
                continue
            }
            XCTAssertLessThan(ContinuousClock.now - start, Self.atOnce)
            let text = await self.backgroundText(of: session)
            XCTAssertEqual(text, "retried")
        }
    }

    func testNewRecordingStartsRightAfterACancelledOne() async throws {
        let cases = ClipboardOutputPolicy.allCases.flatMap { [($0, true), ($0, false)] }
        try await inParallel(cases) { policy, hasText in
            let session = try await self.makeSession(
                client: FinishingASRStub(), retryCount: OSAllocatedUnfairLock(initialState: 0), provider: .volcano,
                policy: policy, retryResult: "retried",
                // Without text the recording is recognized again after the limit.
                retryTime: hasText ? .seconds(5) : .seconds(1), audioEngine: MockAudioCaptureEngine()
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
            let hidden = await session.abortInjection()
            XCTAssertTrue(hidden)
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

    // MARK: - The next recording requested while a cancelled one is finished

    /// Text mode with AI.
    private static let polish = ProcessingMode(id: UUID(), name: "Polish", prompt: "Polish: {text}", isBuiltin: false)

    /// Requests the next recording like the app does when a shortcut is pressed.
    /// Returns how long it took until it recorded.
    private func recordNext(_ session: RecognitionSession, _ message: String) async -> Duration {
        await session.setOnASREvent { event in
            if case .startBlocked = event { XCTFail("blocked: \(message)") }
        }
        let start = ContinuousClock.now
        await session.finishCancelledRecordingEarly()
        let ready = await session.awaitIdle()
        XCTAssertTrue(ready, message)
        await session.setInjectedASRClientForTesting(FinishingASRStub())
        await session.startRecording(mode: .direct)
        let elapsed = ContinuousClock.now - start
        let state = await session.state
        XCTAssertEqual(state, .recording, message)
        return elapsed
    }

    /// Whatever the cancelled recording waits for, the text so far has to do, and
    /// the AI is not asked any more.
    func testNextRecordingEndsTheWaitOfACancelledOne() async throws {
        let stuckSender = Task<Void, Never> { try? await Task.sleep(for: .seconds(30)) }
        defer { stuckSender.cancel() }
        let cases: [(String, ASRProvider, FinishingASRStub, Task<Void, Never>?, TimeInterval, Duration)] = [
            ("quiet", .volcano, FinishingASRStub(), nil, 10, .milliseconds(370)),
            ("quiet, other provider", .stepfun, FinishingASRStub(), nil, 10, .milliseconds(370)),
            ("more text", .volcano, FinishingASRStub(partialEvery: .milliseconds(100)), nil, 10, .milliseconds(370)),
            ("end packet stuck", .volcano, FinishingASRStub(endAudioTime: .seconds(20)), nil, 10, .milliseconds(370)),
            ("short recording", .volcano, FinishingASRStub(), nil, 2, .milliseconds(370)),
            ("upload stuck", .volcano, FinishingASRStub(), stuckSender, 10, .milliseconds(370)),
            ("right after Escape", .volcano, FinishingASRStub(), nil, 10, .zero),
        ]
        try await inParallel(cases) { name, provider, client, sender, recordedFor, delay in
            let retryCount = OSAllocatedUnfairLock(initialState: 0)
            let ai = CommandAIStub(reply: "polished")
            let session = try await self.makeSession(
                client: client, retryCount: retryCount, provider: provider, audioSender: sender,
                retryResult: "retried", audioEngine: MockAudioCaptureEngine(), recordedFor: recordedFor, ai: ai
            )
            await session.ingestASREventForTesting(.transcript(Self.partial("text so far")))
            await session.abortInjection()
            let stopTask = Task { await session.stopRecording() }
            try await Task.sleep(for: delay)

            let elapsed = await self.recordNext(session, name)
            XCTAssertLessThan(elapsed, Self.atOnce, name)
            let text = await session.stoppedTextForTesting()
            XCTAssertEqual(text, "text so far", name)
            XCTAssertEqual(retryCount.withLock { $0 }, 0, name)

            // Nothing left over from the cancelled recording may end the new one.
            await stopTask.value
            try await Task.sleep(for: .milliseconds(300))
            let later = await session.state
            XCTAssertEqual(later, .recording, name)
            let requests = await ai.texts.count
            XCTAssertEqual(requests, 0, name)
            await session.cancelRecording()
        }
    }

    /// The next recording can be requested before the stop flow has even begun.
    /// The AI is not even asked then.
    func testNextRecordingRequestedBeforeTheCancelledOneStops() async throws {
        let ai = CommandAIStub(reply: "polished")
        let session = try await makeSession(
            client: FinishingASRStub(), retryCount: OSAllocatedUnfairLock(initialState: 0), provider: .volcano, ai: ai
        )
        await session.ingestASREventForTesting(.transcript(Self.partial("text so far")))
        await session.abortInjection()
        await session.finishCancelledRecordingEarly()
        let start = ContinuousClock.now
        await session.stopRecording()
        XCTAssertLessThan(ContinuousClock.now - start, Self.atOnce)
        let text = await session.stoppedTextForTesting()
        XCTAssertEqual(text, "text so far")
        // A request would run in a task of its own.
        try await Task.sleep(for: .milliseconds(200))
        let requests = await ai.texts.count
        XCTAssertEqual(requests, 0)
    }

    /// The way through the app: a URL, the menu and shortcuts all request a
    /// recording there.
    @MainActor
    func testAppEndsACancelledRecordingWhenTheNextOneIsRequested() async throws {
        let session = try await makeSession(
            client: FinishingASRStub(), retryCount: OSAllocatedUnfairLock(initialState: 0), provider: .volcano,
            audioEngine: MockAudioCaptureEngine()
        )
        let app = AppDelegate(session: session)
        await session.ingestASREventForTesting(.transcript(Self.partial("text so far")))
        await session.abortInjection()
        let stopTask = Task { await session.stopRecording() }
        try await Task.sleep(for: .milliseconds(370))
        await session.setInjectedASRClientForTesting(FinishingASRStub())

        app.application(NSApplication.shared, open: [try XCTUnwrap(URL(string: "type4me://start"))])
        XCTAssertEqual(app.appState.barPhase, .preparing)
        // Otherwise it starts once the limit after Escape is reached, 2.6 s from now.
        try await Task.sleep(for: .milliseconds(1000))
        let state = await session.state
        XCTAssertEqual(state, .recording)
        let text = await session.stoppedTextForTesting()
        XCTAssertEqual(text, "text so far")
        await stopTask.value
        await session.cancelRecording()
    }

    func testNextRecordingEndsTheRetryOfACancelledOne() async throws {
        let retryStarted = expectation(description: "retry started")
        let session = try await makeSession(
            client: FinishingASRStub(emitsError: true), retryCount: OSAllocatedUnfairLock(initialState: 0),
            retryResult: "retried", retryTime: .seconds(30), onRetry: { retryStarted.fulfill() },
            audioEngine: MockAudioCaptureEngine()
        )
        await session.ingestASREventForTesting(.transcript(Self.partial("text so far")))
        Task { await session.stopRecording() }
        await fulfillment(of: [retryStarted], timeout: 5)
        await session.abortInjection()

        let elapsed = await recordNext(session, "retry")
        XCTAssertLessThan(elapsed, Self.atOnce)
        let text = await session.stoppedTextForTesting()
        XCTAssertEqual(text, "text so far")
        await session.cancelRecording()
    }

    /// Only Volcano does without, see `testNextRecordingStartsAtOnceWithoutAnyText`.
    func testCancelledRecordingWithoutTextWaitsForItsFirstText() async throws {
        for recordedFor in [2.0, 10] {
            let session = try await makeSession(
                client: FinishingASRStub(), retryCount: OSAllocatedUnfairLock(initialState: 0), provider: .stepfun,
                audioEngine: MockAudioCaptureEngine(), recordedFor: recordedFor
            )
            await session.abortInjection()
            Task { await session.stopRecording() }
            try await Task.sleep(for: .milliseconds(100))
            Task {
                try await Task.sleep(for: .milliseconds(700))
                await session.ingestASREventForTesting(.transcript(Self.partial("first text")))
            }
            let elapsed = await recordNext(session, "recorded for \(recordedFor)")
            XCTAssertGreaterThan(elapsed, .milliseconds(650))
            XCTAssertLessThan(elapsed, .milliseconds(1200))
            let text = await session.stoppedTextForTesting()
            XCTAssertEqual(text, "first text")
            await session.cancelRecording()
        }
    }

    /// The upload brings the only text there is, so it is waited for. The AI is not.
    func testNextRecordingWaitsForTheUploadOfACancelledOne() async throws {
        let ai = CommandAIStub(reply: "polished", time: .seconds(10))
        let session = try await makeSession(
            client: FinishingASRStub(finalText: "uploaded speech", endAudioTime: .milliseconds(1500)),
            retryCount: OSAllocatedUnfairLock(initialState: 0), recognitionMode: .batch,
            audioEngine: MockAudioCaptureEngine(), ai: ai
        )
        // A preview that local recognition shows does not replace the upload.
        await session.ingestASREventForTesting(.transcript(Self.partial("preview")))
        await session.abortInjection()
        Task { await session.stopRecording() }
        try await Task.sleep(for: .milliseconds(300))

        let elapsed = await recordNext(session, "batch")
        XCTAssertGreaterThan(elapsed, .milliseconds(1000))
        XCTAssertLessThan(elapsed, .milliseconds(1700))
        let text = await session.stoppedTextForTesting()
        XCTAssertEqual(text, "uploaded speech")
        let asked = await ai.texts
        XCTAssertEqual(asked, [])
        await session.cancelRecording()
    }

    func testNextRecordingEndsTheAIOfACancelledOne() async throws {
        for (mode, policy) in [
            (ASRRecognitionMode.streaming, ClipboardOutputPolicy.cancelProcessed),
            (.streaming, .alwaysCopy), (.batch, .cancelProcessed), (.batch, .alwaysCopy),
        ] {
            let message = "\(mode) \(policy)"
            let asked = expectation(description: "asked")
            let ai = CommandAIStub(reply: "polished", time: .seconds(10), onAsked: { asked.fulfill() })
            let session = try await makeSession(
                client: FinishingASRStub(finalText: "raw text"), retryCount: OSAllocatedUnfairLock(initialState: 0),
                recognitionMode: mode, policy: policy, audioEngine: MockAudioCaptureEngine(), ai: ai
            )
            await session.abortInjection()
            Task { await session.stopRecording() }
            await fulfillment(of: [asked], timeout: 5)

            let elapsed = await recordNext(session, message)
            XCTAssertLessThan(elapsed, Self.atOnce, message)
            let text = await session.stoppedTextForTesting()
            XCTAssertEqual(text, "raw text", message)
            await session.cancelRecording()
        }
    }

    /// Only the recording it was requested during ends early, not the one after it.
    func testCancelledRecordingAfterOneThatEndedEarlyIsProcessedAgain() async throws {
        let session = try await makeSession(
            client: FinishingASRStub(), retryCount: OSAllocatedUnfairLock(initialState: 0), provider: .volcano,
            audioEngine: MockAudioCaptureEngine(), ai: CommandAIStub(reply: "polished")
        )
        await session.ingestASREventForTesting(.transcript(Self.partial("text so far")))
        await session.abortInjection()
        Task { await session.stopRecording() }
        try await Task.sleep(for: .milliseconds(100))
        _ = await recordNext(session, "first")

        try await prepareStop(
            of: session, client: FinishingASRStub(finalText: "raw text"), retryCount: OSAllocatedUnfairLock(initialState: 0)
        )
        await session.setPurposeForTesting(.input(Self.polish), mode: Self.polish)
        await session.abortInjection()
        await session.stopRecording()
        let text = await session.stoppedTextForTesting()
        XCTAssertEqual(text, "polished")
    }

    /// Also when the AI is asked a second time, because its first answer was not
    /// in the target language. The original text is kept then, not an error.
    func testNextRecordingEndsTheTranslationOfACancelledOne() async throws {
        for quickReplies in [0, 1] {
            let asked = expectation(description: "asked")
            asked.expectedFulfillmentCount = quickReplies + 1
            let ai = CommandAIStub(
                reply: "这不是英文，这是一句很长的中文回答。", time: .seconds(10), quickReplies: quickReplies,
                onAsked: { asked.fulfill() }
            )
            let session = try await makeSession(
                client: FinishingASRStub(), retryCount: OSAllocatedUnfairLock(initialState: 0),
                audioEngine: MockAudioCaptureEngine(), ai: ai
            )
            let mode = ProcessingMode.translationForFreshInstall
            await session.setPurposeForTesting(.input(mode), mode: mode)
            try await session.freezeTranslationModeForTesting(mode)
            await session.ingestASREventForTesting(.transcript(RecognitionTranscript(
                confirmedSegments: ["今天下午三点开会"], partialText: "", authoritativeText: "今天下午三点开会", isFinal: true
            )))
            await session.abortInjection()
            Task { await session.stopRecording() }
            await fulfillment(of: [asked], timeout: 5)

            let elapsed = await recordNext(session, "\(quickReplies)")
            XCTAssertLessThan(elapsed, Self.atOnce, "\(quickReplies)")
            let text = await session.stoppedTextForTesting()
            XCTAssertEqual(text, "今天下午三点开会", "\(quickReplies)")
            await session.cancelRecording()
        }
    }

    /// Nothing changes unless Escape cancelled a dictation: neither for a recording
    /// that was stopped normally, nor for a question, which is still asked.
    func testNextRecordingLeavesOtherRecordingsAlone() async throws {
        // Stopped normally, while its text is awaited.
        let listening = try await makeSession(
            client: FinishingASRStub(finalText: "all of the text", finalDelay: .milliseconds(1200)),
            retryCount: OSAllocatedUnfairLock(initialState: 0), provider: .volcano
        )
        await listening.ingestASREventForTesting(.transcript(Self.partial("all of")))
        let listeningStop = Task { await listening.stopRecording() }
        try await Task.sleep(for: .milliseconds(200))
        await listening.finishCancelledRecordingEarly()
        await listeningStop.value
        let listened = await listening.stoppedTextForTesting()
        XCTAssertEqual(listened, "all of the text")

        // Stopped normally, while the AI works.
        let asked = expectation(description: "asked")
        let ai = CommandAIStub(reply: "polished", time: .milliseconds(800), onAsked: { asked.fulfill() })
        let polishing = try await makeSession(
            client: FinishingASRStub(finalText: "raw text"), retryCount: OSAllocatedUnfairLock(initialState: 0), ai: ai
        )
        let polishingStop = Task { await polishing.stopRecording() }
        await fulfillment(of: [asked], timeout: 5)
        await polishing.finishCancelledRecordingEarly()
        await polishingStop.value
        let polished = await polishing.stoppedTextForTesting()
        XCTAssertEqual(polished, "polished")

        // Cancelled, but only the next recording ends the AI early.
        let cancelledAI = CommandAIStub(reply: "polished", time: .milliseconds(800))
        let cancelled = try await makeSession(
            client: FinishingASRStub(finalText: "raw text"),
            retryCount: OSAllocatedUnfairLock(initialState: 0), ai: cancelledAI
        )
        await cancelled.abortInjection()
        await cancelled.stopRecording()
        let processed = await cancelled.stoppedTextForTesting()
        XCTAssertEqual(processed, "polished")

        // A cancelled question.
        let question = try await makeSession(
            client: FinishingASRStub(finalText: "why is the sky blue", finalDelay: .milliseconds(1200)),
            retryCount: OSAllocatedUnfairLock(initialState: 0), provider: .volcano
        )
        let answers = CommandAIStub(reply: "answer")
        await question.setInjectedLLMClientForTesting(answers)
        await question.setPurposeForTesting(.input(.selectionAsk), mode: .selectionAsk)
        await question.ingestASREventForTesting(.transcript(Self.partial("why is")))
        await question.abortInjection()
        let questionStop = Task { await question.stopRecording() }
        try await Task.sleep(for: .milliseconds(200))
        await question.finishCancelledRecordingEarly()
        await questionStop.value
        let texts = await answers.texts
        XCTAssertEqual(texts.count, 1)
        XCTAssertTrue(texts.first?.contains("why is the sky blue") == true, "\(texts)")
    }

    /// What was recognized goes to the clipboard and the history as always. It is
    /// never typed, and without any text both stay as they are.
    func testCancelledRecordingThatEndsEarlyIsStillKept() async throws {
        let texts: [(String, ASRProvider, TimeInterval, [String], String?)] = [
            ("text", .volcano, 10, ["text so far"], "text so far"),
            ("cleared by the provider", .volcano, 10, ["text so far", "  "], "text so far"),
            ("cleared, short recording", .stepfun, 2, ["text so far", "  "], "text so far"),
            ("nothing", .volcano, 10, [], nil),
        ]
        // One after the other: pasteboards block their thread, and used on every
        // thread of the pool at once they wait for each other forever.
        for policy in ClipboardOutputPolicy.allCases { for item in texts {
            let (name, provider, recordedFor, updates, expected) = item
            let message = "\(policy) \(name)"
            // Without any text every policy waits for the limit; once is enough.
            if expected == nil, policy != .alwaysCopy { continue }
            let output = OutputStub()
            defer { output.remove() }
            let session = Self.isolatedSession(injectionEngine: output.engine, historyStore: output.history)
            try await self.prepareStop(
                of: session, client: FinishingASRStub(), retryCount: OSAllocatedUnfairLock(initialState: 0),
                provider: provider, policy: policy, recordedFor: recordedFor, capturesOutput: false
            )
            await session.setInjectedLLMClientForTesting(CommandAIStub(reply: "polished"))
            await session.setPurposeForTesting(.input(Self.polish), mode: Self.polish)
            for update in updates { await session.ingestASREventForTesting(.transcript(Self.partial(update))) }
            await session.abortInjection()
            let stopTask = Task { await session.stopRecording() }
            try await Task.sleep(for: .milliseconds(200))
            let elapsed = await self.recordNext(session, message)
            if expected != nil { XCTAssertLessThan(elapsed, .milliseconds(1000), message) }
            await stopTask.value

            let copied = expected != nil && policy != .neverCopy
            XCTAssertEqual(output.pasteboard.string(forType: .string), copied ? expected : "copied before", message)
            let records = await output.history.fetchAll()
            XCTAssertEqual(records.map(\.finalText), expected.map { [$0] } ?? [], message)
            XCTAssertEqual(records.compactMap(\.processedText), [], message)
            XCTAssertEqual(records.map(\.status), expected == nil ? [] : [policy.cancelledHistoryStatus], message)
            XCTAssertEqual(output.typed.withLock { $0 }, 0, message)
            await session.cancelRecording()
        } }
    }

    /// Escape before the service has returned anything: the recording is recognized
    /// again, and its text goes to the clipboard and the history, whether or not
    /// the next recording is requested meanwhile.
    func testRecordingCancelledBeforeAnyTextIsStillKept() async throws {
        // All of them take longer than the limit after Escape.
        let cases: [(String, Bool, Bool, Duration, Duration, TimeInterval)] = [
            ("never connected", false, false, .zero, .milliseconds(3300), 1.1),
            ("no audio sent", true, true, .zero, .milliseconds(1000), 1.1),
            ("part of the audio sent", true, false, .seconds(20), .milliseconds(300), 1.1),
            // Volcano ends every session with a last response. Without one it may not
            // have heard everything, although all of the audio went out.
            ("no last response", true, false, .zero, .milliseconds(300), 10),
        ]
        for (name, connected, isStuck, endAudioTime, retryTime, recordedFor) in cases { for pressedAgain in [false, true] {
            let message = "\(name), pressed again: \(pressedAgain)"
            let output = OutputStub()
            defer { output.remove() }
            let session = Self.isolatedSession(injectionEngine: output.engine, historyStore: output.history)
            let retryCount = OSAllocatedUnfairLock(initialState: 0)
            try await prepareStop(
                of: session, client: FinishingASRStub(endAudioTime: endAudioTime), retryCount: retryCount,
                provider: .volcano, audioSender: isStuck ? Self.stuckSender() : nil, connected: connected, retryResult: "recovered speech",
                retryTime: retryTime, recordedFor: recordedFor, capturesOutput: false
            )
            await session.abortInjection()
            let stopTask = Task { await session.stopRecording() }
            if pressedAgain {
                try await Task.sleep(for: .milliseconds(370))
                _ = await recordNext(session, message)
            }
            await stopTask.value
            if pressedAgain { await output.waitForHistory(["recovered speech"]) }

            XCTAssertEqual(retryCount.withLock { $0 }, 1, message)
            XCTAssertEqual(output.pasteboard.string(forType: .string), "recovered speech", message)
            let records = await output.history.fetchAll()
            XCTAssertEqual(records.map(\.finalText), ["recovered speech"], message)
            XCTAssertEqual(records.map(\.status), [ClipboardOutputPolicy.cancelProcessed.cancelledHistoryStatus], message)
            XCTAssertEqual(output.typed.withLock { $0 }, 0, message)
            await session.cancelRecording()
        } }
    }

    // MARK: - Escape before the first text, with a network that stalls

    /// Sending succeeded, but the audio is stuck in the network, and the first word
    /// arrives only after Escape. The rest of the recording must not get lost, and the
    /// next one must not have to wait for it.
    func testRecordingCancelledBeforeItsFirstTextIsCompleted() async throws {
        struct Case {
            let name: String
            /// After Escape. Nothing arrives if nil.
            let firstWord: Duration?
            let pressedAgain: Bool
            var retryTime: Duration = .seconds(1)
            let maxWait: Duration
            var policy = ClipboardOutputPolicy.cancelProcessed
        }
        let cases = [
            // What follows would come after the limit.
            Case(name: "first word just before the limit", firstWord: .milliseconds(2800), pressedAgain: false,
                 maxWait: .milliseconds(4600)),
            Case(name: "no text", firstWord: nil, pressedAgain: false, maxWait: .milliseconds(4600)),
            // The bar goes away 6 seconds after Escape at the latest.
            Case(name: "first word, slow retry", firstWord: .milliseconds(2800), pressedAgain: false,
                 retryTime: .milliseconds(4500), maxWait: .milliseconds(6800)),
            Case(name: "no text, slow retry", firstWord: nil, pressedAgain: false,
                 retryTime: .milliseconds(4500), maxWait: .milliseconds(6800)),
            Case(name: "no text, pressed again", firstWord: nil, pressedAgain: true, maxWait: .milliseconds(1900)),
            Case(name: "first word, pressed again", firstWord: .milliseconds(200), pressedAgain: true,
                 maxWait: .milliseconds(1900), policy: .neverCopy),
        ]
        try await inParallel(cases) { item in
            let message = item.name
            let policy = item.policy
            let output = OutputStub()
            defer { output.remove() }
            let session = Self.isolatedSession(injectionEngine: output.engine, historyStore: output.history)
            let retryCount = OSAllocatedUnfairLock(initialState: 0)
            try await self.prepareStop(
                of: session, client: FinishingASRStub(), retryCount: retryCount, provider: .volcano, policy: policy,
                retryResult: "the whole sentence", retryTime: item.retryTime, recordedFor: 2, capturesOutput: false
            )
            let start = ContinuousClock.now
            await session.abortInjection()
            let stopTask = Task { await session.stopRecording() }
            if let firstWord = item.firstWord {
                Task {
                    try await Task.sleep(for: firstWord)
                    await session.ingestASREventForTesting(.transcript(Self.partial("the")))
                }
            }
            if item.pressedAgain {
                try await Task.sleep(for: .milliseconds(370))
                _ = await self.recordNext(session, message)
                XCTAssertLessThan(ContinuousClock.now - start, item.maxWait, message)
            }
            await stopTask.value
            XCTAssertLessThan(ContinuousClock.now - start, item.maxWait, message)
            await output.waitForHistory(["the whole sentence"])

            let records = await output.history.fetchAll()
            XCTAssertEqual(records.map(\.rawText), ["the whole sentence"], message)
            XCTAssertEqual(records.map(\.finalText), ["the whole sentence"], message)
            XCTAssertEqual(records.map(\.characterCount), ["the whole sentence".count], message)
            XCTAssertEqual(records.map(\.status), [policy.cancelledHistoryStatus], message)
            XCTAssertEqual(
                output.pasteboard.string(forType: .string),
                policy == .neverCopy ? "copied before" : "the whole sentence", message
            )
            XCTAssertEqual(retryCount.withLock { $0 }, 1, message)
            XCTAssertEqual(output.typed.withLock { $0 }, 0, message)
            if item.pressedAgain {
                let state = await session.state
                XCTAssertEqual(state, .recording, message)
            }
            await session.cancelRecording()
        }
    }

    /// The AI is for the whole text. While that is still being recognized, the bar does
    /// not wait for what the AI makes of the first words.
    func testFirstWordsOfAnUnfinishedRecordingAreNotSentToTheAI() async throws {
        let cases: [(String, String?, Duration, Duration, asked: [String], text: String, background: String?, retries: Int)] = [
            ("slow retry", "the whole sentence", .milliseconds(4500), .milliseconds(6800), [], "the", "the whole sentence", 1),
            ("failed retry", nil, .milliseconds(300), .milliseconds(4300), [], "the", nil, 2),
            ("quick retry", "the whole sentence", .milliseconds(300), .milliseconds(6800), ["the whole sentence"], "polished", nil, 1),
            // Then there is nothing more to come.
            ("retry without speech", "", .milliseconds(300), .milliseconds(6800), ["the"], "polished", nil, 1),
        ]
        try await inParallel(cases) { name, retryResult, retryTime, maxWait, asked, expected, background, retries in
            let retryCount = OSAllocatedUnfairLock(initialState: 0)
            let ai = CommandAIStub(reply: "polished", time: .milliseconds(1500))
            let session = try await self.makeSession(
                client: FinishingASRStub(), retryCount: retryCount, provider: .volcano,
                retryResult: retryResult, retryTime: retryTime, ai: ai
            )
            let start = ContinuousClock.now
            await session.abortInjection()
            let stopTask = Task { await session.stopRecording() }
            try await Task.sleep(for: .milliseconds(2800))
            await session.ingestASREventForTesting(.transcript(Self.partial("the")))
            await stopTask.value
            XCTAssertLessThan(ContinuousClock.now - start, maxWait, name)
            let text = await session.stoppedTextForTesting()
            XCTAssertEqual(text, expected, name)
            let requests = await ai.texts
            XCTAssertEqual(requests, asked, name)

            // Longer than what is left of the retry, or the pause before another one.
            try await Task.sleep(for: .milliseconds(2700))
            let later = await session.backgroundTextForTesting
            XCTAssertEqual(later, background, name)
            XCTAssertEqual(retryCount.withLock { $0 }, retries, name)
            let state = await session.state
            XCTAssertEqual(state, .idle, name)
        }
    }

    /// The server had everything and has finished, so there is nothing to repeat.
    func testFinishedRecordingCancelledBeforeItsFirstTextIsNotRepeated() async throws {
        let silence = RecognitionEvent.error(VolcProtocolError.serverError(code: VolcProtocolError.emptyAudioCode, message: ""))
        let text = RecognitionEvent.transcript(RecognitionTranscript(
            confirmedSegments: [], partialText: "", authoritativeText: "all of it", isFinal: true
        ))
        let cases: [(String, [RecognitionEvent], TimeInterval, Duration, String?)] = [
            ("complete text", [text, .completed], 2, .zero, "all of it"),
            ("no speech", [.completed], 2, .zero, nil),
            ("no speech, end packet not confirmed yet", [.completed], 2, .milliseconds(600), nil),
            ("empty audio", [silence, .completed], 2, .zero, nil),
            ("empty audio, end packet not confirmed yet", [silence, .completed], 2, .milliseconds(600), nil),
            ("no speech, long", [.completed], 10, .zero, nil),
            ("empty audio, long", [silence, .completed], 10, .zero, nil),
        ]
        try await inParallel(cases) { name, events, recordedFor, endAudioTime, expected in
            let retryCount = OSAllocatedUnfairLock(initialState: 0)
            let session = try await self.makeSession(
                client: FinishingASRStub(endAudioTime: endAudioTime), retryCount: retryCount, provider: .volcano,
                retryResult: "repeated", recordedFor: recordedFor
            )
            await session.setOnASREvent { event in
                switch event {
                case .cancelledTextMissing, .error: XCTFail(name)
                default: break
                }
            }
            await session.abortInjection()
            let stopTask = Task { await session.stopRecording() }
            try await Task.sleep(for: .milliseconds(300))
            for event in events { await session.ingestASREventForTesting(event) }
            await stopTask.value

            let text = await session.stoppedTextForTesting()
            XCTAssertEqual(text, expected, name)
            XCTAssertEqual(retryCount.withLock { $0 }, 0, name)
        }
    }

    /// "Empty audio" says nothing if the audio never got there.
    func testEmptyAudioAfterAFailedUploadIsRecognizedAgain() async throws {
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        let session = try await makeSession(
            client: FinishingASRStub(), retryCount: retryCount, provider: .volcano, uploadFailed: true,
            retryResult: "recovered speech"
        )
        await session.abortInjection()
        let stopTask = Task { await session.stopRecording() }
        try await Task.sleep(for: .milliseconds(100))
        await session.ingestASREventForTesting(.error(
            VolcProtocolError.serverError(code: VolcProtocolError.emptyAudioCode, message: "")
        ))
        await stopTask.value
        let text = await session.stoppedTextForTesting()
        XCTAssertEqual(text, "recovered speech")
        XCTAssertEqual(retryCount.withLock { $0 }, 1)
    }

    /// Volcano, whatever the cancelled recording is waiting for: as fast as with text.
    /// If nothing was said, recognizing it again finds that out and leaves no trace.
    func testNextRecordingStartsAtOnceWithoutAnyText() async throws {
        let cases: [(String, FinishingASRStub, Bool, TimeInterval, Duration, String)] = [
            ("no answer", FinishingASRStub(), false, 10, .milliseconds(370), "spoken"),
            ("no answer, short", FinishingASRStub(), false, 2, .milliseconds(370), "spoken"),
            ("end packet stuck", FinishingASRStub(endAudioTime: .seconds(20)), false, 10, .milliseconds(370), "spoken"),
            ("end packet stuck, short", FinishingASRStub(endAudioTime: .seconds(20)), false, 2, .milliseconds(370), "spoken"),
            ("upload stuck", FinishingASRStub(), true, 10, .milliseconds(370), "spoken"),
            ("right after Escape", FinishingASRStub(), false, 2, .zero, "spoken"),
            ("nothing said", FinishingASRStub(), false, 2, .milliseconds(370), ""),
        ]
        try await inParallel(cases) { name, client, isStuck, recordedFor, delay, heard in
            let retryCount = OSAllocatedUnfairLock(initialState: 0)
            let session = try await self.makeSession(
                client: client, retryCount: retryCount, provider: .volcano, audioSender: isStuck ? Self.stuckSender() : nil,
                retryResult: heard, retryTime: .milliseconds(1500), audioEngine: MockAudioCaptureEngine(), recordedFor: recordedFor
            )
            await session.abortInjection()
            let stopTask = Task { await session.stopRecording() }
            try await Task.sleep(for: delay)
            let elapsed = await self.recordNext(session, name)
            XCTAssertLessThan(elapsed, Self.atOnce, name)
            await session.setOnASREvent { event in
                if case .cancelledTextMissing = event { XCTFail(name) }
            }
            await stopTask.value

            // Longer than the retry and the pause before another one.
            try await Task.sleep(for: .milliseconds(3700))
            let text = await session.backgroundTextForTesting
            XCTAssertEqual(text, heard.isEmpty ? nil : heard, name)
            XCTAssertEqual(retryCount.withLock { $0 }, 1, name)
            let state = await session.state
            XCTAssertEqual(state, .recording, name)
            await session.cancelRecording()
        }
    }

    /// Other services cannot tell either whether they have finished: only the end of the
    /// stream or a final text that is not just one sentence says so.
    func testFirstWordsOfOtherServicesAreCompletedToo() async throws {
        let sentence = RecognitionTranscript(
            confirmedSegments: ["the"], partialText: "", authoritativeText: "the", isFinal: true
        )
        let cases: [(String, Bool, RecognitionTranscript, Int)] = [
            ("partial", false, Self.partial("the"), 1),
            ("one final sentence", true, sentence, 1),
            ("final text", false, sentence, 0),
        ]
        try await inParallel(cases) { name, marksSentences, transcript, retries in
            let retryCount = OSAllocatedUnfairLock(initialState: 0)
            let session = try await self.makeSession(
                client: FinishingASRStub(marksEverySentenceFinal: marksSentences), retryCount: retryCount,
                retryResult: "the whole sentence", audioEngine: MockAudioCaptureEngine()
            )
            await session.abortInjection()
            let stopTask = Task { await session.stopRecording() }
            try await Task.sleep(for: .milliseconds(100))
            await session.ingestASREventForTesting(.transcript(transcript))
            _ = await self.recordNext(session, name)
            await stopTask.value
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(retryCount.withLock { $0 }, retries, name)
            let text = await session.backgroundTextForTesting
            XCTAssertEqual(text, retries == 1 ? "the whole sentence" : nil, name)
            await session.cancelRecording()
        }
    }

    /// It would run next to the recognition of the following recording.
    func testRecognitionOnThisMacDoesNotGoOnInTheBackground() async throws {
        try await inParallel([ASRProvider.apple, .sherpa]) { provider in
            let retryCount = OSAllocatedUnfairLock(initialState: 0)
            let session = try await self.makeSession(
                client: FinishingASRStub(), retryCount: retryCount, provider: provider,
                retryResult: "repeated", audioEngine: MockAudioCaptureEngine()
            )
            await session.abortInjection()
            let stopTask = Task { await session.stopRecording() }
            try await Task.sleep(for: .milliseconds(100))
            await session.ingestASREventForTesting(.transcript(Self.partial("the")))
            await session.finishCancelledRecordingEarly()
            await stopTask.value
            try await Task.sleep(for: .milliseconds(300))
            let text = await session.backgroundTextForTesting
            XCTAssertNil(text, "\(provider)")
        }
    }

    // MARK: - What the background may change

    /// Cancels recording `number` before it has any text, and requests the next one.
    private func cancelWithoutText(
        _ number: Int, in session: RecognitionSession, retryTime: Duration, retryCount: OSAllocatedUnfairLock<Int> = .init(initialState: 0)
    ) async throws {
        try await prepareStop(
            of: session, client: FinishingASRStub(), retryCount: retryCount, provider: .volcano,
            retryResult: "whole \(number)", retryTime: retryTime, capturesOutput: false
        )
        await session.abortInjection()
        await session.finishCancelledRecordingEarly()
        await session.stopRecording()
    }

    /// Whichever is recognized first, the later recording ends up on the clipboard.
    func testClipboardKeepsTheLaterOfTwoCancelledRecordings() async throws {
        for (first, second) in [(Duration.milliseconds(300), Duration.milliseconds(900)), (.milliseconds(900), .milliseconds(300))] {
            let output = OutputStub()
            defer { output.remove() }
            let session = Self.isolatedSession(injectionEngine: output.engine, historyStore: output.history)
            try await cancelWithoutText(1, in: session, retryTime: first)
            try await cancelWithoutText(2, in: session, retryTime: second)
            try await Task.sleep(for: .milliseconds(1200))
            XCTAssertEqual(output.pasteboard.string(forType: .string), "whole 2")
            let records = await output.history.fetchAll()
            XCTAssertEqual(Set(records.map(\.finalText)), ["whole 1", "whole 2"])
        }
    }

    /// Escape again and again on a bad network: two at a time, and only so many wait.
    func testBackgroundWorkIsLimited() async throws {
        let output = OutputStub()
        defer { output.remove() }
        let session = Self.isolatedSession(injectionEngine: output.engine, historyStore: output.history)
        let missing = OSAllocatedUnfairLock(initialState: 0)
        await session.setOnASREvent { event in
            if case .cancelledTextMissing(keptFirstWords: false) = event { missing.withLock { $0 += 1 } }
        }
        let retryCount = OSAllocatedUnfairLock(initialState: 0)
        for number in 1...8 { try await cancelWithoutText(number, in: session, retryTime: .milliseconds(800), retryCount: retryCount) }
        XCTAssertLessThanOrEqual(retryCount.withLock { $0 }, RecognitionSession.maxBackgroundRecordings)

        await output.waitForHistory(["whole 8", "whole 7", "whole 6", "whole 5", "whole 2", "whole 1"], inAnyOrder: true)
        let records = await output.history.fetchAll()
        XCTAssertEqual(Set(records.map(\.finalText)), ["whole 1", "whole 2", "whole 5", "whole 6", "whole 7", "whole 8"])
        XCTAssertEqual(records.count, 6)
        XCTAssertEqual(missing.withLock { $0 }, 2, "the oldest ones that waited are reported")
        XCTAssertEqual(output.pasteboard.string(forType: .string), "whole 8")
        // The slots are free again.
        try await cancelWithoutText(9, in: session, retryTime: .zero)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(output.pasteboard.string(forType: .string), "whole 9")
    }

    /// It was recognized again before the next recording was requested, and only then had to wait.
    func testTextThatIsThereAlreadyIsNotGivenUp() async throws {
        for retryTime in [Duration.milliseconds(500), .seconds(20)] {
            let output = OutputStub()
            defer { output.remove() }
            let session = Self.isolatedSession(injectionEngine: output.engine, historyStore: output.history)
            let missing = OSAllocatedUnfairLock(initialState: 0)
            await session.setOnASREvent { event in
                if case .cancelledTextMissing = event { missing.withLock { $0 += 1 } }
            }
            for number in 1...2 { try await cancelWithoutText(number, in: session, retryTime: .seconds(3)) }
            try await prepareStop(
                of: session, client: FinishingASRStub(), retryCount: .init(initialState: 0), provider: .volcano,
                connected: false, retryResult: "whole 3", retryTime: retryTime, capturesOutput: false
            )
            await session.abortInjection()
            let stopTask = Task { await session.stopRecording() }
            try await Task.sleep(for: .milliseconds(200))
            await session.finishCancelledRecordingEarly()
            await stopTask.value
            try await Task.sleep(for: .milliseconds(500))
            for number in 4...7 { try await cancelWithoutText(number, in: session, retryTime: .zero) }

            let isThere = retryTime < .seconds(1)
            await output.waitForHistory((1...7).filter { isThere || $0 != 3 }.map { "whole \($0)" }, inAnyOrder: true)
            let texts = await output.history.fetchAll().map(\.finalText)
            XCTAssertEqual(texts.contains("whole 3"), isThere)
            XCTAssertEqual(texts.count, isThere ? 7 : 6)
            XCTAssertEqual(missing.withLock { $0 }, isThere ? 0 : 1)
        }
    }

    /// An update waits with its restart, but not for longer than necessary.
    @MainActor
    func testAppIsBusyWhileACancelledRecordingIsCompleted() async throws {
        _ = NSApplication.shared
        for retryResult in ["the whole sentence", nil, ""] {
            let session = try await makeSession(
                client: FinishingASRStub(), retryCount: OSAllocatedUnfairLock(initialState: 0), provider: .volcano,
                retryResult: retryResult, retryTime: .milliseconds(400)
            )
            let app = AppDelegate(session: session)
            XCTAssertFalse(app.appUpdater.isBusy())
            await session.abortInjection()
            await session.finishCancelledRecordingEarly()
            await session.stopRecording()
            let state = await session.state
            XCTAssertEqual(state, .idle)
            XCTAssertTrue(app.appUpdater.isBusy())
            // The failed one is tried again after 2 s.
            try await Task.sleep(for: .milliseconds(retryResult == nil ? 1500 : 700))
            XCTAssertEqual(app.appUpdater.isBusy(), retryResult == nil)
            if retryResult == nil { try await Task.sleep(for: .milliseconds(1700)) }
            XCTAssertFalse(app.appUpdater.isBusy())
        }
    }

    func testTextDeletedFromTheHistoryDoesNotComeBack() async throws {
        let output = OutputStub()
        defer { output.remove() }
        let session = Self.isolatedSession(injectionEngine: output.engine, historyStore: output.history)
        try await prepareStop(
            of: session, client: FinishingASRStub(), retryCount: OSAllocatedUnfairLock(initialState: 0),
            provider: .volcano, retryResult: "the whole sentence", retryTime: .milliseconds(700), capturesOutput: false
        )
        await session.abortInjection()
        let stopTask = Task { await session.stopRecording() }
        try await Task.sleep(for: .milliseconds(100))
        await session.ingestASREventForTesting(.transcript(Self.partial("the")))
        await session.finishCancelledRecordingEarly()
        await stopTask.value
        let saved = await output.history.fetchAll()
        XCTAssertEqual(saved.map(\.finalText), ["the"])
        for record in saved { await output.history.delete(id: record.id) }

        try await Task.sleep(for: .milliseconds(1000))
        XCTAssertEqual(output.pasteboard.string(forType: .string), "the whole sentence", "the background is done")
        let records = await output.history.fetchAll()
        XCTAssertEqual(records.map(\.finalText), [])
    }

    /// The next text is about to be pasted through the clipboard.
    func testClipboardIsLeftAloneWhileTheNextTextIsPasted() async throws {
        let output = OutputStub()
        defer { output.remove() }
        // Keeps the session just before the paste.
        let session = Self.isolatedSession(
            injectionEngine: output.engine, historyStore: output.history, settingsTime: .milliseconds(1200)
        )
        try await cancelWithoutText(1, in: session, retryTime: .milliseconds(500))
        try await prepareStop(
            of: session, client: FinishingASRStub(finalText: "next text"), retryCount: OSAllocatedUnfairLock(initialState: 0),
            provider: .volcano, capturesOutput: false
        )
        let stopTask = Task { await session.stopRecording() }
        await output.waitForHistory(["whole 1"])
        let state = await session.state
        XCTAssertEqual(state, .injecting)
        XCTAssertEqual(output.pasteboard.string(forType: .string), "copied before")
        await stopTask.value
        XCTAssertEqual(output.typed.withLock { $0 }, 1)
    }

    /// Copied after Escape, while the recording still waits for its text.
    func testClipboardChangedSinceEscapeIsLeftAlone() async throws {
        for firstWord in [true, false] {
            let output = OutputStub()
            defer { output.remove() }
            let session = Self.isolatedSession(injectionEngine: output.engine, historyStore: output.history)
            try await prepareStop(
                of: session, client: FinishingASRStub(), retryCount: OSAllocatedUnfairLock(initialState: 0),
                provider: .volcano, retryResult: "the whole sentence", retryTime: .milliseconds(300), capturesOutput: false
            )
            await session.abortInjection()
            let stopTask = Task { await session.stopRecording() }
            try await Task.sleep(for: .milliseconds(200))
            output.pasteboard.clearContents()
            output.pasteboard.setString("copied since", forType: .string)
            if firstWord { await session.ingestASREventForTesting(.transcript(Self.partial("the"))) }
            await session.finishCancelledRecordingEarly()
            await stopTask.value
            XCTAssertEqual(output.pasteboard.string(forType: .string), "copied since", "first word: \(firstWord)")
            await output.waitForHistory(["the whole sentence"])
            XCTAssertEqual(output.pasteboard.string(forType: .string), "copied since", "first word: \(firstWord)")
        }
    }

    /// The same without another press, when the bar stays until the text is there.
    func testClipboardChangedSinceEscapeIsLeftAloneByTheRestToo() async throws {
        let cases: [(String, before: String?, retryResult: String?, expected: String)] = [
            ("recognized again", nil, "the whole sentence", "the whole sentence"),
            ("text before Escape", "all of it", nil, "all of it"),
        ]
        try await inParallel(cases.flatMap { item in [true, false].map { (item, $0) } }) { item, copies in
            let message = "\(item.0), copies: \(copies)"
            let output = OutputStub()
            defer { output.remove() }
            let session = Self.isolatedSession(injectionEngine: output.engine, historyStore: output.history)
            let outcome = OSAllocatedUnfairLock<InjectionOutcome?>(initialState: nil)
            await session.setOnASREvent { event in
                if case .finalized(_, let injection, _) = event { outcome.withLock { $0 = injection } }
            }
            try await self.prepareStop(
                of: session, client: FinishingASRStub(), retryCount: OSAllocatedUnfairLock(initialState: 0),
                provider: .volcano, retryResult: item.retryResult, retryTime: .milliseconds(300), capturesOutput: false
            )
            if let before = item.before { await session.ingestASREventForTesting(.transcript(Self.partial(before))) }
            await session.abortInjection()
            let stopTask = Task { await session.stopRecording() }
            try await Task.sleep(for: .milliseconds(300))
            if copies {
                output.pasteboard.clearContents()
                output.pasteboard.setString("copied since", forType: .string)
            }
            await stopTask.value
            XCTAssertEqual(output.pasteboard.string(forType: .string), copies ? "copied since" : item.expected, message)
            XCTAssertEqual(outcome.withLock { $0 }, copies ? .discarded : .copiedToClipboard, message)
            let records = await output.history.fetchAll()
            XCTAssertEqual(records.map(\.finalText), [item.expected], message)
        }
    }

    /// Something copied in the meantime stays on the clipboard; the text is in the history.
    func testTextCompletedInTheBackgroundLeavesANewerClipboardAlone() async throws {
        let output = OutputStub()
        defer { output.remove() }
        let session = Self.isolatedSession(injectionEngine: output.engine, historyStore: output.history)
        try await prepareStop(
            of: session, client: FinishingASRStub(), retryCount: OSAllocatedUnfairLock(initialState: 0),
            provider: .volcano, retryResult: "the whole sentence", retryTime: .seconds(2), capturesOutput: false
        )
        await session.abortInjection()
        Task { await session.stopRecording() }
        try await Task.sleep(for: .milliseconds(100))
        await session.ingestASREventForTesting(.transcript(Self.partial("the")))
        _ = await recordNext(session, "newer clipboard")
        XCTAssertEqual(output.pasteboard.string(forType: .string), "the")
        output.pasteboard.clearContents()
        output.pasteboard.setString("copied since", forType: .string)

        await output.waitForHistory(["the whole sentence"])
        XCTAssertEqual(output.pasteboard.string(forType: .string), "copied since")
        await session.cancelRecording()
    }

    /// The network stays down. The recording is tried twice, and the bar says that text
    /// is missing as soon as it is free.
    @MainActor
    func testRecordingThatCannotBeCompletedIsReported() async throws {
        for firstWord in [true, false] {
            let retryCount = OSAllocatedUnfairLock(initialState: 0)
            let output = OutputStub()
            defer { output.remove() }
            let session = Self.isolatedSession(injectionEngine: output.engine, historyStore: output.history)
            try await prepareStop(
                of: session, client: FinishingASRStub(emitsError: !firstWord), retryCount: retryCount,
                provider: .volcano, capturesOutput: false
            )
            let app = AppState()
            let missing = expectation(description: "reported")
            await session.abortInjection()
            Task { await session.stopRecording() }
            try await Task.sleep(for: .milliseconds(100))
            if firstWord { await session.ingestASREventForTesting(.transcript(Self.partial("the"))) }
            _ = await recordNext(session, "first word: \(firstWord)")
            app.startRecording()
            await session.setOnASREvent { event in
                guard case .cancelledTextMissing(let keptFirstWords) = event else { return }
                Task { @MainActor in
                    XCTAssertTrue(app.accepts(event))
                    app.showCancelledTextMissing(keptFirstWords: keptFirstWords)
                    missing.fulfill()
                }
            }
            await fulfillment(of: [missing], timeout: 5)

            XCTAssertEqual(retryCount.withLock { $0 }, 2)
            XCTAssertEqual(app.barPhase, .preparing, "the next recording keeps the bar")
            app.cancel()
            XCTAssertEqual(app.barPhase, .done)
            XCTAssertEqual(app.feedbackKind, .warning)
            XCTAssertEqual(app.feedbackMessage, firstWord
                ? L("取消的那段只识别出开头", "Cancelled recording: only the start was kept")
                : L("取消的那段没识别出来", "The cancelled recording couldn't be transcribed"))
            let records = await output.history.fetchAll()
            XCTAssertEqual(records.map(\.finalText), firstWord ? ["the"] : [])
            await session.cancelRecording()
        }
    }

    /// Only punctuation, which the mode removes: as if nothing had been recognized,
    /// with and without Escape. The AI has nothing to add to that either.
    @MainActor
    func testRecordingWithoutTextLeftAfterFormattingLeavesNoTrace() async throws {
        for prompt in ["", "Polish: {text}"] { for (escape, pressedAgain) in [(false, false), (true, false), (true, true)] {
            let message = "prompt: \(!prompt.isEmpty), Escape: \(escape), pressed again: \(pressedAgain)"
            let mode = ProcessingMode(
                id: UUID(), name: "No punctuation", prompt: prompt, isBuiltin: false, punctuationMode: .removeAll
            )
            for (spoken, reply) in [("。", "！"), ("spoken words", "。")] {
                let output = OutputStub()
                defer { output.remove() }
                let session = Self.isolatedSession(injectionEngine: output.engine, historyStore: output.history)
                try await prepareStop(
                    of: session, client: FinishingASRStub(finalText: spoken),
                    retryCount: OSAllocatedUnfairLock(initialState: 0), policy: .alwaysCopy, capturesOutput: false
                )
                await session.setInjectedLLMClientForTesting(CommandAIStub(reply: reply))
                await session.setPurposeForTesting(.input(mode), mode: mode)
                let bar = BarStub()
                await bar.follow(session)
                bar.app.barPhase = .processing
                if escape { await session.abortInjection() }
                if pressedAgain { await session.finishCancelledRecordingEarly() }
                await session.stopRecording()
                try await Task.sleep(for: .milliseconds(50))

                let state = await session.state
                XCTAssertEqual(state, .idle, message)
                XCTAssertEqual(output.typed.withLock { $0 }, spoken == "。" || escape || !prompt.isEmpty ? 0 : 1, message)
                let records = await output.history.fetchAll()
                guard spoken != "。" else {
                    XCTAssertEqual(bar.app.barPhase, .hidden, message)
                    XCTAssertEqual(output.pasteboard.string(forType: .string), "copied before", message)
                    XCTAssertEqual(records.map(\.rawText), [], message)
                    continue
                }
                // Something was said, so the history keeps it, even if the AI made nothing of it.
                XCTAssertEqual(records.map(\.rawText), [spoken], message)
                if !prompt.isEmpty, !pressedAgain {
                    XCTAssertEqual(records.map(\.finalText), [""], message)
                    XCTAssertEqual(output.pasteboard.string(forType: .string), "copied before", message)
                }
            }
        } }
    }

    /// The whole way from the shortcut to the bar: Escape, the shortcut 0.37 seconds
    /// later, and the bar records and keeps recording.
    @MainActor
    func testShortcutRecordsAtOnceAfterEscape() async throws {
        try await inParallel(ClipboardOutputPolicy.allCases) { @MainActor policy in
            let session = try await self.makeSession(
                client: FinishingASRStub(), retryCount: OSAllocatedUnfairLock(initialState: 0), provider: .volcano,
                policy: policy, audioEngine: MockAudioCaptureEngine()
            )
            let shortcut = ShortcutStub(session: session, style: .toggle)
            await shortcut.bar.follow(session)
            shortcut.showRecording()
            await session.ingestASREventForTesting(.transcript(Self.partial("text so far")))
            try shortcut.pressEscape()
            try await Task.sleep(for: .milliseconds(370))

            await session.setInjectedASRClientForTesting(FinishingASRStub())
            let start = ContinuousClock.now
            try shortcut.press()
            await shortcut.requestTask?.value
            XCTAssertLessThan(ContinuousClock.now - start, Self.atOnce, "\(policy)")
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(shortcut.bar.app.barPhase, .recording, "\(policy)")
            let text = await session.stoppedTextForTesting()
            XCTAssertEqual(text, "text so far", "\(policy)")
            await session.cancelRecording()
        }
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
        let selectionRead = expectation(description: "selection read by the stand-in")
        let session = try await makeSession(
            client: FinishingASRStub(), retryCount: OSAllocatedUnfairLock(initialState: 0), provider: .volcano,
            policy: .cancelRawTranscript, audioEngine: MockAudioCaptureEngine(),
            onSelectionRead: { selectionRead.fulfill() }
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
        await fulfillment(of: [selectionRead], timeout: 2)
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

    private static let rejected = VolcProtocolError.serverError(code: 45_000_292, message: "quota exceeded")

    /// The account is refused while `session` stops; the user records again at once.
    private func rejectAndRecordAgain(_ session: RecognitionSession, _ next: FinishingASRStub) async throws {
        await session.ingestASREventForTesting(.error(Self.rejected))
        let ready = await session.awaitIdle()
        XCTAssertTrue(ready)
        await session.setInjectedASRClientForTesting(next)
        await session.startRecording(mode: .direct)
        try await prepareStop(
            of: session, client: next, retryCount: OSAllocatedUnfairLock(initialState: 0), provider: .volcano
        )
        await session.ingestASREventForTesting(.transcript(Self.partial("new")))
    }

    /// The stop flow of the rejected recording can still be at any of its waits
    /// when the next one stops. Both have to end, the next one with its text.
    func testStopOfARejectedRecordingDoesNotHangTheNextStop() async throws {
        let cases: [(name: String, recordedFor: TimeInterval, endAudioTime: Duration)] = [
            ("end packet stuck", 10, .seconds(2)), ("end packet stuck, short recording", 2, .seconds(2)),
            ("waiting for the final text", 10, .zero),
        ]
        try await inParallel(cases) { item in
            let session = try await self.makeSession(
                client: FinishingASRStub(endAudioTime: item.endAudioTime),
                retryCount: OSAllocatedUnfairLock(initialState: 0), provider: .volcano,
                audioEngine: MockAudioCaptureEngine(), recordedFor: item.recordedFor
            )
            let oldEnded = OSAllocatedUnfairLock(initialState: false)
            if item.recordedFor > 5 { await session.ingestASREventForTesting(.transcript(Self.partial("old"))) }
            Task {
                await session.stopRecording()
                oldEnded.withLock { $0 = true }
            }
            try await Task.sleep(for: .milliseconds(100))
            if item.recordedFor < 5 { await session.ingestASREventForTesting(.transcript(Self.partial("old"))) }
            try await Task.sleep(for: .milliseconds(100))

            try await self.rejectAndRecordAgain(
                session, FinishingASRStub(finalText: "new speech", finalDelay: .milliseconds(2500))
            )
            Task { await session.stopRecording() }
            try await Task.sleep(for: .milliseconds(100))
            let ended = await session.awaitIdle(timeout: .seconds(5))
            XCTAssertTrue(ended, item.name)
            let text = await session.stoppedTextForTesting()
            XCTAssertEqual(text, "new speech", item.name)
            XCTAssertTrue(oldEnded.withLock { $0 }, item.name)
        }
    }

    /// The old stop flow gets to its wait for the final text while the next one is in
    /// that wait. Cutting it short would leave the next recording with half its text.
    func testStopOfARejectedRecordingDoesNotCutTheNextWaitShort() async throws {
        let session = try await makeSession(
            client: FinishingASRStub(endAudioTime: .milliseconds(700)),
            retryCount: OSAllocatedUnfairLock(initialState: 0), audioEngine: MockAudioCaptureEngine()
        )
        await session.ingestASREventForTesting(.transcript(Self.partial("old")))
        let oldStop = Task { await session.stopRecording() }
        try await Task.sleep(for: .milliseconds(100))
        await session.ingestASREventForTesting(.error(Self.rejected))
        let ready = await session.awaitIdle()
        XCTAssertTrue(ready)
        let next = FinishingASRStub(finalText: "new speech", finalDelay: .milliseconds(850))
        await session.setInjectedASRClientForTesting(next)
        await session.startRecording(mode: .direct)
        try await prepareStop(
            of: session, client: next, retryCount: OSAllocatedUnfairLock(initialState: 0), recordedFor: 2
        )
        let nextStop = Task { await session.stopRecording() }
        try await Task.sleep(for: .milliseconds(200))
        await session.ingestASREventForTesting(.transcript(Self.partial("new")))
        await oldStop.value
        await nextStop.value

        let text = await session.stoppedTextForTesting()
        XCTAssertEqual(text, "new speech")
    }

    /// The next recording keeps its connection and its events whichever of its last
    /// two checks the old stop flow gives up at.
    func testRejectedRecordingLeavesTheConnectionOfTheNextOneAlone() async throws {
        let cases: [(name: String, provider: ASRProvider, rejectedAfter: Duration, secondDisconnectTime: Duration)] = [
            ("waiting for the final text", .volcano, .milliseconds(200), .zero),
            ("disconnecting", .stepfun, .milliseconds(2300), .seconds(1)),
        ]
        try await inParallel(cases) { item in
            let session = try await self.makeSession(
                client: FinishingASRStub(secondDisconnectTime: item.secondDisconnectTime),
                retryCount: OSAllocatedUnfairLock(initialState: 0), provider: item.provider,
                audioEngine: MockAudioCaptureEngine()
            )
            await session.ingestASREventForTesting(.transcript(Self.partial("old")))
            let oldStop = Task { await session.stopRecording() }
            try await Task.sleep(for: item.rejectedAfter)
            try await self.rejectAndRecordAgain(session, FinishingASRStub(finalText: "new speech"))
            await oldStop.value

            let hasClient = await session.hasASRClientForTesting()
            XCTAssertTrue(hasClient, item.name)
            await session.stopRecording()
            let text = await session.stoppedTextForTesting()
            XCTAssertEqual(text, "new speech", item.name)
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

    // MARK: - Commands: Revise and Mac action

    /// `clipboard_write` without a text runs, fails and changes nothing.
    private static let macReply = #"<tool_call>{"name": "clipboard_write", "arguments": {}}</tool_call>"#
    private static let reviseReply = """
        {"schema_version": 1, "intent": "replace", "scope": {"kind": "literal", "selector": "三点", "ordinal": 1},
         "ambiguous": false, "external_action_requested": false, "result": "明天下午四点开会。"}
        """
    private static let macMode = ProcessingMode(
        id: ProcessingMode.macActionId, name: "Mac", prompt: "run {text}", isBuiltin: true
    )

    private enum Command: CaseIterable {
        case revise, macAction
        var reply: String { self == .revise ? RecordingCancellationTests.reviseReply : RecordingCancellationTests.macReply }
        var spoken: String { self == .revise ? "把三点改成四点" : "复制" }
    }

    /// Prepares a command like the app does; Revise takes the text field for itself.
    private func prepare(_ command: Command, in session: RecognitionSession) async throws {
        switch command {
        case .macAction:
            await session.setPurposeForTesting(.input(Self.macMode), mode: Self.macMode)
        case .revise:
            let prepared = try await ReviseCoordinator.shared.prepareForRecording().get()
            await session.setPurposeForTesting(.revise(prepared), mode: .direct)
        }
    }

    private func useScriptedTextField(_ text: String) async -> FakeReviseAccessibilityClient {
        let element = AXUIElementCreateSystemWide()
        let field = FakeReviseAccessibilityClient(element: element, initialValue: text)
        let settings = FileManager.default.temporaryDirectory.appendingPathComponent("revise-\(UUID().uuidString).json")
        await ReviseCoordinator.shared.useForTesting(
            accessibilityClient: field,
            settingsStore: ReviseSettingsStore(fileURL: settings, userDefaultsSuiteName: UUID().uuidString)
        )
        await ReviseCoordinator.shared.registerTarget(
            context: TrackedInjectionContext(
                element: element, processIdentifier: 1234, bundleIdentifier: "com.apple.TextEdit",
                baselineValue: text, injectedRange: NSRange(location: 0, length: (text as NSString).length),
                beforeSelectedRange: nil, afterSelectedRange: nil, placeholderCandidates: [],
                sourceText: text, injectedText: text, sourceRecordID: UUID().uuidString, modeID: UUID()
            ),
            sourceModeKind: .direct
        )
        addTeardownBlock {
            await ReviseCoordinator.shared.useForTesting(
                accessibilityClient: SystemReviseAccessibilityClient.shared, settingsStore: .shared
            )
            try? FileManager.default.removeItem(at: settings)
        }
        return field
    }

    @MainActor
    private func pressEscape(_ session: RecognitionSession, _ bar: BarStub) async {
        await bar.app.cancelOutput(of: session)
    }

    private func assertDiscarded(
        _ command: Command, _ session: RecognitionSession, _ bar: BarStub, _ field: FakeReviseAccessibilityClient,
        _ message: String
    ) async throws {
        try await Task.sleep(for: .milliseconds(50))
        let canStart = await session.canStartRecording
        XCTAssertTrue(canStart, message)
        let busy = await ReviseCoordinator.shared.isBusyForTesting()
        XCTAssertFalse(busy, message)
        XCTAssertEqual(field.currentValue, "明天下午三点开会。", message)
        let (outcomes, phase) = await MainActor.run { (bar.outcomes, bar.app.barPhase) }
        XCTAssertEqual(outcomes, command == .revise ? ["reviseCancelled"] : [], message)
        XCTAssertEqual(phase, .hidden, message)
    }

    func testEscapeWhileRecordingACommandDiscardsIt() async throws {
        for command in Command.allCases {
            for policy in ClipboardOutputPolicy.allCases {
                for recognitionMode in [ASRRecognitionMode.streaming, .batch] {
                    let message = "\(command) \(policy) \(recognitionMode)"
                    let field = await useScriptedTextField("明天下午三点开会。")
                    let client = FinishingASRStub(finalText: command.spoken)
                    let retries = OSAllocatedUnfairLock(initialState: 0)
                    let session = try await makeSession(
                        client: client, retryCount: retries, recognitionMode: recognitionMode, policy: policy
                    )
                    let ai = CommandAIStub(reply: command.reply)
                    await session.setInjectedLLMClientForTesting(ai)
                    try await prepare(command, in: session)
                    let bar = await BarStub()
                    await bar.follow(session)
                    await MainActor.run { bar.app.barPhase = .recording }
                    await session.ingestASREventForTesting(.transcript(Self.partial(command.spoken)))

                    let start = ContinuousClock.now
                    await pressEscape(session, bar)
                    XCTAssertLessThan(ContinuousClock.now - start, .seconds(1), message)

                    try await assertDiscarded(command, session, bar, field, message)
                    let calls = await ai.texts.count
                    XCTAssertEqual(calls, 0, message)
                    XCTAssertEqual(retries.withLock { $0 }, 0, message)
                }
            }
        }
    }

    func testEscapeWhileACommandIsRecognizedDiscardsIt() async throws {
        for command in Command.allCases {
            for retrying in [false, true] {
                let message = "\(command) retrying=\(retrying)"
                let field = await useScriptedTextField("明天下午三点开会。")
                let waiting = expectation(description: "waiting for text")
                let client = retrying
                    ? FinishingASRStub(emitsError: true)
                    : FinishingASRStub(finalText: command.spoken, endAudioTime: .seconds(2), onEndAudio: { waiting.fulfill() })
                let session = try await makeSession(
                    client: client, retryCount: OSAllocatedUnfairLock(initialState: 0), retryResult: command.spoken,
                    retryTime: .seconds(2), onRetry: { waiting.fulfill() }
                )
                let ai = CommandAIStub(reply: command.reply)
                await session.setInjectedLLMClientForTesting(ai)
                try await prepare(command, in: session)
                let bar = await BarStub()
                await bar.follow(session)
                await MainActor.run { bar.app.barPhase = .processing }
                let stopTask = Task { await session.stopRecording() }
                await fulfillment(of: [waiting], timeout: 5)

                let start = ContinuousClock.now
                await pressEscape(session, bar)
                await stopTask.value
                XCTAssertLessThan(ContinuousClock.now - start, .seconds(1), message)

                try await assertDiscarded(command, session, bar, field, message)
                let calls = await ai.texts.count
                XCTAssertEqual(calls, 0, message)
            }
        }
    }

    /// The request is already out. Its reply, or its failure, must not reach the
    /// text field, the Mac or the recording started since.
    @MainActor
    func testEscapeWhileTheAIAnswersDiscardsItsReply() async throws {
        for command in Command.allCases {
            for (recognitionMode, fails, startsNext) in [
                (ASRRecognitionMode.streaming, false, false), (.streaming, false, true), (.streaming, true, true),
                (.batch, false, false), (.batch, false, true),
            ] {
                let message = "\(command) \(recognitionMode) fails=\(fails) startsNext=\(startsNext)"
                let field = await useScriptedTextField("明天下午三点开会。")
                let session = try await makeSession(
                    client: FinishingASRStub(finalText: command.spoken),
                    retryCount: OSAllocatedUnfairLock(initialState: 0), recognitionMode: recognitionMode,
                    audioEngine: MockAudioCaptureEngine()
                )
                let asked = expectation(description: "AI asked")
                let ai = CommandAIStub(reply: fails ? nil : command.reply, time: .milliseconds(500), onAsked: { asked.fulfill() })
                await session.setInjectedLLMClientForTesting(ai)
                try await prepare(command, in: session)
                let bar = BarStub()
                await bar.follow(session)
                bar.app.barPhase = .processing
                let stopTask = Task { await session.stopRecording() }
                await fulfillment(of: [asked], timeout: 5)

                await pressEscape(session, bar)
                try await assertDiscarded(command, session, bar, field, message)

                if startsNext {
                    bar.app.startRecording()
                    await session.setInjectedASRClientForTesting(FinishingASRStub())
                    await session.startRecording(mode: .direct, requestID: bar.app.recordingRequestID)
                    bar.app.barPhase = .recording
                }
                await stopTask.value
                try await Task.sleep(for: .milliseconds(50))
                let state = await session.state
                XCTAssertEqual(state, startsNext ? .recording : .idle, message)
                XCTAssertEqual(bar.app.barPhase, startsNext ? .recording : .hidden, message)
                XCTAssertEqual(bar.outcomes, command == .revise ? ["reviseCancelled"] : [], message)
                XCTAssertEqual(field.currentValue, "明天下午三点开会。", message)
                await session.cancelRecording()
            }
        }
    }

    func testCommandsWorkAgainAfterEscape() async throws {
        for command in Command.allCases {
            let field = await useScriptedTextField("明天下午三点开会。")
            let session = Self.isolatedSession()
            let ai = CommandAIStub(reply: command.reply)
            await session.setInjectedLLMClientForTesting(ai)
            let bar = await BarStub()
            for round in 1...3 {
                await session.setInjectedASRClientForTesting(FinishingASRStub())
                await session.startRecording(mode: .direct)
                try await prepareStop(
                    of: session, client: FinishingASRStub(finalText: command.spoken),
                    retryCount: OSAllocatedUnfairLock(initialState: 0)
                )
                try await prepare(command, in: session)
                await bar.follow(session)
                if round == 3 { break }
                await pressEscape(session, bar)
                try await assertDiscarded(command, session, bar, field, "\(command) round \(round)")
                await bar.forgetOutcomes()
            }
            await session.stopRecording()
            try await Task.sleep(for: .milliseconds(50))

            let calls = await ai.texts.count
            XCTAssertEqual(calls, 1)
            let outcomes = await bar.outcomes
            switch command {
            case .revise:
                XCTAssertEqual(field.currentValue, "明天下午四点开会。")
                XCTAssertEqual(outcomes, ["reviseCompleted"])
            case .macAction:
                XCTAssertEqual(outcomes, ["macActionResult failure"], "the action ran")
            }
        }
    }

    /// Too late to cancel: the bar must then say what happened, not close as if
    /// nothing had.
    func testEscapeWhileTheTextIsBeingReplacedStillReportsIt() async throws {
        let field = await useScriptedTextField("明天下午三点开会。")
        let session = try await makeSession(
            client: FinishingASRStub(finalText: "把三点改成四点"), retryCount: OSAllocatedUnfairLock(initialState: 0)
        )
        await session.setInjectedLLMClientForTesting(CommandAIStub(reply: Self.reviseReply))
        try await prepare(.revise, in: session)
        let bar = await BarStub()
        await bar.follow(session)
        let replacing = expectation(description: "replacing")
        field.onSetSelectedText = {
            replacing.fulfill()
            Thread.sleep(forTimeInterval: 0.3)
        }
        let stopTask = Task { await session.stopRecording() }
        await fulfillment(of: [replacing], timeout: 5)
        await pressEscape(session, bar)
        await stopTask.value
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(field.currentValue, "明天下午四点开会。")
        let outcomes = await bar.outcomes
        XCTAssertEqual(outcomes, ["reviseCompleted"])
        let phase = await bar.app.barPhase
        XCTAssertEqual(phase, .done)
        let busy = await ReviseCoordinator.shared.isBusyForTesting()
        XCTAssertFalse(busy)
    }

    /// The bar must close for a command that is discarded, and only then. The AI
    /// answers here while the main thread is too busy to go on with the Escape.
    @MainActor
    func testReplyArrivingRightAfterEscapeIsDiscardedToo() async throws {
        let field = await useScriptedTextField("明天下午三点开会。")
        let session = try await makeSession(
            client: FinishingASRStub(finalText: "把三点改成四点"), retryCount: OSAllocatedUnfairLock(initialState: 0)
        )
        let asked = expectation(description: "AI asked")
        await session.setInjectedLLMClientForTesting(CommandAIStub(
            reply: Self.reviseReply, time: .milliseconds(300), onAsked: { asked.fulfill() }
        ))
        try await prepare(.revise, in: session)
        let bar = BarStub()
        await bar.follow(session)
        bar.app.barPhase = .processing
        let stopTask = Task { await session.stopRecording() }
        await fulfillment(of: [asked], timeout: 5)

        let escape = Task { await pressEscape(session, bar) }
        let busy = Task { Thread.sleep(forTimeInterval: 0.6) }
        await busy.value
        await escape.value
        await stopTask.value

        try await assertDiscarded(.revise, session, bar, field, "")
    }

    func testReviseThatCannotStartIsReleased() async throws {
        let provider = KeychainService.selectedASRProvider
        defer { KeychainService.selectedASRProvider = provider }
        KeychainService.selectedASRProvider = .openai
        XCTAssertNil(KeychainService.loadASRConfig(for: .openai), "no API key in the test storage")

        for microphoneFails in [true, false] {
            _ = await useScriptedTextField("明天下午三点开会。")
            let engine = MockAudioCaptureEngine()
            if microphoneFails { engine.startError = AudioCaptureError.converterCreationFailed }
            let session = Self.isolatedSession(audioEngine: engine)
            let failed = expectation(description: "start failed")
            await session.setOnASREvent { event in
                if case .error = event { failed.fulfill() }
            }
            let prepared = try await ReviseCoordinator.shared.prepareForRecording().get()
            await session.startReviseRecording(prepared)
            await fulfillment(of: [failed], timeout: 1)

            let busy = await ReviseCoordinator.shared.isBusyForTesting()
            XCTAssertFalse(busy, "microphoneFails=\(microphoneFails)")
        }
    }

    /// A refused account or a lost connection ends the recording by itself.
    func testReviseWhoseRecordingFailsIsReleased() async throws {
        let errors: [any Error] = [
            VolcProtocolError.serverError(code: 45_000_292, message: "quota exceeded"), URLError(.networkConnectionLost),
        ]
        for error in errors {
            _ = await useScriptedTextField("明天下午三点开会。")
            let session = try await makeSession(
                client: FinishingASRStub(), retryCount: OSAllocatedUnfairLock(initialState: 0),
                audioEngine: MockAudioCaptureEngine()
            )
            try await prepare(.revise, in: session)
            await session.ingestASREventForTesting(.error(error))
            try await Task.sleep(for: .milliseconds(100))

            let ended = await session.awaitIdle(timeout: .seconds(1))
            XCTAssertTrue(ended, "\(error)")
            let busy = await ReviseCoordinator.shared.isBusyForTesting()
            XCTAssertFalse(busy, "\(error)")
        }
    }

    /// Escape before the recording is ready cancels the start instead.
    func testCancellingTheStartOfAReviseReleasesIt() async throws {
        _ = await useScriptedTextField("明天下午三点开会。")
        let session = Self.isolatedSession()
        await session.setInjectedASRClientForTesting(FinishingASRStub())
        let prepared = try await ReviseCoordinator.shared.prepareForRecording().get()
        let starting = expectation(description: "starting")
        await session.setOnASREvent { event in
            if case .recordingStarted = event { starting.fulfill() }
        }
        let startTask = Task { await session.startReviseRecording(prepared) }
        await fulfillment(of: [starting], timeout: 1)
        await session.cancelRecording()
        await startTask.value

        let busy = await ReviseCoordinator.shared.isBusyForTesting()
        XCTAssertFalse(busy)
    }

    /// Ask Anything keeps what was said: a cancelled question is still asked, with
    /// the text there is after three seconds.
    func testCancelledQuestionIsStillAsked() async throws {
        let session = try await makeSession(
            client: FinishingASRStub(), retryCount: OSAllocatedUnfairLock(initialState: 0), provider: .volcano
        )
        let ai = CommandAIStub(reply: "answer")
        await session.setInjectedLLMClientForTesting(ai)
        await session.setPurposeForTesting(.input(.selectionAsk), mode: .selectionAsk)
        let question = OSAllocatedUnfairLock(initialState: "")
        await session.setOnASREvent { event in
            if case .selectionAskStarted(_, let text, _, _) = event { question.withLock { $0 = text } }
        }
        await session.ingestASREventForTesting(.transcript(Self.partial("why is the sky")))
        let start = ContinuousClock.now
        await session.abortInjection()
        await session.stopRecording()

        assertEndedAtLimit(since: start)
        XCTAssertEqual(question.withLock { $0 }, "why is the sky")
        let texts = await ai.texts
        XCTAssertEqual(texts.count, 1)
    }

    // MARK: - The shortcut after Escape

    /// Pressed again 0.37 seconds after Escape, the shortcut requests a recording,
    /// which starts as soon as the cancelled one is finished. What the cancelled
    /// one still reports changes neither the bar nor the shortcut.
    @MainActor
    func testShortcutRecordsAgainWhileACancelledRecordingIsFinished() async throws {
        let cases = ClipboardOutputPolicy.allCases.flatMap { policy in
            [ProcessingMode.HotkeyStyle.toggle, .hold].map { (policy, $0) }
        }
        try await inParallel(cases) { @MainActor policy, style in
            let message = "\(policy) \(style)"
            let session = try await self.makeSession(
                client: FinishingASRStub(), retryCount: OSAllocatedUnfairLock(initialState: 0), provider: .volcano,
                policy: policy, audioEngine: MockAudioCaptureEngine()
            )
            let shortcut = ShortcutStub(session: session, style: style)
            await shortcut.bar.follow(session)
            shortcut.showRecording()
            try shortcut.pressEscape()
            try await Task.sleep(for: .milliseconds(100))
            if style == .hold { try shortcut.release() }
            // Volcano reports this when it sends the whole recording again.
            await session.ingestASREventForTesting(.processingResult(text: "text so far"))
            try await Task.sleep(for: .milliseconds(270))

            await session.setInjectedASRClientForTesting(FinishingASRStub())
            try shortcut.press()
            XCTAssertEqual(shortcut.requests, 1, message)
            XCTAssertEqual(shortcut.bar.app.barPhase, .preparing, message)

            await shortcut.requestTask?.value
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertTrue(shortcut.bar.ignored.contains { if case .completed = $0 { true } else { false } }, message)
            XCTAssertEqual(shortcut.bar.app.barPhase, .recording, message)
            let state = await session.state
            XCTAssertEqual(state, .recording, message)

            if style == .hold { try shortcut.release() } else { try shortcut.press() }
            XCTAssertEqual(shortcut.stops, 1, message)
            XCTAssertEqual(shortcut.requests, 1, message)
            await session.cancelRecording()
        }
    }

    /// Escape before the session has started to record.
    @MainActor
    func testShortcutRecordsAgainAfterEscapeRightAfterThePress() async throws {
        for style in [ProcessingMode.HotkeyStyle.toggle, .hold] {
            for delay in [0, 22, 60] {
                let message = "\(style) \(delay) ms"
                let session = Self.isolatedSession()
                await session.setInjectedASRClientForTesting(FinishingASRStub())
                let shortcut = ShortcutStub(session: session, style: style)
                await shortcut.bar.follow(session)
                try shortcut.press()
                if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
                try shortcut.pressEscape()
                try shortcut.release()
                try await Task.sleep(for: .milliseconds(400))
                XCTAssertEqual(shortcut.bar.app.barPhase, .hidden, message)

                await session.setInjectedASRClientForTesting(FinishingASRStub())
                try shortcut.press()
                XCTAssertEqual(shortcut.requests, 2, message)
                await shortcut.requestTask?.value
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertEqual(shortcut.bar.app.barPhase, .recording, message)
                XCTAssertEqual(shortcut.stops, 0, message)
                await session.cancelRecording()
            }
        }
    }

    /// The bar still shows the cancelled recording with this policy. If it takes
    /// too long, the bar says why nothing is recorded, and its text is kept.
    @MainActor
    func testShortcutSaysThatACancelledRecordingIsStillBeingFinished() async throws {
        let session = try await makeSession(
            client: FinishingASRStub(finalText: "uploaded speech", endAudioTime: .milliseconds(6500)),
            retryCount: OSAllocatedUnfairLock(initialState: 0), recognitionMode: .batch,
            policy: .cancelProcessed, audioEngine: MockAudioCaptureEngine()
        )
        let shortcut = ShortcutStub(session: session, style: .toggle)
        await shortcut.bar.follow(session)
        shortcut.showRecording()
        try shortcut.pressEscape()
        try await Task.sleep(for: .milliseconds(370))
        XCTAssertEqual(shortcut.bar.app.barPhase, .processing)

        try shortcut.press()
        await shortcut.requestTask?.value
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(shortcut.bar.app.barPhase, .error)

        let ready = await session.awaitIdle()
        XCTAssertTrue(ready)
        let text = await session.stoppedTextForTesting()
        XCTAssertEqual(text, "uploaded speech")
        await session.setInjectedASRClientForTesting(FinishingASRStub())
        try shortcut.press()
        await shortcut.requestTask?.value
        XCTAssertEqual(shortcut.requests, 2)
        let state = await session.state
        XCTAssertEqual(state, .recording)
        await session.cancelRecording()
    }

    /// A stream that never connected or, with Volcano, has not answered is recognized
    /// again. That may take as long as it likes: the shortcut records at once, the text
    /// follows, and the bar stays with the new recording.
    @MainActor
    func testShortcutRecordsWhileACancelledRecordingIsRecognizedAgain() async throws {
        for (provider, connected) in [(ASRProvider.stepfun, false), (.volcano, true)] {
            let session = try await makeSession(
                client: FinishingASRStub(), retryCount: OSAllocatedUnfairLock(initialState: 0), provider: provider,
                connected: connected, retryResult: "recovered speech", retryTime: .seconds(3), audioEngine: MockAudioCaptureEngine()
            )
            let shortcut = ShortcutStub(session: session, style: .toggle)
            await shortcut.bar.follow(session)
            shortcut.showRecording()
            try shortcut.pressEscape()
            try await Task.sleep(for: .milliseconds(370))
            await session.setInjectedASRClientForTesting(FinishingASRStub())

            let start = ContinuousClock.now
            try shortcut.press()
            await shortcut.requestTask?.value
            XCTAssertLessThan(ContinuousClock.now - start, Self.atOnce)
            let state = await session.state
            XCTAssertEqual(state, .recording)
            let text = await backgroundText(of: session)
            XCTAssertEqual(text, "recovered speech")
            XCTAssertEqual(shortcut.bar.app.barPhase, .recording)
            await session.cancelRecording()
        }
    }

    /// Without Escape, or if it did not cancel anything, the bar stays taken.
    @MainActor
    func testOnlyACancelledDictationGivesUpTheBar() async throws {
        let app = AppState()
        app.startRecording()
        app.markRecordingReady()
        XCTAssertFalse(app.canRequestRecording)
        app.stopRecording()
        XCTAssertEqual(app.barPhase, .processing)
        XCTAssertFalse(app.canRequestRecording)

        for (mode, isFree) in [(ProcessingMode.selectionAsk, false), (.direct, true), (.direct, true)] {
            let session = try await makeSession(
                client: FinishingASRStub(), retryCount: OSAllocatedUnfairLock(initialState: 0)
            )
            await session.setPurposeForTesting(.input(mode), mode: mode)
            app.currentMode = mode
            app.startRecording()
            app.markRecordingReady()
            XCTAssertFalse(app.outputWasCancelled, "Only counts for the recording it was pressed in")
            Task { await app.cancelOutput(of: session) }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(app.barPhase, .processing)
            XCTAssertEqual(app.canRequestRecording, isFree, mode.name)
        }
        app.startReviseRecording()
        XCTAssertFalse(app.outputWasCancelled)
    }

    private func backgroundText(of session: RecognitionSession) async -> String? {
        for _ in 0..<100 {
            if let text = await session.backgroundTextForTesting { return text }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return nil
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

    /// Audio that never gets through. Stopping the recording cancels it.
    private static func stuckSender() -> Task<Void, Never> {
        Task { try? await Task.sleep(for: .seconds(30)) }
    }

    private static func partial(_ text: String) -> RecognitionTranscript {
        RecognitionTranscript(confirmedSegments: [], partialText: text, authoritativeText: "", isFinal: false)
    }

    /// Neither reads the selection of the frontmost app, which can send Command+C to
    /// it, nor types into it or changes the user's clipboard.
    private static func isolatedSession(
        audioEngine: MockAudioCaptureEngine = MockAudioCaptureEngine(),
        injectionEngine: TextInjectionEngine = unusedInjection,
        historyStore: HistoryStore = .shared,
        settingsTime: Duration = .zero,
        onSelectionRead: @escaping @Sendable () -> Void = {}
    ) -> RecognitionSession {
        RecognitionSession(
            audioEngine: audioEngine, injectionEngine: injectionEngine, historyStore: historyStore,
            intelliSenseSettingsLoader: { try? await Task.sleep(for: settingsTime); return IntelliSenseSettings() },
            capturePromptContext: { _ in onSelectionRead(); return .empty },
            sendWarmUpRequest: { _ in }
        )
    }

    private static let unusedInjection = TextInjectionEngine(
        pasteboard: NSPasteboard(name: .init("Type4MeTests.unused")), frontmostApplication: { nil },
        insertIntoOwnView: { _ in XCTFail("must not type"); return true },
        postKeyPair: { _, _ in XCTFail("must not send keys"); return true }
    )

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
        recordedFor: TimeInterval = 10,
        ai: CommandAIStub? = nil,
        onSelectionRead: @escaping @Sendable () -> Void = {}
    ) async throws -> RecognitionSession {
        let session = Self.isolatedSession(audioEngine: audioEngine ?? MockAudioCaptureEngine(), onSelectionRead: onSelectionRead)
        try await prepareStop(
            of: session, client: client, retryCount: retryCount, provider: provider,
            recognitionMode: recognitionMode, policy: policy, uploadFailed: uploadFailed, audioSender: audioSender,
            connected: connected, retryResult: retryResult, retryTime: retryTime, onRetry: onRetry,
            recordedFor: recordedFor
        )
        if let ai {
            await session.setInjectedLLMClientForTesting(ai)
            await session.setPurposeForTesting(.input(Self.polish), mode: Self.polish)
        }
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
        recordedFor: TimeInterval = 10,
        capturesOutput: Bool = true
    ) async throws {
        let credentials = ["apiKey": "test-not-used", "recognitionMode": recognitionMode.rawValue]
        let config: any ASRProviderConfig = provider == .volcano
            ? try XCTUnwrap(VolcanoASRConfig(credentials: credentials))
            : try XCTUnwrap(StepFunASRConfig(credentials: credentials))
        await session.prepareRecordingStopForTesting(
            client: client, config: config, provider: provider, policy: policy,
            uploadFailed: uploadFailed, audioSender: audioSender, connected: connected,
            recordedFor: recordedFor, capturesOutput: capturesOutput
        ) {
            retryCount.withLock { $0 += 1 }
            onRetry()
            try? await Task.sleep(for: retryTime)
            return retryResult
        }
    }
}

/// A clipboard and a history of its own. Nothing is typed, only counted.
private final class OutputStub {
    let pasteboard = NSPasteboard(name: .init("Type4MeTests.\(UUID())"))
    let history: HistoryStore
    let typed = OSAllocatedUnfairLock(initialState: 0)
    let engine: TextInjectionEngine
    private let path = FileManager.default.temporaryDirectory.appendingPathComponent("Type4MeTests-\(UUID()).db").path

    init() {
        pasteboard.clearContents()
        pasteboard.setString("copied before", forType: .string)
        history = HistoryStore(path: path)
        engine = TextInjectionEngine(
            pasteboard: pasteboard, frontmostApplication: { nil },
            insertIntoOwnView: { [typed] _ in typed.withLock { $0 += 1 }; return true },
            postKeyPair: { [typed] _, _ in typed.withLock { $0 += 1 }; return true }
        )
    }

    /// The clipboard is written right after the history.
    func waitForHistory(_ texts: [String], inAnyOrder: Bool = false) async {
        for _ in 0..<160 {
            let current = await history.fetchAll().map(\.finalText)
            if inAnyOrder ? current.sorted() == texts.sorted() : current == texts { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        try? await Task.sleep(for: .milliseconds(100))
    }

    func remove() {
        pasteboard.releaseGlobally()
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
    }
}

/// Handles the session's events like `Type4MeApp`, as far as the bar is concerned.
@MainActor
private final class BarStub {
    let app = AppState()
    private let ask: AskAnythingCoordinator?
    private(set) var ignored: [RecognitionEvent] = []
    /// Kept up to date like in the app, if set.
    var hotkeys: HotkeyManager?
    /// How commands ended.
    private(set) var outcomes: [String] = []
    func forgetOutcomes() { outcomes = [] }

    init(ask: AskAnythingCoordinator? = nil) { self.ask = ask }

    func follow(_ session: RecognitionSession) async {
        let (events, continuation) = AsyncStream<RecognitionEvent>.makeStream()
        await session.setOnASREvent { continuation.yield($0) }
        Task { for await event in events { handle(event) } }
    }

    private func handle(_ event: RecognitionEvent) {
        guard app.accepts(event) else {
            ignored.append(event)
            hotkeys?.isProcessing = false
            return
        }
        show(event)
        switch event {
        case .startBlocked: hotkeys?.resetActiveState()
        case .processingResult: hotkeys?.isProcessing = !app.outputWasCancelled
        case .completed, .finalized, .error:
            hotkeys?.isProcessing = false
            if app.barPhase != .preparing, app.barPhase != .recording { hotkeys?.resetActiveState() }
        default: break
        }
    }

    private func show(_ event: RecognitionEvent) {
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
        case .macActionResult(let message, let status):
            outcomes.append("macActionResult \(status)")
            app.showMacActionResult(message: message, status: status)
        case .reviseProcessing: app.showReviseProcessing()
        case .reviseCompleted(let text, let message, let ticket):
            outcomes.append("reviseCompleted")
            app.finalizeRevise(text: text, message: message, undoTicketID: ticket)
        case .reviseFailed(let failure):
            outcomes.append("reviseFailed \(failure)")
            app.showReviseError(failure)
        case .reviseCancelled:
            outcomes.append("reviseCancelled")
            app.cancel()
        default: break
        }
    }
}

/// F18 as the only shortcut, wired to the bar and the session like in `Type4MeApp`.
@MainActor
private final class ShortcutStub {
    let bar = BarStub()
    private let session: RecognitionSession
    private let hotkeys = HotkeyManager()
    private var gate = RecordingStartGate()
    private var showsPreparedRecording = false
    private(set) var requests = 0
    private(set) var stops = 0
    private(set) var requestTask: Task<Void, Never>?

    init(session: RecognitionSession, style: ProcessingMode.HotkeyStyle) {
        self.session = session
        bar.app.currentMode = .direct
        bar.hotkeys = hotkeys
        hotkeys.registerBindings([ModeBinding(
            bindingId: UUID(), modeId: ProcessingMode.directId, keyCode: 79, modifiers: [], style: style,
            onStart: { [weak self] in MainActor.assumeIsolated { self?.start() } },
            onStop: { [weak self] in MainActor.assumeIsolated { self?.stop() } }
        )])
        hotkeys.onESCAbort = { [weak self] in MainActor.assumeIsolated { self?.cancel() ?? false } }
    }

    /// The first press, for a session that is already recording.
    func showRecording() {
        showsPreparedRecording = true
        try? press()
        showsPreparedRecording = false
    }

    func press() throws { try send(79, down: true) }
    func release() throws { try send(79, down: false) }
    func pressEscape() throws { try send(53, down: true) }

    private func send(_ key: CGKeyCode, down: Bool) throws {
        let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down))
        event.flags = []
        _ = hotkeys.handleKeyboardEvent(type: down ? .keyDown : .keyUp, event: event)
    }

    private func start() {
        if showsPreparedRecording {
            bar.app.startRecording()
            bar.app.markRecordingReady()
            return
        }
        guard bar.app.canRequestRecording else { return hotkeys.resetActiveState() }
        requests += 1
        let token = gate.begin()
        bar.app.startRecording()
        let requestID = bar.app.recordingRequestID
        requestTask = Task {
            await session.finishCancelledRecordingEarly()
            _ = await session.awaitIdle()
            guard gate.allowsStart(token: token) else { return }
            await session.startRecording(mode: .direct, requestID: requestID)
        }
    }

    private func stop() {
        stops += 1
        bar.app.stopRecording()
        Task { await session.stopRecording() }
    }

    private func cancel() -> Bool {
        switch bar.app.barPhase {
        case .preparing:
            gate.invalidate()
            bar.app.stopRecording()
            Task { await session.cancelRecording() }
        case .recording, .processing:
            Task { await bar.app.cancelOutput(of: session) }
        default:
            return false
        }
        return true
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
    private let secondDisconnectTime: Duration
    private let onEndAudio: @Sendable () -> Void
    nonisolated let marksEverySentenceFinal: Bool
    private var finalTask: Task<Void, Never>?
    private(set) var disconnectCount = 0

    init(
        endAudioFails: Bool = false,
        emitsError: Bool = false,
        finalText: String? = nil,
        finalDelay: Duration = .zero,
        endAudioTime: Duration = .zero,
        partialEvery: Duration? = nil,
        secondDisconnectTime: Duration = .zero,
        onEndAudio: @escaping @Sendable () -> Void = {},
        marksEverySentenceFinal: Bool = false
    ) {
        self.marksEverySentenceFinal = marksEverySentenceFinal
        (stream, continuation) = AsyncStream.makeStream()
        self.endAudioFails = endAudioFails
        self.emitsError = emitsError
        self.finalText = finalText
        self.finalDelay = finalDelay
        self.endAudioTime = endAudioTime
        self.partialEvery = partialEvery
        self.secondDisconnectTime = secondDisconnectTime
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
        if disconnectCount == 2 { try? await Task.sleep(for: secondDisconnectTime) }
        finalTask?.cancel()
        finalTask = nil
        continuation.finish()
    }
}

private actor CommandAIStub: LLMClient {
    private struct Failure: Error {}
    private let reply: String?
    private let time: Duration
    private let quickReplies: Int
    private let onAsked: @Sendable () -> Void
    private(set) var texts: [String] = []

    /// Without a reply the request fails.
    /// The first `quickReplies` come at once, the others after `time`.
    init(reply: String?, time: Duration = .zero, quickReplies: Int = 0, onAsked: @escaping @Sendable () -> Void = {}) {
        self.reply = reply
        self.time = time
        self.quickReplies = quickReplies
        self.onAsked = onAsked
    }

    func process(
        text: String, prompt: String, config: LLMConfig, inputBoundary: LLMInputBoundary
    ) async throws -> String {
        texts.append(text)
        onAsked()
        if texts.count > quickReplies { try? await Task.sleep(for: time) }
        guard let reply else { throw Failure() }
        return reply
    }
    func warmUp(baseURL: String) async {}
    func invalidate() async {}
}
