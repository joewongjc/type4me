import Foundation

/// One recording going through a speech service, inside the keyboard. Same
/// steps and time limits as `VoiceSession` in the app, without anything that
/// needs the app.
@MainActor
final class SpeechRun {
    struct Limits {
        /// Until the client has taken all audio, then until its last result.
        var audioEnd: TimeInterval
        var final: TimeInterval

        static func standard(isStreaming: Bool) -> Limits {
            isStreaming
                ? Limits(audioEnd: 3, final: 2)
                : Limits(audioEnd: BatchASRHTTP.requestTimeout + 5, final: 5)
        }
    }

    struct Outcome: Equatable {
        /// What was recognized; with an `error`, possibly only a part of it.
        var text: String
        /// nil when the service worked, also when it heard nothing.
        var error: String?
    }

    /// The transcript so far.
    var onText: ((String) -> Void)?

    private let client: any SpeechRecognizer
    private let isStreaming: Bool
    private let limits: Limits
    private var chunks: AsyncStream<Data>.Continuation?
    private var pump: Task<Void, Never>?
    private var reader: Task<Void, Never>?
    private var transcript = ""
    private var latestIsFinal = false
    private var audioEnded = false
    private var completed = false
    private var error: String?

    init(client: any SpeechRecognizer, isStreaming: Bool, limits: Limits? = nil) {
        self.client = client
        self.isStreaming = isStreaming
        self.limits = limits ?? .standard(isStreaming: isStreaming)
    }

    func start(config: any ASRProviderConfig, options: ASRRequestOptions) {
        // Audio recorded while connecting waits in the stream.
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        chunks = continuation
        let client = client
        pump = Task { [weak self] in
            do {
                try await client.connect(config: config, options: options)
                let events = await client.events
                self?.read(events)
                for await chunk in stream { try? await client.sendAudio(chunk) }
                // Batch services upload and transcribe here.
                try await client.endAudio()
                self?.audioEnded = true
            } catch {
                guard let self else { return }
                self.audioEnded = true
                if self.error == nil {
                    self.error = L("识别服务出错：\(error.localizedDescription)", "The speech service failed: \(error.localizedDescription)")
                }
            }
        }
    }

    func send(_ pcm: Data) {
        chunks?.yield(pcm)
    }

    /// Ends the audio and waits for the last result.
    func finish() async -> Outcome {
        chunks?.finish()
        chunks = nil
        await wait(limits.audioEnd) { self.audioEnded || self.completed || self.error != nil }
        if !audioEnded, !completed, error == nil {
            error = L("识别服务没有回应", "The speech service didn't respond")
        }
        // A final may only close a sentence; more words can still follow.
        let finalEndsWait = !client.marksEverySentenceFinal
        await wait(limits.final) { (finalEndsWait && self.latestIsFinal) || self.completed || self.error != nil }
        let text = !isStreaming && !latestIsFinal ? "" : transcript
        let outcome = Outcome(text: text.trimmingCharacters(in: .whitespacesAndNewlines), error: error)
        cancel()
        return outcome
    }

    func cancel() {
        chunks?.finish()
        chunks = nil
        pump?.cancel()
        reader?.cancel()
        onText = nil
        let client = client
        Task { await client.disconnect() }
    }

    private func wait(_ limit: TimeInterval, until done: () -> Bool) async {
        let end = Date().addingTimeInterval(limit)
        while !done(), !Task.isCancelled, Date() < end { try? await Task.sleep(for: .milliseconds(40)) }
    }

    private func read(_ events: AsyncStream<RecognitionEvent>) {
        reader = Task { [weak self] in
            for await event in events {
                guard let self, !Task.isCancelled else { return }
                switch event {
                case .transcript(let latest):
                    let text = latest.displayText
                    guard !ASRRecognitionMode.isBatchRecordingPlaceholder(text) else { break }
                    // A blank interim frame keeps the text; a blank final
                    // batch result clears it.
                    if !text.isEmpty || (!self.isStreaming && latest.isFinal) { self.transcript = text }
                    self.latestIsFinal = latest.isFinal
                    if !text.isEmpty { self.onText?(text) }
                case .error(let failure):
                    self.error = failure.localizedDescription
                case .completed:
                    self.completed = true
                case .ready, .sessionReady:
                    break
                }
            }
            self?.completed = true
        }
    }
}
