import Foundation
import os

/// Voxtral Mini Transcribe Realtime 3 over the Mistral AI WebSocket API.
/// Waits for `session.created`, sends `session.update`, waits for `session.updated`
/// before audio starts (Voxtral 3 locks session settings on the first audio chunk),
/// and finishes on `transcription.done` after sending `input_audio.end`.
actor MistralASRClient: SpeechRecognizer {
    /// Commits with less audio than this (0.1s) are skipped; the session gets what is already shown.
    private static let minimumCommitBytes = MistralRealtimeProtocol.sampleRate * 2 / 10
    private static let handshakeTimeout: Duration = .seconds(10)

    private let logger = Logger(subsystem: "com.type4me.asr", category: "MistralASRClient")
    private var session: URLSession?
    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var eventContinuation: AsyncStream<RecognitionEvent>.Continuation?
    private var stream: AsyncStream<RecognitionEvent>?
    private var activeConfig: MistralASRConfig?
    private var rawConfirmedText = ""
    private var confirmedText = ""
    private var sentAudioBytes = 0
    private var awaitingCompletion = false
    private var didFinish = false

    var events: AsyncStream<RecognitionEvent> {
        if let stream { return stream }
        let (stream, continuation) = AsyncStream<RecognitionEvent>.makeStream()
        self.stream = stream
        eventContinuation = continuation
        return stream
    }

    func connect(config: any ASRProviderConfig, options: ASRRequestOptions = ASRRequestOptions()) async throws {
        guard let config = config as? MistralASRConfig else {
            throw MistralRealtimeProtocolError.invalidConfig
        }
        let (stream, continuation) = AsyncStream<RecognitionEvent>.makeStream()
        self.stream = stream
        eventContinuation = continuation
        activeConfig = config
        rawConfirmedText = ""
        confirmedText = ""
        sentAudioBytes = 0
        awaitingCompletion = false
        didFinish = false

        let request = try MistralRealtimeProtocol.makeRequest(config: config, options: options)
        let session = URLSession(configuration: options.urlSessionConfiguration)
        let task = session.webSocketTask(with: request)
        self.session = session
        webSocketTask = task
        task.resume()

        do {
            try await Self.performHandshake(
                task: task,
                config: config,
                hotwords: options.hotwords,
                timeout: Self.handshakeTimeout
            )
        } catch {
            if webSocketTask === task {
                disconnect()
            } else {
                task.cancel(with: .normalClosure, reason: nil)
                session.invalidateAndCancel()
            }
            throw error
        }

        // Guard against disconnect() running while suspended in performHandshake.
        guard webSocketTask === task else { return }
        startReceiveLoop()
        logger.info("Mistral realtime WebSocket connected")
    }

    func sendAudio(_ data: Data) async throws {
        guard let webSocketTask, !data.isEmpty else { return }
        try await webSocketTask.send(.string(MistralRealtimeProtocol.appendMessage(pcmData: data)))
        sentAudioBytes += data.count
    }

    func endAudio() async throws {
        guard let webSocketTask else { return }
        guard sentAudioBytes >= Self.minimumCommitBytes else {
            finish(with: confirmedText)
            return
        }
        awaitingCompletion = true
        try await webSocketTask.send(.string(MistralRealtimeProtocol.endAudioMessage))
    }

    func disconnect() {
        receiveTask?.cancel()
        receiveTask = nil
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
        session?.invalidateAndCancel()
        session = nil
        eventContinuation?.finish()
        eventContinuation = nil
        stream = nil
        activeConfig = nil
        rawConfirmedText = ""
        confirmedText = ""
        sentAudioBytes = 0
        awaitingCompletion = false
        didFinish = false
    }

    // MARK: - Handshake

    /// Runs the strict Voxtral 3 session setup handshake:
    /// receive `session.created` → send `session.update` → receive `session.updated`.
    private static func performHandshake(
        task: URLSessionWebSocketTask,
        config: MistralASRConfig,
        hotwords: [String],
        timeout: Duration
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                var didSendUpdate = false
                while true {
                    let message: URLSessionWebSocketTask.Message
                    do {
                        message = try await task.receive()
                    } catch {
                        throw connectionError(error, task: task)
                    }
                    let data: Data
                    switch message {
                    case .data(let value): data = value
                    case .string(let value): data = Data(value.utf8)
                    @unknown default: continue
                    }
                    switch try MistralRealtimeProtocol.parseEvent(data) {
                    case .sessionCreated:
                        guard !didSendUpdate else { continue }
                        didSendUpdate = true
                        let payload = MistralRealtimeProtocol.sessionUpdateMessage(
                            config: config,
                            hotwords: hotwords
                        )
                        do {
                            try await task.send(.string(payload))
                        } catch {
                            throw connectionError(error, task: task)
                        }
                    case .sessionUpdated:
                        return
                    case .delta, .done, .ignored:
                        continue
                    }
                }
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw MistralRealtimeProtocolError.validationTimedOut
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    // MARK: - Receiving

    private func startReceiveLoop() {
        receiveTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                guard let task = await self.webSocketTask else { break }
                do {
                    let message = try await task.receive()
                    await self.handle(message)
                } catch {
                    if !Task.isCancelled {
                        await self.fail(Self.connectionError(error, task: task))
                    }
                    break
                }
            }
        }
    }

    private func handle(_ message: URLSessionWebSocketTask.Message) {
        let data: Data
        switch message {
        case .data(let value): data = value
        case .string(let value): data = Data(value.utf8)
        @unknown default: return
        }

        let event: MistralRealtimeEvent
        do {
            event = try MistralRealtimeProtocol.parseEvent(data)
        } catch {
            fail(error)
            return
        }

        switch event {
        case .delta(let text):
            guard !text.isEmpty else { return }
            rawConfirmedText += text
            confirmedText = activeConfig?.normalizeChineseScript(rawConfirmedText) ?? rawConfirmedText
            emitTranscript(isFinal: false)
        case .done(let transcript, let detectedLanguage):
            let base = transcript.isEmpty ? rawConfirmedText : transcript
            let normalized = activeConfig?.normalizeChineseScript(base, detectedLanguage: detectedLanguage) ?? base
            finish(with: normalized)
        case .sessionCreated, .sessionUpdated, .ignored:
            break
        }
    }

    private func emitTranscript(isFinal: Bool) {
        let transcript = RecognitionTranscript(
            confirmedSegments: confirmedText.isEmpty ? [] : [confirmedText],
            partialText: "",
            authoritativeText: confirmedText,
            isFinal: isFinal
        )
        eventContinuation?.yield(.transcript(transcript))
    }

    private func finish(with text: String) {
        guard !didFinish else { return }
        didFinish = true
        awaitingCompletion = false
        receiveTask?.cancel()
        receiveTask = nil
        confirmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        emitTranscript(isFinal: true)
        eventContinuation?.yield(.completed)
        eventContinuation?.finish()
    }

    private func fail(_ error: Error) {
        guard !didFinish else { return }
        logger.error("Mistral realtime error: \(error.localizedDescription, privacy: .public)")
        eventContinuation?.yield(.error(error))
        if awaitingCompletion {
            awaitingCompletion = false
            didFinish = true
            eventContinuation?.yield(.completed)
            eventContinuation?.finish()
        }
    }

    /// Replaces the generic socket error of a rejected handshake with its HTTP status.
    private static func connectionError(_ error: Error, task: URLSessionWebSocketTask) -> Error {
        if let http = task.response as? HTTPURLResponse, http.statusCode != 101 {
            return MistralRealtimeProtocolError.handshakeFailed(statusCode: http.statusCode)
        }
        return error
    }

    // MARK: - Credential test

    /// Opens a realtime session and waits for the service to confirm `session.update`
    /// without sending audio.
    static func validateCredentials(config: any ASRProviderConfig, options: ASRRequestOptions) async throws {
        guard let config = config as? MistralASRConfig else {
            throw MistralRealtimeProtocolError.invalidConfig
        }
        let session = URLSession(configuration: options.urlSessionConfiguration)
        defer { session.invalidateAndCancel() }
        let task = session.webSocketTask(with: try MistralRealtimeProtocol.makeRequest(config: config, options: options))
        task.resume()
        defer { task.cancel(with: .normalClosure, reason: nil) }
        try await performHandshake(
            task: task,
            config: config,
            hotwords: options.hotwords,
            timeout: handshakeTimeout
        )
    }
}
