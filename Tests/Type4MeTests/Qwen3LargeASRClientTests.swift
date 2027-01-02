import XCTest
@testable import Type4Me

/// In-memory stand-in for the local `/ws/stream` server.
private final class FakeLiveTransport: Qwen3LiveTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var inbox: [String] = []
    private var waiter: CheckedContinuation<String, Error>?
    private var endError: Error?
    private var _sent: [Data] = []
    private var _closed = 0
    var failSends = false
    /// Called after each successful send; lets a test script the server.
    var onSend: (@Sendable (Data, FakeLiveTransport) -> Void)?

    var sent: [Data] { lock.withLock { _sent } }
    var closeCount: Int { lock.withLock { _closed } }
    var audioFrames: [Data] { sent.filter { !$0.isEmpty } }
    var endFrameSent: Bool { sent.contains { $0.isEmpty } }

    func send(_ data: Data) async throws {
        if lock.withLock({ failSends }) { throw URLError(.networkConnectionLost) }
        lock.withLock { _sent.append(data) }
        if data.isEmpty, lock.withLock({ holdEndFrame }) {
            await withCheckedContinuation { continuation in
                lock.withLock { endFrameGate = continuation }
            }
        }
        onSend?(data, self)
    }

    /// When set, sending the end frame suspends until `releaseEndFrame()`.
    var holdEndFrame = false
    private var endFrameGate: CheckedContinuation<Void, Never>?
    var isHoldingEndFrame: Bool { lock.withLock { endFrameGate != nil } }
    func releaseEndFrame() {
        let gate = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            defer { endFrameGate = nil }
            return endFrameGate
        }
        gate?.resume()
    }

    func receive() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if !inbox.isEmpty {
                let message = inbox.removeFirst()
                lock.unlock()
                continuation.resume(returning: message)
            } else if let endError {
                lock.unlock()
                continuation.resume(throwing: endError)
            } else {
                waiter = continuation
                lock.unlock()
            }
        }
    }

    func push(_ message: String) {
        lock.lock()
        if let waiter {
            self.waiter = nil
            lock.unlock()
            waiter.resume(returning: message)
        } else {
            inbox.append(message)
            lock.unlock()
        }
    }

    func partial(_ text: String) { push(#"{"type":"transcript","text":"\#(text)","is_final":false}"#) }
    func final(_ text: String) { push(#"{"type":"transcript","text":"\#(text)","is_final":true}"#) }
    func completed() { push(#"{"type":"completed"}"#) }

    func drop(_ error: Error = URLError(.networkConnectionLost)) {
        lock.lock()
        endError = error
        let waiter = self.waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume(throwing: error)
    }

    func close() {
        lock.withLock { _closed += 1 }
        drop(URLError(.cancelled))
    }
}

private final class FallbackRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [Data] = []
    var result: String?
    func record(_ audio: Data) -> String? {
        lock.withLock { calls.append(audio) }
        return result
    }
    var audio: [Data] { lock.withLock { calls } }
}

final class Qwen3LargeASRClientTests: XCTestCase {

    private let endpoint = Qwen3LiveEndpoint(port: 54321, modelPath: "/models/Qwen3-ASR-1.7B")
    private let config = SherpaASRConfig(credentials: ["modelDir": "/tmp"])!

    /// 1 second of 16 kHz mono PCM16.
    private func audio(seconds: Double = 1) -> Data {
        Data(repeating: 1, count: Int(seconds * 16_000) * 2)
    }

    private func makeClient(
        transport: FakeLiveTransport,
        fallback: FallbackRecorder? = nil,
        finalTimeout: TimeInterval = 2,
        endpointError: Error? = nil
    ) -> Qwen3LargeASRClient {
        let endpoint = self.endpoint
        return Qwen3LargeASRClient(
            endpointProvider: {
                if let endpointError { throw endpointError }
                return endpoint
            },
            transportFactory: { url in
                XCTAssertEqual(url.absoluteString, "ws://127.0.0.1:54321/ws/stream")
                return transport
            },
            batchFallback: fallback.map { recorder in
                { audio, _ in recorder.record(audio) }
            },
            finalTimeout: finalTimeout
        )
    }

    private func connect(_ client: Qwen3LargeASRClient, hotwords: [String] = []) async throws -> AsyncStream<RecognitionEvent> {
        try await client.connect(config: config, options: ASRRequestOptions(hotwords: hotwords))
        return await client.events
    }

    /// Collects transcripts until `.completed` (or the timeout).
    private func collect(
        _ events: AsyncStream<RecognitionEvent>,
        until predicate: @escaping @Sendable ([RecognitionEvent]) -> Bool = { events in
            events.contains { if case .completed = $0 { return true }; return false }
        },
        timeout: Duration = .seconds(5)
    ) async -> [RecognitionEvent] {
        await withTaskGroup(of: [RecognitionEvent].self) { group in
            group.addTask {
                var seen: [RecognitionEvent] = []
                for await event in events {
                    seen.append(event)
                    if predicate(seen) { break }
                }
                return seen
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return []
            }
            let first = await group.next() ?? []
            group.cancelAll()
            return first
        }
    }

    private func transcripts(_ events: [RecognitionEvent]) -> [RecognitionTranscript] {
        events.compactMap { if case .transcript(let t) = $0 { return t }; return nil }
    }

    private func hasError(_ events: [RecognitionEvent]) -> Bool {
        events.contains { if case .error = $0 { return true }; return false }
    }

    // MARK: Live + final

    func testLivePartialsReplaceEachOtherThenFinalReplacesThem() async throws {
        let transport = FakeLiveTransport()
        transport.onSend = { data, server in
            if data.isEmpty {
                server.final("今天天气很好，我们去公园散步吧。")
                server.completed()
            }
        }
        let client = makeClient(transport: transport)
        let events = try await connect(client)

        try await client.sendAudio(audio())
        transport.partial("今天天气")
        try await Task.sleep(for: .milliseconds(30))
        try await client.sendAudio(audio())
        transport.partial("今天天气很好")
        try await Task.sleep(for: .milliseconds(30))
        try await client.endAudio()

        let seen = await collect(events)
        if case .ready = seen.first {} else { XCTFail("ready first, got \(String(describing: seen.first))") }
        let ts = transcripts(seen)
        XCTAssertEqual(ts.map(\.partialText), ["今天天气", "今天天气很好", ""])
        XCTAssertTrue(ts.dropLast().allSatisfy { !$0.isFinal && $0.confirmedSegments.isEmpty && $0.authoritativeText.isEmpty },
                      "partials are replaceable, never confirmed")
        XCTAssertEqual(ts.last?.isFinal, true)
        XCTAssertEqual(ts.last?.authoritativeText, "今天天气很好，我们去公园散步吧。")
        XCTAssertEqual(ts.last?.confirmedSegments, ["今天天气很好，我们去公园散步吧。"])
        XCTAssertEqual(transport.audioFrames.count, 2, "audio is streamed while recording")
        XCTAssertTrue(transport.endFrameSent)
        XCTAssertFalse(hasError(seen))
    }

    func testLatePartialAfterStopNeverOverwritesFinal() async throws {
        let transport = FakeLiveTransport()
        transport.onSend = { data, server in
            if data.isEmpty {
                server.partial("stale partial")  // raced with the end frame
                server.final("final text")
                server.partial("even later partial")
                server.completed()
            }
        }
        let client = makeClient(transport: transport)
        let events = try await connect(client)
        try await client.sendAudio(audio())
        try await client.endAudio()

        let ts = transcripts(await collect(events))
        XCTAssertEqual(ts.count, 1)
        XCTAssertEqual(ts.last?.authoritativeText, "final text")
        XCTAssertFalse(ts.contains { $0.partialText.contains("partial") })
    }

    func testRepeatedIdenticalPartialIsNotReemitted() async throws {
        let transport = FakeLiveTransport()
        transport.onSend = { data, server in
            if data.isEmpty { server.final("a"); server.completed() }
        }
        let client = makeClient(transport: transport)
        let events = try await connect(client)
        try await client.sendAudio(audio())
        transport.partial("a")
        transport.partial("a")
        try await Task.sleep(for: .milliseconds(30))
        try await client.endAudio()
        let ts = transcripts(await collect(events))
        XCTAssertEqual(ts.filter { !$0.isFinal }.count, 1)
    }

    func testEmptyFinalFromServerIsAuthoritative() async throws {
        let transport = FakeLiveTransport()
        transport.onSend = { data, server in
            if data.isEmpty { server.final(""); server.completed() }
        }
        let fallback = FallbackRecorder()
        let client = makeClient(transport: transport, fallback: fallback)
        let events = try await connect(client)
        try await client.sendAudio(audio())
        transport.partial("嗯")
        try await Task.sleep(for: .milliseconds(30))
        try await client.endAudio()
        let ts = transcripts(await collect(events))
        XCTAssertEqual(ts.last?.isFinal, true)
        XCTAssertEqual(ts.last?.authoritativeText, "")
        XCTAssertTrue(fallback.audio.isEmpty)
    }

    func testHotwordLeakIsSanitizedInPartialAndFinal() async throws {
        let transport = FakeLiveTransport()
        transport.onSend = { data, server in
            if data.isEmpty { server.final("Type4Me Claude"); server.completed() }
        }
        let client = makeClient(transport: transport)
        let events = try await connect(client, hotwords: ["Type4Me", "Claude"])
        try await client.sendAudio(audio())
        try await client.endAudio()
        let ts = transcripts(await collect(events))
        XCTAssertEqual(ts.last?.authoritativeText,
                       ASRHotwordLeakSanitizer.sanitize("Type4Me Claude", hotwords: ["Type4Me", "Claude"]))
    }

    // MARK: Errors and fallbacks

    func testBrokenLiveConnectionFallsBackToWholeRecordingOverHTTP() async throws {
        let transport = FakeLiveTransport()
        let fallback = FallbackRecorder()
        fallback.result = "fallback text"
        let client = makeClient(transport: transport, fallback: fallback)
        let events = try await connect(client)

        try await client.sendAudio(audio())
        transport.partial("live")
        try await Task.sleep(for: .milliseconds(30))
        transport.drop()  // server crashed / restarted mid-recording
        try await Task.sleep(for: .milliseconds(30))
        try await client.sendAudio(audio())  // must not throw: keep recording
        try await client.endAudio()

        let ts = transcripts(await collect(events))
        XCTAssertEqual(ts.last?.authoritativeText, "fallback text")
        XCTAssertEqual(fallback.audio.count, 1)
        XCTAssertEqual(fallback.audio.first?.count, audio().count * 2, "fallback gets the whole recording")
        XCTAssertFalse(transport.endFrameSent)
    }

    func testSendFailureKeepsRecordingAndFallsBack() async throws {
        let transport = FakeLiveTransport()
        transport.failSends = true
        let fallback = FallbackRecorder()
        fallback.result = "ok"
        let client = makeClient(transport: transport, fallback: fallback)
        let events = try await connect(client)
        try await client.sendAudio(audio())
        try await client.sendAudio(audio())
        try await client.endAudio()
        let ts = transcripts(await collect(events))
        XCTAssertEqual(ts.last?.authoritativeText, "ok")
        XCTAssertEqual(fallback.audio.first?.count, audio().count * 2)
    }

    func testServerErrorDuringFinalUsesFallbackThenLastPartial() async throws {
        let transport = FakeLiveTransport()
        transport.onSend = { data, server in
            if data.isEmpty { server.push(#"{"type":"error","message":"metal oom"}"#) }
        }
        let fallback = FallbackRecorder()  // returns nil
        let client = makeClient(transport: transport, fallback: fallback)
        let events = try await connect(client)
        try await client.sendAudio(audio())
        transport.partial("last live text")
        try await Task.sleep(for: .milliseconds(30))
        try await client.endAudio()

        let seen = await collect(events)
        let ts = transcripts(seen)
        XCTAssertEqual(fallback.audio.count, 1)
        XCTAssertEqual(ts.last?.isFinal, true)
        XCTAssertEqual(ts.last?.authoritativeText, "last live text")
        XCTAssertFalse(hasError(seen))
    }

    func testFinalTimeoutOnHealthyTransportKeepsPartialAndSkipsFallback() async throws {
        let transport = FakeLiveTransport()  // never answers the end frame
        let fallback = FallbackRecorder()
        fallback.result = "after timeout"
        let client = makeClient(transport: transport, fallback: fallback, finalTimeout: 0.2)
        let events = try await connect(client)
        try await client.sendAudio(audio())
        transport.partial("latest live text")
        try await Task.sleep(for: .milliseconds(30))
        let start = ContinuousClock.now
        try await client.endAudio()
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
        let ts = transcripts(await collect(events))
        XCTAssertEqual(ts.last?.authoritativeText, "latest live text")
        XCTAssertTrue(fallback.audio.isEmpty, "a busy healthy server must not get a second HTTP decode")
        XCTAssertGreaterThanOrEqual(transport.closeCount, 1, "timeout closes the socket so the server sees the disconnect")
    }

    func testFinalTimeoutOnBrokenTransportStillUsesFallback() async throws {
        let transport = FakeLiveTransport()
        let fallback = FallbackRecorder()
        fallback.result = "after broken live path"
        let client = makeClient(transport: transport, fallback: fallback, finalTimeout: 0.2)
        let events = try await connect(client)
        try await client.sendAudio(audio())
        transport.drop()
        try await Task.sleep(for: .milliseconds(30))
        try await client.endAudio()
        let ts = transcripts(await collect(events))
        XCTAssertEqual(ts.last?.authoritativeText, "after broken live path")
        XCTAssertEqual(fallback.audio.count, 1)
    }

    func testNothingAvailableReportsErrorAndEmptyFinal() async throws {
        let transport = FakeLiveTransport()
        transport.onSend = { data, server in if data.isEmpty { server.drop() } }
        let client = makeClient(transport: transport, fallback: FallbackRecorder())
        let events = try await connect(client)
        try await client.sendAudio(audio())
        try await client.endAudio()
        let seen = await collect(events)
        XCTAssertTrue(hasError(seen))
        XCTAssertEqual(transcripts(seen).last?.isFinal, true)
        XCTAssertEqual(transcripts(seen).last?.authoritativeText, "")
    }

    func testVeryShortRecordingFinishesEmptyWithoutServerRoundTrip() async throws {
        let transport = FakeLiveTransport()
        let client = makeClient(transport: transport)
        let events = try await connect(client)
        try await client.sendAudio(audio(seconds: 0.1))
        try await client.endAudio()
        let ts = transcripts(await collect(events))
        XCTAssertEqual(ts.last?.isFinal, true)
        XCTAssertEqual(ts.last?.authoritativeText, "")
        XCTAssertFalse(transport.endFrameSent)
    }

    func testConnectFailsWhenServerHasWrongModel() async throws {
        let transport = FakeLiveTransport()
        let client = makeClient(transport: transport, endpointError: Qwen3LargeASRError.wrongModelLoaded)
        do {
            try await client.connect(config: config, options: ASRRequestOptions())
            XCTFail("expected wrong model error")
        } catch let error as Qwen3LargeASRError {
            XCTAssertEqual(error, .wrongModelLoaded)
        }
        XCTAssertTrue(transport.sent.isEmpty)
    }

    // MARK: Cancel / reuse

    func testDisconnectDuringFinalReturnsPromptlyAndClosesTransport() async throws {
        let transport = FakeLiveTransport()  // never answers
        let client = makeClient(transport: transport, finalTimeout: 30)
        _ = try await connect(client)
        try await client.sendAudio(audio())
        let ending = Task { try await client.endAudio() }
        try await Task.sleep(for: .milliseconds(50))
        let start = ContinuousClock.now
        await client.disconnect()
        try await ending.value
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
        XCTAssertGreaterThanOrEqual(transport.closeCount, 1)
    }

    func testDisconnectWhileEndFrameIsSendingDoesNotWaitForFinalTimeout() async throws {
        let transport = FakeLiveTransport()
        transport.holdEndFrame = true
        let client = makeClient(transport: transport, finalTimeout: 30)
        _ = try await connect(client)
        try await client.sendAudio(audio())
        let ending = Task { try await client.endAudio() }
        let deadline = ContinuousClock.now + .seconds(2)
        while !transport.isHoldingEndFrame, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(transport.isHoldingEndFrame)

        await client.disconnect()  // user cancels while the end frame is in flight
        let start = ContinuousClock.now
        transport.releaseEndFrame()
        try await ending.value
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
    }

    func testAudioAfterStopIsNotSent() async throws {
        let transport = FakeLiveTransport()
        transport.onSend = { data, server in
            if data.isEmpty { server.final("x"); server.completed() }
        }
        let client = makeClient(transport: transport)
        _ = try await connect(client)
        try await client.sendAudio(audio())
        try await client.endAudio()
        let frames = transport.sent.count
        try await client.sendAudio(audio())
        XCTAssertEqual(transport.sent.count, frames)
    }

    func testReconnectStartsCleanSession() async throws {
        let first = FakeLiveTransport()
        let second = FakeLiveTransport()
        let transports = [first, second]
        let counter = Counter()
        for t in transports {
            t.onSend = { data, server in if data.isEmpty { server.final("done"); server.completed() } }
        }
        let endpoint = self.endpoint
        let client = Qwen3LargeASRClient(
            endpointProvider: { endpoint },
            transportFactory: { _ in transports[counter.next()] }
        )
        var events = try await connect(client)
        try await client.sendAudio(audio())
        first.partial("first session")
        try await Task.sleep(for: .milliseconds(30))
        try await client.endAudio()
        _ = await collect(events)
        await client.disconnect()

        events = try await connect(client)
        try await client.sendAudio(audio())
        try await client.endAudio()
        let ts = transcripts(await collect(events))
        XCTAssertEqual(ts.map(\.authoritativeText), ["done"])
        XCTAssertEqual(second.audioFrames.count, 1)
    }

    // MARK: Hard end-of-audio deadline

    private func makeDeadlineClient(
        transport: FakeLiveTransport,
        budget: TimeInterval,
        finalTimeout: TimeInterval = 30,
        fallback: Qwen3LargeASRClient.BatchFallback? = nil
    ) -> Qwen3LargeASRClient {
        let endpoint = self.endpoint
        return Qwen3LargeASRClient(
            endpointProvider: { endpoint },
            transportFactory: { _ in transport },
            batchFallback: fallback,
            finalTimeout: finalTimeout,
            overallBudget: budget
        )
    }

    /// Collects every event until the stream finishes (on disconnect).
    private func record(_ events: AsyncStream<RecognitionEvent>) -> Task<[RecognitionEvent], Never> {
        Task {
            var seen: [RecognitionEvent] = []
            for await event in events { seen.append(event) }
            return seen
        }
    }

    private func finals(_ events: [RecognitionEvent]) -> [RecognitionTranscript] {
        transcripts(events).filter(\.isFinal)
    }

    private func completions(_ events: [RecognitionEvent]) -> Int {
        events.filter { if case .completed = $0 { return true }; return false }.count
    }

    func testDefaultBudgetLeavesHeadroomBeforeSessionTimeout() {
        XCTAssertLessThanOrEqual(Qwen3LargeASRClient.defaultOverallBudget, BatchASRHTTP.requestTimeout)
        XCTAssertLessThan(Qwen3LargeASRClient.defaultOverallBudget, BatchASRHTTP.requestTimeout + 5)
    }

    func testHungFallbackIgnoringCancellationStillFinishesAtDeadlineWithLastPartial() async throws {
        let transport = FakeLiveTransport()
        let gotDeadline = Counter()
        let client = makeDeadlineClient(transport: transport, budget: 0.3, fallback: { _, _ in
            _ = gotDeadline.next()
            // Never returns and ignores cancellation (e.g. a stuck request).
            await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
            return "too late"
        })
        let collector = record(try await connect(client))
        try await client.sendAudio(audio())
        transport.partial("实时文字")
        try await Task.sleep(for: .milliseconds(30))
        transport.drop()  // live path gone, so the fallback runs
        try await Task.sleep(for: .milliseconds(30))

        let start = ContinuousClock.now
        try await client.endAudio()
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(900))
        XCTAssertEqual(gotDeadline.next(), 1, "fallback was attempted")

        try await Task.sleep(for: .milliseconds(200))
        await client.disconnect()
        let seen = await collector.value
        XCTAssertEqual(finals(seen).map(\.authoritativeText), ["实时文字"], "latest partial promoted once")
        XCTAssertEqual(completions(seen), 1)
        XCTAssertFalse(hasError(seen))
    }

    func testStalledEndFrameSendFinishesAtDeadline() async throws {
        let transport = FakeLiveTransport()
        transport.holdEndFrame = true  // never released
        let client = makeDeadlineClient(transport: transport, budget: 0.3)
        let collector = record(try await connect(client))
        try await client.sendAudio(audio())
        transport.partial("partial before stop")
        try await Task.sleep(for: .milliseconds(30))

        let start = ContinuousClock.now
        try await client.endAudio()
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(900))
        await client.disconnect()
        let seen = await collector.value
        XCTAssertEqual(finals(seen).map(\.authoritativeText), ["partial before stop"])
        XCTAssertEqual(completions(seen), 1)
    }

    func testDeadlineWithoutAnyTextReportsErrorAndEmptyFinal() async throws {
        let transport = FakeLiveTransport()  // never answers the end frame
        let client = makeDeadlineClient(transport: transport, budget: 0.25)
        let collector = record(try await connect(client))
        try await client.sendAudio(audio())
        try await client.endAudio()
        await client.disconnect()
        let seen = await collector.value
        XCTAssertTrue(hasError(seen))
        XCTAssertEqual(finals(seen).map(\.authoritativeText), [""])
        XCTAssertEqual(completions(seen), 1)
    }

    func testLateServerFinalAndLateFallbackAfterDeadlineAreIgnored() async throws {
        let transport = FakeLiveTransport()
        let release = FakeLiveTransport()  // used only as a gate for the fallback
        let client = makeDeadlineClient(transport: transport, budget: 0.3, finalTimeout: 0.1, fallback: { _, _ in
            _ = try? await release.receive()  // returns only when the test pushes
            return "late fallback"
        })
        let collector = record(try await connect(client))
        try await client.sendAudio(audio())
        transport.partial("live")
        try await Task.sleep(for: .milliseconds(30))
        transport.drop()  // live path failed, so the HTTP fallback runs
        try await Task.sleep(for: .milliseconds(30))
        try await client.endAudio()  // fallback hangs past the 0.3 s deadline

        transport.final("late server final")
        release.push("go")
        try await Task.sleep(for: .milliseconds(200))
        await client.disconnect()
        let seen = await collector.value
        XCTAssertEqual(finals(seen).map(\.authoritativeText), ["live"])
        XCTAssertEqual(completions(seen), 1)
    }

    func testFallbackGetsTheRemainingDeadlineNotAFreshBudget() async throws {
        let transport = FakeLiveTransport()  // server final never arrives
        let observed = DeadlineBox()
        let client = makeDeadlineClient(transport: transport, budget: 0.5, finalTimeout: 0.2, fallback: { _, deadline in
            observed.set(deadline)
            return "fallback"
        })
        let collector = record(try await connect(client))
        try await client.sendAudio(audio())
        transport.drop()  // broken live path still uses HTTP fallback
        try await Task.sleep(for: .milliseconds(30))
        let start = ContinuousClock.now
        try await client.endAudio()
        await client.disconnect()
        let seen = await collector.value
        XCTAssertEqual(finals(seen).map(\.authoritativeText), ["fallback"])
        let deadline = try XCTUnwrap(observed.value)
        XCTAssertLessThanOrEqual(deadline, start + .milliseconds(520))
    }

    func testDisconnectDuringDeadlineWaitReturnsPromptlyWithoutFinal() async throws {
        let transport = FakeLiveTransport()
        let client = makeDeadlineClient(transport: transport, budget: 30)
        let collector = record(try await connect(client))
        try await client.sendAudio(audio())
        transport.partial("live")
        try await Task.sleep(for: .milliseconds(30))
        let ending = Task { try await client.endAudio() }
        try await Task.sleep(for: .milliseconds(50))
        let start = ContinuousClock.now
        await client.disconnect()
        try await ending.value
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(500))
        let seen = await collector.value
        XCTAssertTrue(finals(seen).isEmpty, "a cancelled session publishes nothing")
    }

    func testHealthChecksStopAtDeadline() async throws {
        // No server port is published in tests, so every attempt fails and
        // would otherwise sleep 1 s between 30 attempts.
        let start = ContinuousClock.now
        do {
            _ = try await Qwen3LargeASRClient.verifiedEndpoint(
                expectedModelPath: "/models/Qwen3-ASR-1.7B",
                attempts: 30,
                deadline: start + .milliseconds(250)
            )
            XCTFail("expected serverUnavailable")
        } catch let error as Qwen3LargeASRError {
            XCTAssertEqual(error, .serverUnavailable)
        }
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(700))
    }

    // MARK: Session wiring helpers

    func testFinishHintShowsLiveTextAndWaitsForWholeRecording() {
        let hint = RecognitionSession.qwen3LargeFinishHint(runsLLM: false, shortTextExemption: 3)
        XCTAssertTrue(hint.supportsRealtimeRecognition)
        XCTAssertTrue(hint.waitsForFullAudioRecognition)
        XCTAssertTrue(hint.performsCalibration)
        XCTAssertFalse(hint.runsLLM)
        XCTAssertEqual(hint.shortTextExemption, 3)
    }

    func testHistoryLabelNamesTheEngineUsed() {
        let standard = RecognitionSession.asrModelLabel(for: .sherpa, config: config)
        let large = RecognitionSession.asrModelLabel(for: .sherpa, config: config, localEngine: .qwen3Large)
        XCTAssertEqual(large, "Qwen3-ASR 1.7B", "no SenseVoice/calibration provider name")
        XCTAssertNotEqual(standard, large)
        XCTAssertEqual(standard, "\(ASRProvider.sherpa.displayName) · \(ModelManager.selectedStreamingModel.displayName)")
    }

    func testHealthParsingAndPathComparison() {
        let json = #"{"status":"ok","model_loaded":true,"model_path":"/a/b/Qwen3-ASR-1.7B","live_streaming":true}"#
        let health = SenseVoiceServerManager.parseHealth(Data(json.utf8))
        XCTAssertEqual(health?.modelPath, "/a/b/Qwen3-ASR-1.7B")
        XCTAssertEqual(health?.liveStreaming, true)
        // Older servers do not report the model; that must not count as a match.
        let legacy = SenseVoiceServerManager.parseHealth(Data(#"{"status":"ok","model_loaded":true}"#.utf8))
        XCTAssertNil(legacy?.modelPath)
        XCTAssertFalse(SenseVoiceServerManager.samePath(legacy?.modelPath, "/a/b/Qwen3-ASR-1.7B"))
        XCTAssertNil(SenseVoiceServerManager.parseHealth(Data("nope".utf8)))
        XCTAssertTrue(SenseVoiceServerManager.samePath("/a/b/../b/Qwen3-ASR-1.7B/", "/a/b/Qwen3-ASR-1.7B"))
        XCTAssertFalse(SenseVoiceServerManager.samePath("/a/Qwen3-ASR", "/a/Qwen3-ASR-1.7B"))
    }
}

private final class DeadlineBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ContinuousClock.Instant?
    func set(_ value: ContinuousClock.Instant) { lock.withLock { stored = value } }
    var value: ContinuousClock.Instant? { lock.withLock { stored } }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { defer { value += 1 }; return value } }
}
