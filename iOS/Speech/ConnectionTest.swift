import Foundation

enum ConnectionTest {
    enum State: Equatable {
        case idle
        case testing
        case passed(ms: Int)
        case failed(String)
    }

    static func llm(_ config: LLMEndpointConfig) async -> State {
        let started = Date()
        do {
            _ = try await ChatClient(config: config).complete(system: nil, user: L("回复“好”。", "Reply with “OK”."), timeout: 10)
            return .passed(ms: Int(Date().timeIntervalSince(started) * 1000))
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
