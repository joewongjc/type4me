import Foundation
import Type4MeCorrectionCore

/// One dictation that never leaves the keyboard: recognized and processed
/// here, with the app's setup from `KeyboardSetupStore`.
@MainActor
final class KeyboardDictation {
    let requestID: UUID
    let mode: DictationMode
    let correction: CorrectionRequest?
    let isStreaming: Bool
    let recordingLimit: TimeInterval?
    var field: FieldContext?
    /// 100 ms pieces received so far.
    private(set) var chunks = 0
    /// Whether every piece is also on disk, for the app to try again.
    var isSaved = true
    /// The keyboard went away while this was being processed.
    var isDetached = false
    var task: Task<Void, Never>?
    var limitTask: Task<Void, Never>?

    private let setup: KeyboardSetup
    private let run: SpeechRun
    private let log: @MainActor (String) -> Void

    init?(
        requestID: UUID, mode: DictationMode, field: FieldContext?, correction: CorrectionRequest?,
        setup: KeyboardSetup, log: @escaping @MainActor (String) -> Void, onText: @escaping (String) -> Void
    ) {
        guard let entry = PhoneASR.entry(for: setup.asr.provider), let config = PhoneASR.config(for: setup.asr) else { return nil }
        self.requestID = requestID
        self.mode = mode
        self.field = field
        self.correction = correction
        self.setup = setup
        self.log = log
        let variant = entry.variant(for: config)
        isStreaming = variant.isStreaming
        recordingLimit = KeyboardRunPolicy.recordingLimit(
            isStreaming: variant.isStreaming, service: variant.maxRecordingDuration?(config)
        )
        // The shared code reads these from this process's own defaults.
        ASRIdentityStore.use(setup.asrUID)
        TextOutputSettings.apply(setup.textOutput)
        var options = PhoneASR.requestOptions(for: setup.asr)
        options.hotwords = setup.hotwords
        run = SpeechRun(client: variant.createClient(), isStreaming: variant.isStreaming)
        run.onText = onText
        run.start(config: config, options: options)
    }

    var service: String { PhoneASR.name(setup.asr.provider) }

    func send(_ pcm: Data) {
        chunks += 1
        run.send(pcm)
    }

    func recognize() async -> SpeechRun.Outcome {
        await run.finish()
    }

    func process(_ raw: String) async -> (text: String, note: String?) {
        await DictationText(snippets: setup.snippets, llm: setup.llm, log: log).process(raw, mode: mode, field: field)
    }

    func correct(_ request: CorrectionRequest, spoken: String) async -> CorrectionRunner.Result {
        let result = await CorrectionRunner.run(spoken: spoken, request: request, llm: setup.llm, log: log)
        guard case .replace(var outcome) = result else { return result }
        outcome.isHotword = setup.containsHotword(outcome.replacement)
        return .replace(outcome)
    }

    func cancel() {
        limitTask?.cancel()
        task?.cancel()
        run.cancel()
    }
}
