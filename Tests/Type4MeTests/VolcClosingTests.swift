import Network
import XCTest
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
        XCTAssertNil(silence)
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

    func testRetryThatIsCutOffFailsInsteadOfReturningHalfTheText() async throws {
        let text = try await retry(.cut)
        XCTAssertNil(text)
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

    private func eventsAfterEndPacket(_ ending: LocalVolcServer.Ending) async throws -> [String] {
        let server = try await LocalVolcServer.start(ending: ending)
        defer { server.stop() }
        let client = VolcASRClient()
        try await client.connect(config: try config(), options: server.options)
        let events = await client.events
        try await client.sendAudio(Data(count: 6400))
        try await client.endAudio()
        var seen: [String] = []
        for await event in events {
            switch event {
            case .transcript(let transcript):
                seen.append(transcript.displayText + (transcript.isFinal ? " (final)" : ""))
            case .error(VolcASRError.connectionLost): seen.append("connectionLost")
            case .error(let error): seen.append("\(error)")
            case .completed: seen.append("completed")
            default: break
            }
        }
        await client.disconnect()
        return seen
    }

    private func retry(_ ending: LocalVolcServer.Ending) async throws -> String? {
        let server = try await LocalVolcServer.start(ending: ending)
        defer { server.stop() }
        return await RecognitionSession.recognizeWholeRecording(
            Data(count: 6400), client: RedirectedVolcClient(options: server.options), config: try config()
        )
    }

    private func config() throws -> VolcanoASRConfig {
        try XCTUnwrap(VolcanoASRConfig(credentials: ["apiKey": "test-not-used"]))
    }
}

/// The real client, connected to the local server.
private actor RedirectedVolcClient: SpeechRecognizer {
    private let client = VolcASRClient()
    private let options: ASRRequestOptions
    nonisolated var finishesWithoutFinalTranscript: Bool { client.finishesWithoutFinalTranscript }

    init(options: ASRRequestOptions) { self.options = options }

    var events: AsyncStream<RecognitionEvent> { get async { await client.events } }
    func connect(config: any ASRProviderConfig, options: ASRRequestOptions) async throws {
        try await client.connect(config: config, options: self.options)
    }
    func sendAudio(_ data: Data) async throws { try await client.sendAudio(data) }
    func endAudio() async throws { try await client.endAudio() }
    func disconnect() async { await client.disconnect() }
}

/// Answers the end packet with the frames captured from the real service.
private final class LocalVolcServer: @unchecked Sendable {
    enum Ending: Sendable {
        /// What the real service does: a partial, the full text flagged as the
        /// last response, then a close frame with code 1000.
        case regular
        /// The same for a recording without speech: the last response is empty.
        case noSpeech
        /// Text that is not flagged as the last response, then a close frame.
        case unflagged
        /// The last response without a close frame, as behind some proxies.
        case lastResponseThenCut
        /// A partial, then the connection drops.
        case cut
    }

    private let listener: NWListener

    var options: ASRRequestOptions {
        var options = ASRRequestOptions()
        options.cloudProxyURL = "ws://127.0.0.1:\(listener.port?.rawValue ?? 0)"
        return options
    }

    private init(listener: NWListener) { self.listener = listener }

    static func start(ending: Ending) async throws -> LocalVolcServer {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "volc.test.server")
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            receive(on: connection, ending: ending)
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
        return LocalVolcServer(listener: listener)
    }

    func stop() { listener.cancel() }

    private static func receive(on connection: NWConnection, ending: Ending) {
        connection.receiveMessage { data, _, _, error in
            guard error == nil, let data else { return }
            let header = try? VolcHeader.decode(from: data)
            guard header?.messageType == .audioOnlyRequest, header?.flags == .lastPacketNoSequence else {
                receive(on: connection, ending: ending)
                return
            }
            var responses = [response("把链接", definite: false, flags: .positiveSequence)]
            switch ending {
            case .regular, .lastResponseThenCut:
                responses.append(response("把链接发给我。", definite: true, flags: .negativeSequenceLast))
            case .noSpeech:
                responses = [response("", definite: false, flags: .negativeSequenceLast)]
            case .unflagged:
                responses.append(response("把链接发给我。", definite: true, flags: .positiveSequence))
            case .cut:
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

    private static func response(_ text: String, definite: Bool, flags: VolcMessageFlags) -> Data {
        let payload = try! JSONSerialization.data(withJSONObject: [
            "result": ["text": text, "utterances": [["text": text, "definite": definite]]],
        ])
        var data = VolcHeader(
            messageType: .serverResponse, flags: flags, serialization: .json, compression: .none
        ).encode()
        if flags.hasSequence { data.append(contentsOf: withUnsafeBytes(of: Int32(1).bigEndian, Array.init)) }
        data.append(contentsOf: withUnsafeBytes(of: UInt32(payload.count).bigEndian, Array.init))
        data.append(payload)
        return data
    }
}
