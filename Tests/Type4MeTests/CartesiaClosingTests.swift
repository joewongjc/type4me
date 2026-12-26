import Network
import XCTest
import os
@testable import Type4Me

/// How the real client reads the end of a Cartesia session, run against a
/// WebSocket server on this machine. Ink-2 sends final chunks all the time, also
/// parts of words, and answers `finalize` with the rest followed by `flush_done`.
/// The client took the first chunk after release as the end and ignored
/// `flush_done`. No microphone, credentials or connection to Cartesia.
final class CartesiaClosingTests: XCTestCase {

    // MARK: - Letting go of the key

    /// The result of the first sentence was still on its way at release.
    func testEveryChunkAfterReleaseIsKept() async throws {
        let result = try await stop(afterFinalize: [.chunk("One."), .pause(0.2), .chunk(" Two."), .pause(0.2), .flushDone])
        XCTAssertEqual(result.text, "One. Two.")
        XCTAssertEqual(result.retries, 0)
    }

    /// The example from Cartesia's documentation: a chunk can end inside a word.
    func testAWordSplitAcrossChunksIsKept() async throws {
        let result = try await stop(
            beforeRelease: "Ink sends",
            afterFinalize: [.chunk(" deltas and may break wor"), .pause(0.2), .chunk("ds."), .flushDone]
        )
        XCTAssertEqual(result.text, "Ink sends deltas and may break words.")
    }

    func testShortRecordingKeepsEveryChunk() async throws {
        let result = try await stop(
            afterFinalize: [.chunk("One."), .pause(0.2), .chunk(" Two."), .pause(0.2), .flushDone], short: true
        )
        XCTAssertEqual(result.text, "One. Two.")
        XCTAssertEqual(result.retries, 0)
    }

    /// Everything had been recognized before release. This used to take 7 s.
    func testNothingNewReturnsWithFlushDone() async throws {
        let result = try await stop(beforeRelease: "One. Two.", afterFinalize: [.flushDone])
        XCTAssertEqual(result.text, "One. Two.")
        XCTAssertEqual(result.retries, 0)
        XCTAssertLessThan(result.elapsed, .seconds(1.5))
    }

    func testServerThatNeverSendsFlushDoneKeepsTheText() async throws {
        let result = try await stop(beforeRelease: "One.", afterFinalize: [.chunk(" Two.")])
        XCTAssertEqual(result.text, "One. Two.")
        XCTAssertEqual(result.retries, 0)
        XCTAssertLessThan(result.elapsed, .milliseconds(8500)) // 2 s + 5 s drain
    }

    /// Words may be missing then, so the whole recording is recognized again.
    func testConnectionLostAfterReleaseIsRetried() async throws {
        let steps: [LocalCartesiaServer.Step] = [.chunk(" Two."), .pause(0.2), .cut]
        let retried = try await stop(beforeRelease: "One.", afterFinalize: steps, retryText: "One. Two. Three.")
        XCTAssertEqual(retried.text, "One. Two. Three.")
        XCTAssertEqual(retried.retries, 1)
        XCTAssertLessThan(retried.elapsed, .seconds(1.5))
        XCTAssertEqual(retried.errors, [], "The error state would hide the recovered text")

        let failed = try await stop(beforeRelease: "One.", afterFinalize: steps)
        XCTAssertEqual(failed.text, "One. Two.")
        XCTAssertEqual(failed.retries, 1)
        XCTAssertEqual(failed.errors, [])
    }

    /// The error waits for the retry, but a lost recording must not end silently.
    func testConnectionLostWithoutTextShowsAnErrorOnlyIfTheRetryFails() async throws {
        for short in [true, false] {
            let retried = try await stop(afterFinalize: [.cut], short: short, retryText: "One.")
            XCTAssertEqual(retried.text, "One.")
            XCTAssertEqual(retried.errors, [])

            let failed = try await stop(afterFinalize: [.cut], short: short)
            XCTAssertNil(failed.text)
            XCTAssertEqual(failed.retries, 1)
            XCTAssertEqual(failed.errors, [CartesiaProtocolError.connectionLost.localizedDescription])
            XCTAssertFalse(failed.closesBar, "An empty result would close the bar with the error")

            let cancelled = try await stop(afterFinalize: [.cut], short: short, pressesEscape: true)
            XCTAssertNil(cancelled.text)
            XCTAssertEqual(cancelled.errors, [])
            XCTAssertTrue(cancelled.closesBar)
        }
    }

    /// The lost connection that follows must not replace the server's reason, and
    /// an empty result would close the bar that shows it.
    func testServerErrorBeforeTheConnectionIsLostIsTheOnlyOneShown() async throws {
        let reason = CartesiaProtocolError.serverError(title: "Quota", message: "Out of credits").localizedDescription
        for (short, ending) in [(true, [.pause(0.1), .cut]), (false, [.cut]), (false, [])] as [(Bool, [LocalCartesiaServer.Step])] {
            let result = try await stop(afterFinalize: [.error("Quota", "Out of credits")] + ending, short: short)
            XCTAssertNil(result.text)
            XCTAssertEqual(result.retries, 1)
            XCTAssertEqual(result.errors, [reason])
            XCTAssertFalse(result.closesBar)
            XCTAssertLessThan(result.elapsed, .seconds(1.5))
        }
        let withText = try await stop(beforeRelease: "One.", afterFinalize: [.error("Quota", "Out of credits"), .pause(0.1), .cut])
        XCTAssertEqual(withText.text, "One.")
        XCTAssertEqual(withText.errors, [reason])

        // The iPhone app shows the last error.
        let events = try await clientEvents(onAudio: [], afterFinalize: [.error("Quota", "Out of credits"), .pause(0.1), .cut])
        XCTAssertEqual(events, ["error", "completed"])
    }

    func testEscapeKeepsEveryChunkAndEndsWithFlushDone() async throws {
        let result = try await stop(
            beforeRelease: "One.", afterFinalize: [.chunk(" Two."), .pause(0.2), .chunk(" Three."), .flushDone],
            pressesEscape: true
        )
        XCTAssertEqual(result.text, "One. Two. Three.")
        XCTAssertEqual(result.retries, 0)
        XCTAssertLessThan(result.elapsed, .seconds(1.5))
    }

    func testRecordingWithoutWordsEndsWithFlushDone() async throws {
        for short in [true, false] {
            let result = try await stop(afterFinalize: [.flushDone], short: short)
            XCTAssertNil(result.text)
            XCTAssertEqual(result.retries, 0)
            XCTAssertLessThan(result.elapsed, .milliseconds(900), "short=\(short)")
        }
    }

    // MARK: - Recognizing the whole recording again

    func testRetryReturnsEveryChunk() async throws {
        let text = try await retry([.chunk("One."), .pause(0.2), .chunk(" Two."), .flushDone])
        XCTAssertEqual(text, "One. Two.")
        let silence = try await retry([.flushDone])
        XCTAssertNil(silence)
        let cut = try await retry([.chunk("One."), .cut])
        XCTAssertNil(cut)
    }

    func testRetryEndsWithoutFlushDone() async throws {
        let start = ContinuousClock.now
        let text = try await retry([.chunk("One."), .pause(0.2), .chunk(" Two.")], quietLimit: .milliseconds(700))
        XCTAssertEqual(text, "One. Two.")
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(3))
    }

    // MARK: - The events themselves, as the iPhone app reads them

    /// The iPhone app reads until the stream ends, and an error would be shown.
    func testStreamEndsWithFlushDoneAndIgnoresWhatFollows() async throws {
        let events = try await clientEvents(
            onAudio: [.flushDone, .chunk("One.")],
            afterFinalize: [.chunk(" Two."), .chunk(""), .chunk(" Three."), .flushDone, .chunk(" Four."), .pause(0.2), .cut]
        )
        XCTAssertEqual(events, ["One.", "One. Two.", "One. Two.", "One. Two. Three.", "completed"])
    }

    func testConnectionLostReportsAnErrorBeforeCompleting() async throws {
        let events = try await clientEvents(onAudio: [], afterFinalize: [.chunk("One."), .pause(0.1), .cut])
        XCTAssertEqual(events, ["One.", "connectionLost", "completed"])
    }

    // MARK: - Helpers

    private struct Result {
        let text: String?, retries: Int, elapsed: Duration
        /// What the floating bar was told to show.
        let errors: [String], closesBar: Bool
    }

    private func stop(
        beforeRelease: String? = nil, afterFinalize: [LocalCartesiaServer.Step], short: Bool = false,
        pressesEscape: Bool = false, retryText: String? = nil
    ) async throws -> Result {
        let server = try await LocalCartesiaServer.start(
            onAudio: beforeRelease.map { [.chunk($0)] } ?? [], afterFinalize: afterFinalize
        )
        defer { server.stop() }
        let client = CartesiaASRClient()
        try await client.connect(config: try config(), options: server.options)
        let retries = OSAllocatedUnfairLock(initialState: 0)
        let session = RecognitionSession()
        await session.prepareRecordingStopForTesting(client: client, config: try config(), provider: .cartesia) {
            retries.withLock { $0 += 1 }
            return retryText
        }
        let shown = OSAllocatedUnfairLock(initialState: [String]())
        await session.setOnASREvent { event in
            switch event {
            case .error(let error): shown.withLock { $0.append("error: " + error.localizedDescription) }
            case .processingResult(let text): shown.withLock { $0.append(text.isEmpty ? "close" : "result") }
            default: break
            }
        }
        // `.ready` restarts the recording clock, which makes it a short recording.
        if short { await session.ingestASREventForTesting(.ready) }
        try await client.sendAudio(Data(count: 6400))
        if beforeRelease != nil {
            let deadline = ContinuousClock.now + .seconds(5)
            while await !session.hasReceivedASRTextForTesting(), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        let start = ContinuousClock.now
        if pressesEscape { await session.abortInjection() }
        await session.stopRecording()
        let elapsed = ContinuousClock.now - start
        await client.disconnect()
        let events = shown.withLock { $0 }
        return Result(
            text: await session.stoppedTextForTesting(), retries: retries.withLock { $0 }, elapsed: elapsed,
            errors: events.filter { $0.hasPrefix("error: ") }.map { String($0.dropFirst(7)) },
            closesBar: events.contains("close")
        )
    }

    private func retry(
        _ afterFinalize: [LocalCartesiaServer.Step], quietLimit: Duration = .seconds(5)
    ) async throws -> String? {
        let server = try await LocalCartesiaServer.start(onAudio: [], afterFinalize: afterFinalize)
        defer { server.stop() }
        return await RecognitionSession.recognizeWholeRecording(
            Data(count: 6400), client: CartesiaASRClient(), config: try config(), options: server.options,
            quietLimit: quietLimit, noAnswerLimit: .seconds(3)
        )
    }

    private func clientEvents(
        onAudio: [LocalCartesiaServer.Step], afterFinalize: [LocalCartesiaServer.Step]
    ) async throws -> [String] {
        let server = try await LocalCartesiaServer.start(onAudio: onAudio, afterFinalize: afterFinalize)
        defer { server.stop() }
        let client = CartesiaASRClient()
        try await client.connect(config: try config(), options: server.options)
        let events = await client.events
        // The stream only ends by itself after `flush_done`; do not hang without it.
        let limit = Task {
            try await Task.sleep(for: .seconds(3))
            await client.disconnect()
        }
        defer { limit.cancel() }
        try await client.sendAudio(Data(count: 6400))
        if onAudio.isEmpty { try await client.endAudio() }
        var seen: [String] = []
        for await event in events {
            // Release once the server has played the script for the audio, which
            // the tests end with this text.
            if case .transcript = event, seen.isEmpty, !onAudio.isEmpty { try await client.endAudio() }
            switch event {
            case .transcript(let transcript): seen.append(transcript.displayText)
            case .error(CartesiaProtocolError.connectionLost): seen.append("connectionLost")
            case .error: seen.append("error")
            case .completed: seen.append("completed")
            default: break
            }
        }
        await client.disconnect()
        return seen
    }

    private func config() throws -> CartesiaASRConfig {
        try XCTUnwrap(CartesiaASRConfig(credentials: ["apiKey": "test-not-used"]))
    }
}

/// Plays one script for the first audio packet and one for `finalize`.
private final class LocalCartesiaServer: @unchecked Sendable {
    enum Step: Sendable {
        case chunk(String)
        case flushDone
        case error(String, String)
        case pause(TimeInterval)
        /// The connection drops. Without a pause before it, messages that the
        /// client has not read yet are lost as well.
        case cut
    }

    private let listener: NWListener

    var options: ASRRequestOptions {
        var options = ASRRequestOptions()
        options.cloudProxyURL = "ws://127.0.0.1:\(listener.port?.rawValue ?? 0)"
        return options
    }

    private init(listener: NWListener) { self.listener = listener }

    static func start(onAudio: [Step], afterFinalize: [Step]) async throws -> LocalCartesiaServer {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "cartesia.test.server")
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            receive(on: connection, queue: queue, onAudio: onAudio, afterFinalize: afterFinalize)
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume()
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        return LocalCartesiaServer(listener: listener)
    }

    func stop() { listener.cancel() }

    private static func receive(
        on connection: NWConnection, queue: DispatchQueue, onAudio: [Step], afterFinalize: [Step]
    ) {
        connection.receiveMessage { data, _, _, error in
            guard error == nil, let data else { return }
            let isFinalize = data == Data("finalize".utf8)
            play(isFinalize ? afterFinalize[...] : onAudio[...], on: connection, queue: queue)
            receive(on: connection, queue: queue, onAudio: isFinalize ? onAudio : [], afterFinalize: afterFinalize)
        }
    }

    private static func play(_ steps: ArraySlice<Step>, on connection: NWConnection, queue: DispatchQueue) {
        guard let step = steps.first else { return }
        let next = { @Sendable in play(steps.dropFirst(), on: connection, queue: queue) }
        switch step {
        case .chunk(let text):
            send(["type": "transcript", "is_final": true, "request_id": "test", "text": text], on: connection, then: next)
        case .flushDone:
            // Cartesia's example has `is_final: false` here, which means nothing.
            send(["type": "flush_done", "is_final": false, "request_id": "test"], on: connection, then: next)
        case .error(let title, let message):
            send(["type": "error", "status_code": 402, "title": title, "message": message], on: connection, then: next)
        case .pause(let seconds):
            queue.asyncAfter(deadline: .now() + seconds, execute: next)
        case .cut:
            connection.forceCancel()
        }
    }

    private static func send(_ message: [String: Any], on connection: NWConnection, then next: @escaping @Sendable () -> Void) {
        let context = NWConnection.ContentContext(
            identifier: "message", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)]
        )
        connection.send(
            content: try! JSONSerialization.data(withJSONObject: message), contentContext: context,
            completion: .contentProcessed { _ in next() }
        )
    }
}
