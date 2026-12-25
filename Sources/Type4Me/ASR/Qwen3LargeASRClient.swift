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
/// verified server; failing that, the last live text is used. A server-final
/// timeout on a still-healthy connection means that server is busy decoding
/// this same audio, so the last live text is kept instead of a second decode.
actor Qwen3LargeASRClient: SpeechRecognizer {

    typealias EndpointProvider = @Sendable () async throws -> Qwen3LiveEndpoint
    typealias TransportFactory = @Sendable (URL) -> any Qwen3LiveTransport
    /// Whole-recording retry. Must not outlive `deadline`; the client also
    /// stops waiting for it at the deadline either way.
    typealias BatchFallback = @Sendable (_ audio: Data, _ deadline: ContinuousClock.Instant) async -> String?

    private let logger = Logger(subsystem: "com.type4me.asr", category: "Qwen3Large")

    private let endpointProvider: EndpointProvider
    private let transportFactory: TransportFactory
    private let batchFallback: BatchFallback?
    private let finalTimeout: TimeInterval
    /// Hard limit for all of endAudio (end frame, final wait, health checks,
    /// fallback). RecognitionSession allows non-streaming local clients
    /// `BatchASRHTTP.requestTimeout + 5` (125 s); this stays below 120 s.
    private let overallBudget: TimeInterval
    static let defaultOverallBudget: TimeInterval = 115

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

    /// endAudio's caller, resumed by whichever of the final pass or the
    /// deadline publishes first (or by disconnect).
    private var endWaiter: CheckedContinuation<Void, Never>?
    private var finalPublished = false
    private var finalPassTask: Task<Void, Never>?
    private var deadlineTask: Task<Void, Never>?

    private static let bytesPerSecond = 16_000 * 2
    private static let minimumAudioBytes = Int(0.3 * 16_000) * 2
    private static let maxAudioBytes = 30 * 60 * bytesPerSecond

    init(
        endpointProvider: @escaping EndpointProvider = Qwen3LargeASRClient.defaultEndpoint,
        transportFactory: @escaping TransportFactory = { URLSessionQwen3LiveTransport(url: $0) },
        batchFallback: BatchFallback? = nil,
        finalTimeout: TimeInterval = 100,
        overallBudget: TimeInterval = Qwen3LargeASRClient.defaultOverallBudget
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

        guard allAudio.count >= Self.minimumAudioBytes else {
            DebugFileLogger.log("Qwen3Large endAudio: audio too short (\(allAudio.count) bytes)")
            publishFinal(text: "", generation: myGeneration)
            return
        }

        let deadline = ContinuousClock.now + .seconds(overallBudget)
        let liveTransport = liveBroken ? nil : transport
        // The final pass and the deadline run as unstructured tasks: nothing
        // here awaits a child that may ignore cancellation (a stalled send,
        // a hung HTTP request), so the deadline always returns on time.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            endWaiter = continuation
            deadlineTask = Task { [weak self] in
                try? await Task.sleep(until: deadline, clock: .continuous)
                guard !Task.isCancelled else { return }
                await self?.deadlineReached(generation: myGeneration)
            }
            finalPassTask = Task { [weak self] in
                guard let self else { return }
                let text = await self.runFinalPass(transport: liveTransport, deadline: deadline, generation: myGeneration)
                await self.publishFinal(text: text, generation: myGeneration)
            }
        }
        deadlineTask?.cancel()
        deadlineTask = nil
        finalPassTask?.cancel()
        finalPassTask = nil
    }

    /// End frame, server final, then the HTTP fallback, all bounded by `deadline`.
    /// Returns nil when no final text was obtained.
    private func runFinalPass(
        transport: (any Qwen3LiveTransport)?,
        deadline: ContinuousClock.Instant,
        generation gen: Int
    ) async -> String? {
        if let transport {
            do {
                try await transport.send(Data())
            } catch {
                markLiveBroken("end frame failed: \(error.localizedDescription)")
            }
            // disconnect() or the deadline may have finished the session
            // while the end frame was sending.
            guard gen == generation, !finalPublished else { return nil }
            if !liveBroken || earlyFinal != nil {
                if case .text(let text) = await waitForFinal(deadline: deadline) { return text }
            }
            guard gen == generation, !finalPublished else { return nil }
            // A timeout on a still-healthy socket means the server is decoding
            // this recording. HTTP /transcribe would wait on the same lock, so
            // keep the last live text and close the socket so the server can
            // skip a queued final. Real live-path failures still fall through.
            if !liveBroken {
                DebugFileLogger.log("Qwen3Large final: server final timed out on a healthy connection, keeping last live text")
                transport.close()
                self.transport = nil
                return nil
            }
        }
        guard gen == generation, !finalPublished, let batchFallback,
              ContinuousClock.now < deadline else { return nil }
        DebugFileLogger.log("Qwen3Large final: live path failed, using HTTP fallback (\(allAudio.count) bytes)")
        return await batchFallback(allAudio, deadline)
    }

    private func deadlineReached(generation gen: Int) {
        guard gen == generation, finalizing, !finalPublished else { return }
        DebugFileLogger.log("Qwen3Large final: \(overallBudget)s deadline reached")
        publishFinal(text: nil, generation: gen)
    }

    /// Publishes the session's final exactly once: the final text when there
    /// is one (an empty server final is kept as is), else the last live text,
    /// else an error with an empty final.
    private func publishFinal(text: String?, generation gen: Int) {
        guard gen == generation, !finalPublished else { return }
        finalPublished = true
        if let text {
            emitFinal(sanitize(text))
        } else if !latestPartial.isEmpty {
            DebugFileLogger.log("Qwen3Large final: unavailable, keeping last live text (\(latestPartial.count) chars)")
            emitFinal(latestPartial)
        } else {
            eventContinuation?.yield(.error(Qwen3LargeASRError.serverUnavailable))
            emitFinal("")
        }
        resolveFinal(.failed)  // release a final wait still in progress
        resumeEndWaiter()
    }

    private func resumeEndWaiter() {
        let waiter = endWaiter
        endWaiter = nil
        waiter?.resume()
    }

    // MARK: Disconnect

    func disconnect() async {
        generation += 1
        receiveTask?.cancel()
        receiveTask = nil
        transport?.close()
        transport = nil
        resolveFinal(.failed)
        resumeEndWaiter()
        deadlineTask?.cancel()
        deadlineTask = nil
        finalPassTask?.cancel()
        finalPassTask = nil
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

    private func waitForFinal(deadline: ContinuousClock.Instant) async -> FinalOutcome {
        if let earlyFinal {
            self.earlyFinal = nil
            return earlyFinal
        }
        let finalDeadline = min(deadline, ContinuousClock.now + .seconds(finalTimeout))
        let gen = generation
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(until: finalDeadline, clock: .continuous)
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
        DebugFileLogger.log("Qwen3Large final: server final timed out")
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
        finalPublished = false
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
            batchFallback: { audio, deadline in
                await httpFallback(audio: audio, deadline: deadline)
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
    /// With a `deadline`, every attempt, sleep, and health request fits before it.
    static func verifiedEndpoint(
        expectedModelPath: String,
        attempts: Int = 30,
        deadline: ContinuousClock.Instant? = nil
    ) async throws -> Qwen3LiveEndpoint {
        func remaining() -> Duration? { deadline.map { $0 - ContinuousClock.now } }
        for attempt in 0..<attempts {
            if attempt > 0 {
                var pause = Duration.seconds(1)
                if let left = remaining() { pause = min(pause, left) }
                guard pause > .zero else { break }
                try await Task.sleep(for: pause)
            }
            if let left = remaining(), left <= .zero { break }
            let requestTimeout = remaining().map { min(5, max(0.05, $0 / .seconds(1))) } ?? 5
            guard let port = SenseVoiceServerManager.currentQwen3Port,
                  let health = await SenseVoiceServerManager.health(port: port, timeout: requestTimeout)
            else { continue }
            guard SenseVoiceServerManager.samePath(health.modelPath, expectedModelPath) else {
                throw Qwen3LargeASRError.wrongModelLoaded
            }
            return Qwen3LiveEndpoint(port: port, modelPath: expectedModelPath)
        }
        throw Qwen3LargeASRError.serverUnavailable
    }

    private static func httpFallback(audio: Data, deadline: ContinuousClock.Instant) async -> String? {
        guard let expected = Qwen3LargeModel.installedModelPath(),
              let endpoint = try? await verifiedEndpoint(expectedModelPath: expected, attempts: 3, deadline: deadline),
              let url = URL(string: "http://127.0.0.1:\(endpoint.port)/transcribe")
        else { return nil }
        let left = (deadline - ContinuousClock.now) / .seconds(1)
        guard left > 0 else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.httpBody = audio
        request.timeoutInterval = left  // idle timeout only; the client deadline is the hard cap
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = json["text"] as? String
        else { return nil }
        return text
    }
}
