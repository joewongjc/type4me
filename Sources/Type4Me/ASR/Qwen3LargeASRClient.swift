import Foundation
import os

// MARK: - Transport

/// One live connection to the local Qwen3-ASR `/ws/stream` endpoint.
protocol Qwen3LiveTransport: Sendable {
    func send(_ data: Data) async throws
    /// Next text message from the server; throws when the connection closes.
    func receive() async throws -> String
    func close()
}

final class URLSessionQwen3LiveTransport: Qwen3LiveTransport, @unchecked Sendable {
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    init(url: URL) {
        let config = URLSessionConfiguration.default
        config.connectionProxyDictionary = [:]  // always loopback
        session = URLSession(configuration: config)
        task = session.webSocketTask(with: url)
        task.maximumMessageSize = 16 * 1024 * 1024
        task.resume()
    }

    func send(_ data: Data) async throws {
        try await task.send(.data(data))
    }

    func receive() async throws -> String {
        switch try await task.receive() {
        case .string(let text): return text
        case .data(let data): return String(decoding: data, as: UTF8.self)
        @unknown default: return ""
        }
    }

    func close() {
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }
}

/// Local server endpoint verified to be serving the expected model.
struct Qwen3LiveEndpoint: Sendable, Equatable {
    let port: Int
    let modelPath: String
}

enum Qwen3LargeASRError: Error, LocalizedError, Equatable {
    case modelNotInstalled
    case serverUnavailable
    case wrongModelLoaded

    var errorDescription: String? {
        switch self {
        case .modelNotInstalled:
            return L("Qwen3-ASR 1.7B 模型未安装，请在设置中下载", "Qwen3-ASR 1.7B is not installed. Download it in Settings.")
        case .serverUnavailable:
            return L("本地识别服务未就绪", "Local recognition service is not ready")
        case .wrongModelLoaded:
            return L("本地识别服务加载的模型不正确，请稍后重试", "The local recognition service loaded a different model. Try again shortly.")
        }
    }
}

// MARK: - Client

/// Single-model local recognizer: one resident Qwen3-ASR-1.7B produces the
/// live text while recording (windowed streaming decode on the server) and,
/// on stop, transcribes the whole recording again for the final text.
///
/// Partial results replace each other. Once `endAudio()` starts, partials are
/// ignored so a late one can never overwrite the final result. If the live
/// connection breaks, the whole recording is sent once over HTTP to the same
/// verified server; failing that, the last live text is used.
actor Qwen3LargeASRClient: SpeechRecognizer {

    typealias EndpointProvider = @Sendable () async throws -> Qwen3LiveEndpoint
    typealias TransportFactory = @Sendable (URL) -> any Qwen3LiveTransport
    typealias BatchFallback = @Sendable (_ audio: Data, _ timeout: TimeInterval) async -> String?

    private let logger = Logger(subsystem: "com.type4me.asr", category: "Qwen3Large")

    private let endpointProvider: EndpointProvider
    private let transportFactory: TransportFactory
    private let batchFallback: BatchFallback?
    private let finalTimeout: TimeInterval
    /// RecognitionSession gives non-streaming local clients
    /// `BatchASRHTTP.requestTimeout + 5` seconds for endAudio.
    private let overallBudget: TimeInterval

    private var eventContinuation: AsyncStream<RecognitionEvent>.Continuation?
    private var _events: AsyncStream<RecognitionEvent>?

    private var transport: (any Qwen3LiveTransport)?
    private var receiveTask: Task<Void, Never>?
    private var generation = 0
    private var hotwords: [String] = []
    private var allAudio = Data()
    private var latestPartial = ""
    private var liveBroken = false
    private var finalizing = false

    private enum FinalOutcome: Sendable {
        case text(String)
        case failed
    }
    private var finalWaiter: CheckedContinuation<FinalOutcome, Never>?
    private var earlyFinal: FinalOutcome?

    private static let bytesPerSecond = 16_000 * 2
    private static let minimumAudioBytes = Int(0.3 * 16_000) * 2
    private static let maxAudioBytes = 30 * 60 * bytesPerSecond

    init(
        endpointProvider: @escaping EndpointProvider = Qwen3LargeASRClient.defaultEndpoint,
        transportFactory: @escaping TransportFactory = { URLSessionQwen3LiveTransport(url: $0) },
        batchFallback: BatchFallback? = nil,
        finalTimeout: TimeInterval = 100,
        overallBudget: TimeInterval = 120
    ) {
        self.endpointProvider = endpointProvider
        self.transportFactory = transportFactory
        self.batchFallback = batchFallback
        self.finalTimeout = finalTimeout
        self.overallBudget = overallBudget
    }

    var events: AsyncStream<RecognitionEvent> {
        if let existing = _events { return existing }
        let (stream, continuation) = AsyncStream<RecognitionEvent>.makeStream()
        eventContinuation = continuation
        _events = stream
        return stream
    }

    // MARK: Connect

    func connect(config: any ASRProviderConfig, options: ASRRequestOptions) async throws {
        let (stream, continuation) = AsyncStream<RecognitionEvent>.makeStream()
        eventContinuation = continuation
        _events = stream

        generation += 1
        let myGeneration = generation
        resetSessionState()
        hotwords = options.hotwords

        let endpoint = try await endpointProvider()
        guard myGeneration == generation else { return }  // disconnected meanwhile

        guard let url = URL(string: "ws://127.0.0.1:\(endpoint.port)/ws/stream") else {
            throw Qwen3LargeASRError.serverUnavailable
        }
        let transport = transportFactory(url)
        self.transport = transport
        receiveTask = Task { [weak self] in
            await self?.receiveLoop(transport: transport, generation: myGeneration)
        }
        eventContinuation?.yield(.ready)
        logger.info("Qwen3-ASR 1.7B live client connected (port \(endpoint.port))")
        DebugFileLogger.log("Qwen3Large connected port=\(endpoint.port)")
    }

    // MARK: Audio

    func sendAudio(_ data: Data) async throws {
        guard !finalizing, !data.isEmpty else { return }
        if allAudio.count + data.count <= Self.maxAudioBytes {
            allAudio.append(data)
        }
        guard let transport, !liveBroken else { return }
        do {
            try await transport.send(data)
        } catch {
            // Keep recording; the final pass falls back to HTTP with all audio.
            markLiveBroken("send failed: \(error.localizedDescription)")
        }
    }

    func endAudio() async throws {
        guard !finalizing else { return }
        finalizing = true
        let myGeneration = generation
        let startedAt = ContinuousClock.now

        guard allAudio.count >= Self.minimumAudioBytes else {
            DebugFileLogger.log("Qwen3Large endAudio: audio too short (\(allAudio.count) bytes)")
            emitFinal("")
            return
        }

        var finalText: String?
        if let transport, !liveBroken {
            do {
                try await transport.send(Data())
                // disconnect() may have run while the end frame was sending;
                // its final-waiter cleanup already happened, so waiting now
                // would block for the full final timeout.
                guard myGeneration == generation else { return }
                switch await waitForFinal() {
                case .text(let text): finalText = text
                case .failed: break
                }
            } catch {
                markLiveBroken("end frame failed: \(error.localizedDescription)")
            }
        }
        guard myGeneration == generation else { return }

        if finalText == nil, let batchFallback {
            DebugFileLogger.log("Qwen3Large final: live path failed, using HTTP fallback (\(allAudio.count) bytes)")
            // Stay inside the session's end-of-audio budget.
            let elapsed = (ContinuousClock.now - startedAt) / .seconds(1)
            let remaining = max(10, overallBudget - elapsed)
            finalText = await batchFallback(allAudio, remaining)
            guard myGeneration == generation else { return }
        }

        if let finalText {
            emitFinal(sanitize(finalText))
        } else if !latestPartial.isEmpty {
            DebugFileLogger.log("Qwen3Large final: unavailable, keeping last live text (\(latestPartial.count) chars)")
            emitFinal(latestPartial)
        } else {
            eventContinuation?.yield(.error(Qwen3LargeASRError.serverUnavailable))
            emitFinal("")
        }
    }

    // MARK: Disconnect

    func disconnect() async {
        generation += 1
        receiveTask?.cancel()
        receiveTask = nil
        transport?.close()
        transport = nil
        resolveFinal(.failed)
        eventContinuation?.finish()
        eventContinuation = nil
        _events = nil
        resetSessionState()
        logger.info("Qwen3-ASR 1.7B live client disconnected")
    }

    // MARK: Receive

    private func receiveLoop(transport: any Qwen3LiveTransport, generation gen: Int) async {
        while !Task.isCancelled {
            let message: String
            do {
                message = try await transport.receive()
            } catch {
                guard gen == generation else { return }
                markLiveBroken("receive ended: \(error.localizedDescription)")
                resolveFinal(.failed)
                return
            }
            guard gen == generation else { return }
            handle(message)
        }
    }

    private func handle(_ message: String) {
        guard let data = message.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String
        else { return }

        switch type {
        case "transcript":
            let text = (json["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if json["is_final"] as? Bool == true {
                resolveFinal(.text(text))
            } else {
                updatePartial(text)
            }
        case "completed":
            // A final transcript always precedes "completed"; this only
            // matters if the server closed the stream without one.
            resolveFinal(.failed)
        case "error":
            let detail = json["message"] as? String ?? ""
            DebugFileLogger.log("Qwen3Large server error: \(detail)")
            markLiveBroken("server error")
            resolveFinal(.failed)
        default:
            break
        }
    }

    private func updatePartial(_ text: String) {
        guard !finalizing else { return }  // never let a late partial replace the final
        let sanitized = sanitize(text)
        guard sanitized != latestPartial else { return }
        latestPartial = sanitized
        eventContinuation?.yield(.transcript(RecognitionTranscript(
            confirmedSegments: [],
            partialText: sanitized,
            authoritativeText: "",
            isFinal: false
        )))
    }

    // MARK: Final

    private func waitForFinal() async -> FinalOutcome {
        if let earlyFinal {
            self.earlyFinal = nil
            return earlyFinal
        }
        let timeout = finalTimeout
        let gen = generation
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            await self?.timeoutFinal(generation: gen)
        }
        defer { timeoutTask.cancel() }
        return await withCheckedContinuation { continuation in
            finalWaiter = continuation
        }
    }

    private func timeoutFinal(generation gen: Int) {
        guard gen == generation, finalWaiter != nil else { return }
        DebugFileLogger.log("Qwen3Large final: timed out after \(finalTimeout)s")
        resolveFinal(.failed)
    }

    private func resolveFinal(_ outcome: FinalOutcome) {
        if let waiter = finalWaiter {
            finalWaiter = nil
            waiter.resume(returning: outcome)
        } else if finalizing, earlyFinal == nil {
            earlyFinal = outcome
        }
    }

    private func emitFinal(_ text: String) {
        eventContinuation?.yield(.transcript(RecognitionTranscript(
            confirmedSegments: text.isEmpty ? [] : [text],
            partialText: "",
            authoritativeText: text,
            isFinal: true
        )))
        eventContinuation?.yield(.completed)
        transport?.close()
        transport = nil
    }

    // MARK: Helpers

    private func sanitize(_ text: String) -> String {
        ASRHotwordLeakSanitizer.sanitize(text, hotwords: hotwords)
    }

    private func markLiveBroken(_ reason: String) {
        guard !liveBroken else { return }
        liveBroken = true
        DebugFileLogger.log("Qwen3Large live path broken: \(reason)")
    }

    private func resetSessionState() {
        allAudio = Data()
        latestPartial = ""
        liveBroken = false
        finalizing = false
        earlyFinal = nil
    }
}

// MARK: - Default server wiring

extension Qwen3LargeASRClient {

    /// Production client: starts (or restarts) the local server with the 1.7B
    /// model, verifies the loaded model, and falls back to `/transcribe` on
    /// the same verified server.
    static func makeDefault() -> Qwen3LargeASRClient {
        Qwen3LargeASRClient(
            endpointProvider: defaultEndpoint,
            batchFallback: { audio, timeout in
                await httpFallback(audio: audio, timeout: timeout)
            }
        )
    }

    @Sendable static func defaultEndpoint() async throws -> Qwen3LiveEndpoint {
        guard let expected = Qwen3LargeModel.installedModelPath() else {
            throw Qwen3LargeASRError.modelNotInstalled
        }
        try await SenseVoiceServerManager.shared.start()
        return try await verifiedEndpoint(expectedModelPath: expected)
    }

    /// Waits for `/health` and checks the server reports the expected model.
    static func verifiedEndpoint(
        expectedModelPath: String,
        attempts: Int = 30
    ) async throws -> Qwen3LiveEndpoint {
        for attempt in 0..<attempts {
            if attempt > 0 { try await Task.sleep(for: .seconds(1)) }
            guard let port = SenseVoiceServerManager.currentQwen3Port,
                  let health = await SenseVoiceServerManager.health(port: port)
            else { continue }
            guard SenseVoiceServerManager.samePath(health.modelPath, expectedModelPath) else {
                throw Qwen3LargeASRError.wrongModelLoaded
            }
            return Qwen3LiveEndpoint(port: port, modelPath: expectedModelPath)
        }
        throw Qwen3LargeASRError.serverUnavailable
    }

    private static func httpFallback(audio: Data, timeout: TimeInterval) async -> String? {
        guard let expected = Qwen3LargeModel.installedModelPath(),
              let endpoint = try? await verifiedEndpoint(expectedModelPath: expected, attempts: 3),
              let url = URL(string: "http://127.0.0.1:\(endpoint.port)/transcribe")
        else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.httpBody = audio
        request.timeoutInterval = timeout
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = json["text"] as? String
        else { return nil }
        return text
    }
}
