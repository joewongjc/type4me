import Network
import XCTest
import os
@testable import Type4Me

/// Issue #428: how the real client reads the end of a Volcano session, run
/// against a WebSocket server on this machine. The service flags its last response
/// with 0b0011; the client only knew an undocumented flag, so no result was ever
/// final and a retried recording lost its text.
final class VolcClosingTests: XCTestCase {

    func testLastResponseIsFinal() async throws {
        let events = try await eventsAfterEndPacket(.regular)
        XCTAssertEqual(events, ["把链接", "把链接发给我。 (final)", "completed"])
    }

    /// The server answers with gzip when the first request came with gzip.
    func testFirstRequestIsGzippedAndSoAreTheAnswers() async throws {
        let server = try await LocalVolcServer.start(ending: .regular)
        defer { server.stop() }
        let events = try await eventsAfterEndPacket(from: server)
        XCTAssertEqual(events, ["把链接", "把链接发给我。 (final)", "completed"])
        let request = try XCTUnwrap(server.firstRequests.first)
        XCTAssertEqual(try VolcHeader.decode(from: request).compression, .gzip)
    }

    func testLastResponseWithoutSpeechIsAnEmptyFinal() async throws {
        let events = try await eventsAfterEndPacket(.noSpeech)
        XCTAssertEqual(events, [" (final)", "completed"])
    }

    func testRetryReturnsTheFullText() async throws {
        let text = try await retry(.regular)
        XCTAssertEqual(text, "把链接发给我。")
        let unflagged = try await retry(.unflagged)
        XCTAssertEqual(unflagged, "把链接发给我。")
        let silence = try await retry(.noSpeech)
        XCTAssertEqual(silence, "")
    }

    /// `receive` fails with the same error as after a regular close.
    func testDroppedConnectionReportsAnErrorBeforeCompleting() async throws {
        let events = try await eventsAfterEndPacket(.cut)
        XCTAssertEqual(events, ["把链接", "connectionLost", "completed"])
    }

    func testEitherSignalOfARegularEndingIsEnough() async throws {
        let noCloseFrame = try await eventsAfterEndPacket(.lastResponseThenCut)
        XCTAssertEqual(noCloseFrame, ["把链接", "把链接发给我。 (final)", "completed"])
        let noFlag = try await eventsAfterEndPacket(.unflagged)
        XCTAssertEqual(noFlag, ["把链接", "把链接发给我。", "completed"])
    }

    /// The real service has never been seen doing this, but unfinished text after
    /// the last response used to replace the complete text.
    func testUnfinishedTextAfterTheLastResponseIsIgnored() async throws {
        let events = try await eventsAfterEndPacket(.lastResponseThenPartial)
        XCTAssertEqual(events, ["把链接", "把链接发给我。 (final)", "completed"])
        let retried = try await retry(.lastResponseThenPartial)
        XCTAssertEqual(retried, "把链接发给我。")
    }

    /// Sending the end packet takes a moment here, so everything the server says
    /// has arrived when the session begins to wait for the last response.
    func testUnfinishedTextAfterTheLastResponseDoesNotShortenTheResult() async throws {
        let server = try await LocalVolcServer.start(ending: .lastResponseThenPartial)
        defer { server.stop() }
        for short in [false, true] {
            let client = RedirectedVolcClient(url: server.options.cloudProxyURL, endPacketDelay: .milliseconds(60))
            try await client.connect(config: try config(), options: ASRRequestOptions())
            let retries = OSAllocatedUnfairLock(initialState: 0)
            let session = RecognitionSession()
            await session.prepareRecordingStopForTesting(client: client, config: try config(), provider: .volcano) {
                retries.withLock { $0 += 1 }
                return nil
            }
            // `.ready` restarts the recording clock, which makes it a short recording.
            if short { await session.ingestASREventForTesting(.ready) }
            await session.stopRecording()
            let text = await session.stoppedTextForTesting()
            XCTAssertEqual(text, "把链接发给我。", "short=\(short)")
            XCTAssertEqual(retries.withLock { $0 }, 0)
        }
    }

    /// Sentences that are complete while the user is still speaking do not end
    /// the text, not even if the service flagged them as its last response.
    func testTheNextSentenceIsShownWhileSpeaking() async throws {
        for flagged in [false, true] {
            let server = try await LocalVolcServer.start(ending: .sentencesWhileSpeaking(flagged: flagged))
            defer { server.stop() }
            let client = VolcASRClient()
            try await client.connect(config: try config(), options: server.options)
            // Ends the stream, so that a missing event fails the test instead of blocking it.
            let limit = Task {
                try await Task.sleep(for: .seconds(5))
                await client.disconnect()
            }
            defer { limit.cancel() }
            var events = await client.events.makeAsyncIterator()
            try await client.sendAudio(Data(count: 6400))
            var seen: [String] = []
            while seen.count < 3, case .transcript(let transcript)? = await events.next() {
                seen.append(transcript.displayText)
            }
            XCTAssertEqual(seen, ["第一句。", "第一句。第二", "第一句。第二句"], "flagged=\(flagged)")
            try await client.endAudio()
            guard case .transcript(let last)? = await events.next() else { return XCTFail("No last response") }
            XCTAssertEqual(last.displayText, "第一句。第二句。")
            XCTAssertTrue(last.isFinal)
            await client.disconnect()
        }

        // Flagged while speaking, but not after the end packet: the rest still counts.
        let server = try await LocalVolcServer.start(ending: .flaggedOnlyWhileSpeaking)
        defer { server.stop() }
        let client = VolcASRClient()
        try await client.connect(config: try config(), options: server.options)
        let limit = Task {
            try await Task.sleep(for: .seconds(5))
            await client.disconnect()
        }
        defer { limit.cancel() }
        var events = await client.events.makeAsyncIterator()
        try await client.sendAudio(Data(count: 6400))
        guard case .transcript(let first)? = await events.next() else { return XCTFail("No first sentence") }
        XCTAssertEqual(first.displayText, "第一句。")
        XCTAssertTrue(first.isFinal)
        try await client.endAudio()
        var rest: [String] = []
        while case .transcript(let transcript)? = await events.next() { rest.append(transcript.displayText) }
        XCTAssertEqual(rest, ["第一句。第二", "第一句。第二句。"])
        await client.disconnect()
    }

    /// Issue #465: the retry used to go out without any hotwords. It follows the
    /// same limits as the live session because both build the request the same way.
    func testRetrySendsTheSameHotwordsAsTheLiveSession() async throws {
        let saved = UserDefaults.standard.data(forKey: VolcRecognitionProfileStore.key)
        defer { UserDefaults.standard.set(saved, forKey: VolcRecognitionProfileStore.key) }
        var onePass = VolcTuningSettings()
        onePass.enableNonstream = false
        let words = (0..<5200).map { "自编热词\($0)" }
        let twoPassWords = Array(words.prefix(VolcProtocol.inlineHotwordWordLimit))
        let onePassWords = VolcProtocol.inlineHotwords(words, twoPass: false).words

        for (profile, expected) in [
            (VolcRecognitionProfile(preset: .fast, custom: nil), twoPassWords),
            (VolcRecognitionProfile(preset: .custom, custom: onePass), onePassWords),
        ] {
            VolcRecognitionProfileStore.save(profile)
            let server = try await LocalVolcServer.start(ending: .regular)
            defer { server.stop() }
            let url = server.options.cloudProxyURL
            var options = ASRRequestOptions(hotwords: words)

            let text = await RecognitionSession.recognizeWholeRecording(
                Data(count: 6400), client: RedirectedVolcClient(url: url), config: try config(),
                options: options, noAnswerLimit: nil
            )
            XCTAssertEqual(text, "把链接发给我。")
            options.cloudProxyURL = url
            let live = VolcASRClient()
            try await live.connect(config: try config(), options: options)
            try await live.sendAudio(Data(count: 6400))
            try await live.endAudio()
            for await _ in await live.events {}
            await live.disconnect()

            let sent = try server.firstRequests.map(Self.hotwords(inFirstRequest:))
            XCTAssertEqual(sent, [expected, expected])
        }
    }

    private static func hotwords(inFirstRequest message: Data) throws -> [String] {
        let payload = try VolcProtocol.gzipDecompress(Data(message.dropFirst(8)))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        let corpus = try XCTUnwrap((json["request"] as? [String: Any])?["corpus"] as? [String: Any])
        let context = Data(try XCTUnwrap(corpus["context"] as? String).utf8)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: context) as? [String: Any])
        return try XCTUnwrap(object["hotwords"] as? [[String: String]]).compactMap { $0["word"] }
    }

    func testRetryThatIsCutOffFailsInsteadOfReturningHalfTheText() async throws {
        let text = try await retry(.cut)
        XCTAssertNil(text)
    }

    /// Sent as one packet, 20 s of audio takes 32 s on this link, and the service
    /// hangs up after 8 s without a complete packet.
    func testRetryOnASlowLinkSendsSmallPackets() async throws {
        let text = try await retry(.regular, audioSeconds: 20, uploadKbps: 160)
        XCTAssertEqual(text, "把链接发给我。")
    }

    /// The server accepts the connection and then never answers.
    func testRetryEndsWhenTheRealClientGetsNoAnswer() async throws {
        let start = ContinuousClock.now
        let text = try await retry(.never, noAnswerLimit: .milliseconds(500))
        XCTAssertNil(text)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(3))
    }

    /// Without a route the connection is never established. The retry used to
    /// sit out the system's 60 s timeout, long after it had given up.
    func testRetryEndsWhenTheConnectionIsNeverEstablished() async throws {
        let listener = try NWListener(using: .tcp)
        let connections = OSAllocatedUnfairLock(initialState: [NWConnection]())
        listener.newConnectionHandler = { connection in
            // Accept and keep the connection, but never answer the handshake.
            connection.start(queue: .global())
            connections.withLock { $0.append(connection) }
        }
        let ready = expectation(description: "listening")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.start(queue: .global())
        defer { listener.cancel() }
        await fulfillment(of: [ready], timeout: 5)
        let url = "ws://127.0.0.1:\(listener.port?.rawValue ?? 0)"

        let start = ContinuousClock.now
        let text = await RecognitionSession.recognizeWholeRecording(
            Data(count: 6400), client: RedirectedVolcClient(url: url), config: try config(),
            options: ASRRequestOptions(), noAnswerLimit: .seconds(1)
        )
        XCTAssertNil(text)
        XCTAssertEqual(connections.withLock { $0.count }, 1, "The connection attempt must have started")
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(1500))
    }

    /// Guards the server above: it must reject what the real service rejects.
    func testServerGivesUpOnAPacketThatTakesTooLong() async throws {
        let events = try await eventsAfterEndPacket(.regular, packetSeconds: 20, uploadKbps: 160)
        XCTAssertEqual(events, ["server error 45000081", "completed"])
    }

    func testOnlyRegularCloseCodesCountAsNormal() {
        XCTAssertTrue(VolcASRClient.isNormalClosure(.normalClosure))
        XCTAssertTrue(VolcASRClient.isNormalClosure(.noStatusReceived))
        for code in [URLSessionWebSocketTask.CloseCode.invalid, .abnormalClosure, .internalServerError, .goingAway] {
            XCTAssertFalse(VolcASRClient.isNormalClosure(code))
        }
    }

    func testAnEmptyLastResponseKeepsEarlierText() {
        var accumulator = VolcTranscriptAccumulator(cjkAwareJoin: true)
        _ = accumulator.apply(
            result: VolcASRResult(text: "把链接发给我。", utterances: [VolcUtterance(text: "把链接发给我。", definite: true)]),
            isFinal: false
        )
        let last = accumulator.apply(result: VolcASRResult(text: "", utterances: []), isFinal: true).transcript
        XCTAssertEqual(last.displayText, "把链接发给我。")
        XCTAssertTrue(last.isFinal)
    }

    func testFlagsThatMarkTheLastMessage() {
        XCTAssertTrue(VolcMessageFlags.negativeSequenceLast.marksLastMessage)
        XCTAssertTrue(VolcMessageFlags.lastPacketNoSequence.marksLastMessage)
        XCTAssertTrue(VolcMessageFlags.asyncFinal.marksLastMessage)
        XCTAssertFalse(VolcMessageFlags.noSequence.marksLastMessage)
        XCTAssertFalse(VolcMessageFlags.positiveSequence.marksLastMessage)
    }

    private func eventsAfterEndPacket(
        _ ending: LocalVolcServer.Ending, packetSeconds: Double = 0.2, uploadKbps: Double? = nil
    ) async throws -> [String] {
        let server = try await LocalVolcServer.start(ending: ending, uploadKbps: uploadKbps)
        defer { server.stop() }
        return try await eventsAfterEndPacket(from: server, packetSeconds: packetSeconds)
    }

    private func eventsAfterEndPacket(from server: LocalVolcServer, packetSeconds: Double = 0.2) async throws -> [String] {
        let client = VolcASRClient()
        try await client.connect(config: try config(), options: server.options)
        let events = await client.events
        try await client.sendAudio(Data(count: Int(packetSeconds * 32000)))
        try await client.endAudio()
        var seen: [String] = []
        for await event in events {
            switch event {
            case .transcript(let transcript):
                seen.append(transcript.displayText + (transcript.isFinal ? " (final)" : ""))
            case .error(VolcASRError.connectionLost): seen.append("connectionLost")
            case .error(VolcProtocolError.serverError(let code, _)): seen.append("server error \(code ?? 0)")
            case .error(let error): seen.append("\(error)")
            case .completed: seen.append("completed")
            default: break
            }
        }
        await client.disconnect()
        return seen
    }

    private func retry(
        _ ending: LocalVolcServer.Ending, audioSeconds: Double = 0.2, uploadKbps: Double? = nil,
        noAnswerLimit: Duration? = nil
    ) async throws -> String? {
        let server = try await LocalVolcServer.start(ending: ending, uploadKbps: uploadKbps)
        defer { server.stop() }
        return await RecognitionSession.recognizeWholeRecording(
            Data(count: Int(audioSeconds * 32000)), client: RedirectedVolcClient(url: server.options.cloudProxyURL),
            config: try config(), options: ASRRequestOptions(), noAnswerLimit: noAnswerLimit
        )
    }

    private func config() throws -> VolcanoASRConfig {
        try XCTUnwrap(VolcanoASRConfig(credentials: ["apiKey": "test-not-used"]))
    }
}

/// The real client, connected to the local server.
private actor RedirectedVolcClient: SpeechRecognizer {
    private let client = VolcASRClient()
    private let url: String?
    private let endPacketDelay: Duration
    nonisolated var finishesWithoutFinalTranscript: Bool { client.finishesWithoutFinalTranscript }

    init(url: String?, endPacketDelay: Duration = .zero) {
        self.url = url
        self.endPacketDelay = endPacketDelay
    }

    var events: AsyncStream<RecognitionEvent> { get async { await client.events } }
    func connect(config: any ASRProviderConfig, options: ASRRequestOptions) async throws {
        var options = options
        options.cloudProxyURL = url
        try await client.connect(config: config, options: options)
    }
    func sendAudio(_ data: Data) async throws { try await client.sendAudio(data) }
    func endAudio() async throws {
        try await client.endAudio()
        if endPacketDelay > .zero { try await Task.sleep(for: endPacketDelay) }
    }
    func disconnect() async { await client.disconnect() }
}

/// Answers the end packet with the frames captured from the real service.
private final class LocalVolcServer: @unchecked Sendable {
    enum Ending: Sendable, Equatable {
        /// What the real service does: a partial, the full text flagged as the
        /// last response, then a close frame with code 1000.
        case regular
        /// The same for a recording without speech: the last response is empty.
        case noSpeech
        /// Text that is not flagged as the last response, then a close frame.
        case unflagged
        /// The last response without a close frame, as behind some proxies.
        case lastResponseThenCut
        /// Unfinished text after the last response, then a close frame.
        case lastResponseThenPartial
        /// A complete sentence and the beginning of the next one before the end
        /// packet. `flagged` marks the first one as the last response.
        case sentencesWhileSpeaking(flagged: Bool)
        /// A sentence flagged as the last response before the end packet, and the
        /// rest after it without the flag.
        case flaggedOnlyWhileSpeaking
        /// A partial, then the connection drops.
        case cut
        /// No answer at all.
        case never
    }

    /// How long the real service waits for the next complete packet.
    private static let packetTimeout: TimeInterval = 8

    private let listener: NWListener
    private let requests: OSAllocatedUnfairLock<[Data]>

    /// The first message of every connection.
    var firstRequests: [Data] { requests.withLock { $0 } }

    var options: ASRRequestOptions {
        var options = ASRRequestOptions()
        options.cloudProxyURL = "ws://127.0.0.1:\(listener.port?.rawValue ?? 0)"
        return options
    }

    private init(listener: NWListener, requests: OSAllocatedUnfairLock<[Data]>) {
        self.listener = listener
        self.requests = requests
    }

    /// With `uploadKbps`, the packet timeout applies to the time a packet of its
    /// size would need on such a link. Nothing is slowed down.
    static func start(ending: Ending, uploadKbps: Double? = nil) async throws -> LocalVolcServer {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "volc.test.server")
        let requests = OSAllocatedUnfairLock(initialState: [Data]())
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receiveMessage { data, _, _, error in
                guard error == nil, let data, let header = try? VolcHeader.decode(from: data) else { return }
                requests.withLock { $0.append(data) }
                // "服务端将使用客户端的压缩方法": it answers the way it was asked.
                receive(on: connection, ending: ending, uploadKbps: uploadKbps, compression: header.compression)
            }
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
        return LocalVolcServer(listener: listener, requests: requests)
    }

    func stop() { listener.cancel() }

    private static func receive(
        on connection: NWConnection, ending: Ending, uploadKbps: Double?, compression: VolcCompression
    ) {
        connection.receiveMessage { data, _, _, error in
            guard error == nil, let data else { return }
            if let uploadKbps, Double(data.count) * 8 / (uploadKbps * 1000) > packetTimeout {
                send([packetTimeoutError()], on: connection) { connection.forceCancel() }
                return
            }
            func response(_ text: String, definite: Bool, flags: VolcMessageFlags) -> Data {
                Self.response(text, definite: definite, flags: flags, compression: compression)
            }
            let header = try? VolcHeader.decode(from: data)
            guard header?.messageType == .audioOnlyRequest, header?.flags == .lastPacketNoSequence else {
                if case .sentencesWhileSpeaking(let flagged) = ending {
                    send([
                        response("第一句。", definite: true, flags: flagged ? .negativeSequenceLast : .positiveSequence),
                        response("第一句。第二", definite: false, flags: .positiveSequence),
                        response("第一句。第二句", definite: false, flags: .positiveSequence),
                    ], on: connection) {}
                } else if ending == .flaggedOnlyWhileSpeaking {
                    send([response("第一句。", definite: true, flags: .negativeSequenceLast)], on: connection) {}
                }
                receive(on: connection, ending: ending, uploadKbps: uploadKbps, compression: compression)
                return
            }
            if ending == .never { return }
            var responses = [response("把链接", definite: false, flags: .positiveSequence)]
            switch ending {
            case .regular, .lastResponseThenCut:
                responses.append(response("把链接发给我。", definite: true, flags: .negativeSequenceLast))
            case .lastResponseThenPartial:
                responses.append(response("把链接发给我。", definite: true, flags: .negativeSequenceLast))
                responses.append(response("把链接发", definite: false, flags: .positiveSequence))
            case .sentencesWhileSpeaking:
                responses = [response("第一句。第二句。", definite: true, flags: .negativeSequenceLast)]
            case .flaggedOnlyWhileSpeaking:
                responses = [
                    response("第一句。第二", definite: false, flags: .positiveSequence),
                    response("第一句。第二句。", definite: true, flags: .positiveSequence),
                ]
            case .noSpeech:
                responses = [response("", definite: false, flags: .negativeSequenceLast)]
            case .unflagged:
                responses.append(response("把链接发给我。", definite: true, flags: .positiveSequence))
            case .cut, .never:
                break
            }
            send(responses, on: connection) {
                if ending == .cut || ending == .lastResponseThenCut {
                    connection.forceCancel()
                } else {
                    let close = NWProtocolWebSocket.Metadata(opcode: .close)
                    close.closeCode = .protocolCode(.normalClosure)
                    connection.send(
                        content: nil,
                        contentContext: .init(identifier: "close", metadata: [close]),
                        completion: .idempotent
                    )
                }
            }
        }
    }

    private static func send(_ responses: [Data], on connection: NWConnection, then next: @escaping @Sendable () -> Void) {
        for data in responses {
            let context = NWConnection.ContentContext(
                identifier: "response", metadata: [NWProtocolWebSocket.Metadata(opcode: .binary)]
            )
            connection.send(content: data, contentContext: context, completion: .idempotent)
        }
        // Let the client read the responses before the connection goes away.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1, execute: next)
    }

    private static func packetTimeoutError() -> Data {
        let message = Data("Timed out waiting for the next audio packet".utf8)
        var data = Data([0x11, 0xF0, 0x10, 0x00])
        data.append(contentsOf: withUnsafeBytes(of: UInt32(45_000_081).bigEndian, Array.init))
        data.append(contentsOf: withUnsafeBytes(of: UInt32(message.count).bigEndian, Array.init))
        data.append(message)
        return data
    }

    private static func response(
        _ text: String, definite: Bool, flags: VolcMessageFlags, compression: VolcCompression
    ) -> Data {
        var payload = try! JSONSerialization.data(withJSONObject: [
            "result": ["text": text, "utterances": [["text": text, "definite": definite]]],
        ])
        if compression == .gzip { payload = try! VolcProtocol.gzipCompress(payload) }
        var data = VolcHeader(
            messageType: .serverResponse, flags: flags, serialization: .json, compression: compression
        ).encode()
        if flags.hasSequence { data.append(contentsOf: withUnsafeBytes(of: Int32(1).bigEndian, Array.init)) }
        data.append(contentsOf: withUnsafeBytes(of: UInt32(payload.count).bigEndian, Array.init))
        data.append(payload)
        return data
    }
}
