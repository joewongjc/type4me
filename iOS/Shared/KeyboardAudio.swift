import Foundation

/// Audio recorded inside the keyboard (the experimental switch in Settings),
/// kept until the text is in, in case the app has to recognize it instead: 16 kHz mono 16-bit PCM in ~100 ms files under
/// `ipc/audio/<request>/`, numbered from 0. The app deletes each one as it
/// reads it, so neither process ever holds the whole recording.
enum KeyboardAudio {
    static let sampleRate = 16_000
    /// 100 ms, the size `MicrophoneCapture` sends too.
    static let chunkSamples = 1_600

    static var directory: URL? {
        SharedContainer.ipcDirectory?.appendingPathComponent("audio", isDirectory: true)
    }

    /// Audio left behind by a run that never finished.
    static func removeAll(in directory: URL? = directory) {
        guard let directory else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    /// nil unless it is whole 16-bit samples.
    static func pcm(fromBase64 text: String) -> Data? {
        guard let data = Data(base64Encoded: text), !data.isEmpty, data.count.isMultiple(of: 2) else { return nil }
        return data
    }

    /// 0…1 for the waveform, on the same scale as `MicrophoneCapture`.
    static func level(of pcm: Data) -> Float {
        let count = pcm.count / 2
        guard count > 0 else { return 0 }
        var sum: Float = 0
        pcm.withUnsafeBytes { raw in
            for index in 0..<count {
                let sample = Float(raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)) / 32_768
                sum += sample * sample
            }
        }
        let rms = (sum / Float(count)).squareRoot()
        return min(1, max(0, (20 * log10(max(rms, 0.000_01)) + 50) / 50))
    }

    private static func file(_ index: Int, in folder: URL) -> URL {
        folder.appendingPathComponent("\(index).pcm")
    }

    /// Keyboard side.
    struct Writer {
        private let folder: URL
        private(set) var count = 0

        init?(requestID: UUID, in directory: URL? = KeyboardAudio.directory) {
            guard let directory else { return nil }
            folder = directory.appendingPathComponent(requestID.uuidString, isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            } catch {
                return nil
            }
        }

        mutating func append(_ pcm: Data) throws {
            try pcm.write(to: KeyboardAudio.file(count, in: folder), options: .atomic)
            count += 1
        }
    }

    /// App side.
    struct Reader {
        private let folder: URL
        private(set) var count = 0

        init?(requestID: UUID, in directory: URL? = KeyboardAudio.directory) {
            guard let directory else { return nil }
            folder = directory.appendingPathComponent(requestID.uuidString, isDirectory: true)
        }

        /// Hands over what has arrived since the last call, in order.
        mutating func drain(_ body: (Data) -> Void) {
            while true {
                let file = KeyboardAudio.file(count, in: folder)
                guard let pcm = try? Data(contentsOf: file) else { return }
                try? FileManager.default.removeItem(at: file)
                count += 1
                body(pcm)
            }
        }

        func remove() {
            try? FileManager.default.removeItem(at: folder)
        }
    }
}

/// When the keyboard records by itself, and when it gives up and hands the
/// dictation to the app's microphone.
enum KeyboardCapturePolicy {
    /// `failed` is set by the first failure and cleared the next time the
    /// keyboard appears, so a broken capture costs one press, not every one.
    static func recordsInKeyboard(enabled: Bool, failed: Bool) -> Bool {
        enabled && !failed
    }

    /// How long the first audio may take, page load included.
    static let startLimit: TimeInterval = 2.5
    /// Audio arrives every 100 ms, silent or not; a gap this long means the
    /// page or its microphone is gone.
    static let gapLimit: TimeInterval = 2

    enum Failure: String {
        case noStart = "no-audio-after-start"
        case stalled = "audio-stalled"
    }

    static func failure(startedAt: TimeInterval, lastAudioAt: TimeInterval?, now: TimeInterval) -> Failure? {
        guard let lastAudioAt else { return now - startedAt > startLimit ? .noStart : nil }
        return now - lastAudioAt > gapLimit ? .stalled : nil
    }
}
