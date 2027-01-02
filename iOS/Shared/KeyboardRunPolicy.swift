import Foundation

/// What a dictation that runs entirely in the keyboard does at its limits
/// and when something breaks.
enum KeyboardRunPolicy {
    /// Batch services hold the whole recording in memory and several times
    /// that while uploading: 9.6 MB of audio at five minutes.
    static let batchLimit: TimeInterval = 300
    /// Below this the recording ends early rather than iOS ending the keyboard.
    static let lowMemoryMB: Double = 24

    static func recordingLimit(isStreaming: Bool, service: TimeInterval?) -> TimeInterval? {
        isStreaming ? service : min(service ?? batchLimit, batchLimit)
    }

    /// The simulator reports 0, meaning unknown.
    static func isLowOnMemory(availableMB: Double) -> Bool {
        availableMB > 0 && availableMB < lowMemoryMB
    }

    enum Step: Equatable {
        /// Use the text; `isPartial` when the service broke off.
        case use(isPartial: Bool)
        /// Let the app recognize the saved recording again.
        case handOver
        case fail
    }

    static func next(text: String, error: String?, canHandOver: Bool) -> Step {
        guard error != nil else { return text.isEmpty ? .fail : .use(isPartial: false) }
        if canHandOver { return .handOver }
        return text.isEmpty ? .fail : .use(isPartial: true)
    }

    enum CaptureStep: Equatable {
        /// Recognize what was recorded before it broke off.
        case finish
        /// Nothing recorded yet: the app's microphone takes the run.
        case useApp
        case fail
    }

    static func afterCaptureFailure(chunks: Int, appReady: Bool) -> CaptureStep {
        if chunks > 0 { return .finish }
        return appReady ? .useApp : .fail
    }
}
