import Network
import XCTest
@testable import Type4Me

/// Runs the Soniox connection test against a local WebSocket server.
final class SonioxCredentialValidationTests: XCTestCase {

    func testSucceedsWhenTheServerFinishesTheSession() async throws {
        let server = try await LocalSonioxServer.start(reply: #"{"tokens":[],"finished":true}"#)
        defer { server.stop() }

        try await validate(against: server, timeout: .seconds(5))
    }

    func testReportsTheServerErrorForABadKey() async throws {
        let server = try await LocalSonioxServer.start(
            reply: #"{"tokens":[],"error_code":401,"error_message":"Incorrect API key provided."}"#
        )
        defer { server.stop() }

        do {
            try await validate(against: server, timeout: .seconds(5))
            XCTFail("A rejected key must not pass")
        } catch {
            XCTAssertEqual(
                error as? SonioxASRError,
                .serverRejected(code: 401, message: "Incorrect API key provided.")
            )
        }
    }

    func testTimesOutWhenTheServerNeverAnswers() async throws {
        let server = try await LocalSonioxServer.start(reply: nil)
        defer { server.stop() }

        let returned = expectation(description: "validation returned")
        let test = Task {
            defer { returned.fulfill() }
            do {
                try await validate(against: server, timeout: .milliseconds(300))
                XCTFail("Silence must not pass")
            } catch {
                XCTAssertEqual(error as? SonioxProtocolError, .validationTimedOut)
            }
        }
        await fulfillment(of: [returned], timeout: 5)
        test.cancel()
    }

    func testStopsPromptlyWhenTheCallerCancels() async throws {
        let server = try await LocalSonioxServer.start(reply: nil)
        defer { server.stop() }

        let returned = expectation(description: "validation returned")
        let test = Task {
            defer { returned.fulfill() }
            try? await validate(against: server, timeout: .seconds(60))
        }
        try await Task.sleep(for: .milliseconds(200))
        test.cancel()
        await fulfillment(of: [returned], timeout: 5)
    }

    private func validate(against server: LocalSonioxServer, timeout: Duration) async throws {
        let config = try XCTUnwrap(SonioxASRConfig(credentials: ["apiKey": "snx_test_key"]))
        var options = ASRRequestOptions()
        options.cloudProxyURL = "ws://127.0.0.1:\(server.port)"
        try await SonioxASRClient.validateCredentials(config: config, options: options, timeout: timeout)
    }
}

/// Answers the end-of-stream frame with `reply`, or never answers when it is nil.
private final class LocalSonioxServer: @unchecked Sendable {
    let port: UInt16
    private let listener: NWListener

    private init(listener: NWListener, port: UInt16) {
        self.listener = listener
        self.port = port
    }

    static func start(reply: String?) async throws -> LocalSonioxServer {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "soniox.test.server")
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            receive(on: connection, reply: reply)
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        return LocalSonioxServer(listener: listener, port: port)
    }

    func stop() { listener.cancel() }

    private static func receive(on connection: NWConnection, reply: String?) {
        connection.receiveMessage { data, context, _, error in
            guard error == nil else { return }
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                as? NWProtocolWebSocket.Metadata
            if metadata?.opcode == .text, data?.isEmpty ?? true, let reply {
                let context = NWConnection.ContentContext(
                    identifier: "reply", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)]
                )
                connection.send(content: Data(reply.utf8), contentContext: context, completion: .idempotent)
            }
            receive(on: connection, reply: reply)
        }
    }
}
