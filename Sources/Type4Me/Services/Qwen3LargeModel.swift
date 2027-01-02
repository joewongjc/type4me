import CryptoKit
import Foundation
import Observation
import os

// MARK: - Local ASR engine choice

/// Which local recognition setup the Sherpa (local) provider uses.
///
/// `standard` is the existing SenseVoice streaming + bundled Qwen3-ASR
/// calibration pipeline. `qwen3Large` is the opt-in single-model mode in which
/// one resident Qwen3-ASR-1.7B serves both the live text while recording and
/// the whole-recording transcription on stop.
enum LocalASREngine: String, CaseIterable, Sendable {
    case standard
    case qwen3Large = "qwen3-asr-1.7b"

    /// Local-only preference: the 1.7B weights are installed per Mac.
    static let defaultsKey = "tf_localASREngine"

    static func selected(in defaults: UserDefaults = .standard) -> LocalASREngine {
        defaults.string(forKey: defaultsKey).flatMap(LocalASREngine.init(rawValue:)) ?? .standard
    }

    static func setSelected(_ engine: LocalASREngine, in defaults: UserDefaults = .standard) {
        defaults.set(engine.rawValue, forKey: defaultsKey)
    }

    /// Whether this build and Mac can run the single-model mode at all.
    static var isSupportedOnThisMac: Bool {
        #if arch(arm64)
        return ModelManager.isQwen3ASRBundled
        #else
        return false
        #endif
    }

    /// The engine a new recording should use. The 1.7B mode only takes effect
    /// when it is selected, supported, and its weights are completely installed;
    /// otherwise the existing pipeline is used unchanged.
    static func effective(
        selected: LocalASREngine,
        isSupported: Bool,
        isInstalled: Bool
    ) -> LocalASREngine {
        guard selected == .qwen3Large, isSupported, isInstalled else { return .standard }
        return .qwen3Large
    }

    static var effective: LocalASREngine {
        effective(
            selected: selected(),
            isSupported: isSupportedOnThisMac,
            isInstalled: Qwen3LargeModel.isInstalled()
        )
    }
}

// MARK: - Model manifest

struct Qwen3LargeModelFile: Sendable, Equatable, Codable {
    let name: String
    let size: Int64
    let sha256: String
}

/// Official Qwen/Qwen3-ASR-1.7B checkpoint (unquantized), pinned by content.
///
/// Sizes and SHA-256 digests were taken from the Hugging Face revision below
/// and cross-checked against the ModelScope copy of the same repository; both
/// serve identical bytes, so either source is accepted only if every file
/// matches this manifest.
enum Qwen3LargeModel {
    static let directoryName = "Qwen3-ASR-1.7B"
    static let repository = "Qwen/Qwen3-ASR-1.7B"
    static let huggingFaceRevision = "7278e1e70fe206f11671096ffdd38061171dd6e5"
    static let markerFileName = "type4me-install.json"
    static let manifestVersion = 1

    static let files: [Qwen3LargeModelFile] = [
        .init(name: "config.json", size: 6_194,
              sha256: "2e74a751548b8ad7d7526d29365ad8144c345d8b412b1152d25dc6698452712f"),
        .init(name: "generation_config.json", size: 142,
              sha256: "1da527824d81e07118facff437e03f2e24a23311e3bdeb2368973fe77e5f275c"),
        .init(name: "preprocessor_config.json", size: 330,
              sha256: "45e120a4eda2c20c5d7f2ea9354e63536bf35e27aa573fb7cdf78017b378770d"),
        .init(name: "chat_template.json", size: 1_161,
              sha256: "75a8cfca24f00de72d796fbfed6858fc9614ef3dabd8696684cc3bc03a9c58ff"),
        .init(name: "tokenizer_config.json", size: 12_487,
              sha256: "4942d005604266809309cabc9f4e9cb89ce855d59b14681fdc0e1cc62ea26c4c"),
        .init(name: "vocab.json", size: 2_776_833,
              sha256: "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910"),
        .init(name: "merges.txt", size: 1_671_853,
              sha256: "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5"),
        .init(name: "model.safetensors.index.json", size: 64_821,
              sha256: "f994739fe38e5210b9e3e8ce6c6307315e2ceac3cb630e7b7414d69dce520f60"),
        .init(name: "model-00001-of-00002.safetensors", size: 4_220_320_824,
              sha256: "a4cd1f1a04d90b757dc7f7dd26254e69a013b19e80efe590a83c6a3bde8608d6"),
        .init(name: "model-00002-of-00002.safetensors", size: 478_200_688,
              sha256: "6e0b9d9e09e2e0238e7ef3cc8a484ab387e91b90f1900bedf88bc92d7929ccfc"),
    ]

    static var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }

    /// Download sources in order of preference. ModelScope is reachable from
    /// mainland China; Hugging Face is pinned to an exact revision.
    static func sourceURLs(for file: Qwen3LargeModelFile) -> [URL] {
        [
            URL(string: "https://modelscope.cn/models/\(repository)/resolve/master/\(file.name)")!,
            URL(string: "https://huggingface.co/\(repository)/resolve/\(huggingFaceRevision)/\(file.name)")!,
        ]
    }

    static var defaultBaseDirectory: URL {
        URL(fileURLWithPath: ModelManager.defaultModelsDir, isDirectory: true)
    }

    static func installDirectory(baseDirectory: URL = defaultBaseDirectory) -> URL {
        baseDirectory.appendingPathComponent(directoryName, isDirectory: true)
    }

    static func stagingDirectory(baseDirectory: URL = defaultBaseDirectory) -> URL {
        baseDirectory.appendingPathComponent(directoryName + ".partial", isDirectory: true)
    }

    struct InstallMarker: Codable, Equatable {
        let version: Int
        let repository: String
        let revision: String
        let files: [Qwen3LargeModelFile]
    }

    static func expectedMarker(files: [Qwen3LargeModelFile] = files) -> InstallMarker {
        InstallMarker(
            version: manifestVersion,
            repository: repository,
            revision: huggingFaceRevision,
            files: files
        )
    }

    /// A complete install has the marker written after every file was
    /// verified, and every file is still present with its expected size.
    static func isInstalled(
        baseDirectory: URL = defaultBaseDirectory,
        files: [Qwen3LargeModelFile] = files
    ) -> Bool {
        let dir = installDirectory(baseDirectory: baseDirectory)
        let markerURL = dir.appendingPathComponent(markerFileName)
        guard let data = try? Data(contentsOf: markerURL),
              let marker = try? JSONDecoder().decode(InstallMarker.self, from: data),
              marker == expectedMarker(files: files)
        else { return false }
        let fm = FileManager.default
        return files.allSatisfy { file in
            let path = dir.appendingPathComponent(file.name).path
            let size = (try? fm.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value
            return size == file.size
        }
    }

    static func installedModelPath(baseDirectory: URL = defaultBaseDirectory) -> String? {
        guard isInstalled(baseDirectory: baseDirectory) else { return nil }
        return installDirectory(baseDirectory: baseDirectory).path
    }

    static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: 8 * 1024 * 1024), !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Errors

enum Qwen3LargeModelError: Error, LocalizedError, Equatable {
    case insufficientDiskSpace(requiredGB: String, freeGB: String)
    case verificationFailed(file: String)
    case downloadFailed(file: String, detail: String)

    var errorDescription: String? {
        switch self {
        case .insufficientDiskSpace(let required, let free):
            return L("磁盘空间不足：需要约 \(required) GB，剩余 \(free) GB",
                     "Not enough disk space: about \(required) GB needed, \(free) GB free")
        case .verificationFailed(let file):
            return L("文件校验失败：\(file)，请重试", "Verification failed for \(file). Please retry.")
        case .downloadFailed(let file, let detail):
            return L("下载失败：\(file)（\(detail)）", "Download failed: \(file) (\(detail))")
        }
    }
}

// MARK: - File fetching

/// Downloads one remote file to a temporary local file.
protocol ModelFileFetching: Sendable {
    /// - Parameter progress: called with bytes written so far for this file.
    func fetch(
        _ url: URL,
        progress: @escaping @Sendable (Int64) -> Void
    ) async throws -> URL
}

/// URLSession download with progress, cancellation, and in-process resume.
final class URLSessionModelFileFetcher: ModelFileFetching, @unchecked Sendable {
    private let lock = NSLock()
    private var resumeData: [URL: Data] = [:]
    private let maxAttempts: Int

    init(maxAttempts: Int = 4) {
        self.maxAttempts = maxAttempts
    }

    func fetch(_ url: URL, progress: @escaping @Sendable (Int64) -> Void) async throws -> URL {
        var lastError: Error = URLError(.unknown)
        for attempt in 0..<maxAttempts {
            try Task.checkCancellation()
            if attempt > 0 {
                try await Task.sleep(for: .seconds(min(2 * attempt, 8)))
            }
            do {
                return try await fetchOnce(url, progress: progress)
            } catch {
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                lastError = error
                let nsError = error as NSError
                let resumable = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
                if let resumable {
                    lock.withLock { resumeData[url] = resumable }
                    continue
                }
                if nsError.domain == NSURLErrorDomain { continue }
                throw error
            }
        }
        throw lastError
    }

    private func fetchOnce(_ url: URL, progress: @escaping @Sendable (Int64) -> Void) async throws -> URL {
        let existing = lock.withLock { resumeData.removeValue(forKey: url) }
        let delegate = FetchDelegate(onProgress: progress)
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 6 * 3600
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task: URLSessionDownloadTask
        if let existing {
            task = session.downloadTask(withResumeData: existing)
        } else {
            task = session.downloadTask(with: URLRequest(url: url))
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.continuation = continuation
                task.resume()
            }
        } onCancel: { [weak self] in
            task.cancel { data in
                if let data { self?.lock.withLock { self?.resumeData[url] = data } }
            }
        }
    }

    func clearResumeData() {
        lock.withLock { resumeData.removeAll() }
    }

    private final class FetchDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        let onProgress: @Sendable (Int64) -> Void
        var continuation: CheckedContinuation<URL, Error>?
        private var fileURL: URL?
        private var fileError: Error?
        private var lastReported: Int64 = 0

        init(onProgress: @escaping @Sendable (Int64) -> Void) {
            self.onProgress = onProgress
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                        totalBytesExpectedToWrite: Int64) {
            // Report about every 4 MB so the UI is not flooded with updates.
            guard totalBytesWritten - lastReported >= 4_000_000
                    || totalBytesWritten == totalBytesExpectedToWrite else { return }
            lastReported = totalBytesWritten
            onProgress(totalBytesWritten)
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didFinishDownloadingTo location: URL) {
            if let http = downloadTask.response as? HTTPURLResponse,
               !(200...299).contains(http.statusCode) {
                fileError = URLError(.badServerResponse, userInfo: [
                    NSLocalizedDescriptionKey: "HTTP \(http.statusCode)",
                ])
                return
            }
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("type4me-qwen3-\(UUID().uuidString).download")
            do {
                try FileManager.default.moveItem(at: location, to: dest)
                fileURL = dest
            } catch {
                fileError = error
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let cont = continuation
            continuation = nil
            if let error {
                cont?.resume(throwing: error)
            } else if let fileError {
                cont?.resume(throwing: fileError)
            } else if let fileURL {
                cont?.resume(returning: fileURL)
            } else {
                cont?.resume(throwing: URLError(.cannotCreateFile))
            }
        }
    }
}

// MARK: - Installation pipeline

/// Downloads and verifies the 1.7B checkpoint into Application Support.
///
/// Each file is fetched to a temporary file, checked against the manifest's
/// size and SHA-256, and only then renamed into the staging directory, so a
/// staged file of the right size is always a verified file. Cancelled or
/// failed installs keep verified files for the next retry. The install
/// directory appears (atomically, by rename) only after every file passed and
/// the marker was written.
struct Qwen3LargeModelInstallJob: Sendable {
    let baseDirectory: URL
    let files: [Qwen3LargeModelFile]
    let sources: @Sendable (Qwen3LargeModelFile) -> [URL]
    let fetcher: any ModelFileFetching
    let freeDiskSpace: @Sendable (URL) -> Int64?
    /// Extra headroom required beyond the bytes still to download.
    let diskSpaceMargin: Int64

    init(
        baseDirectory: URL = Qwen3LargeModel.defaultBaseDirectory,
        files: [Qwen3LargeModelFile] = Qwen3LargeModel.files,
        sources: @escaping @Sendable (Qwen3LargeModelFile) -> [URL] = { Qwen3LargeModel.sourceURLs(for: $0) },
        fetcher: any ModelFileFetching = URLSessionModelFileFetcher(),
        freeDiskSpace: @escaping @Sendable (URL) -> Int64? = Qwen3LargeModelInstallJob.systemFreeDiskSpace,
        diskSpaceMargin: Int64 = 500_000_000
    ) {
        self.baseDirectory = baseDirectory
        self.files = files
        self.sources = sources
        self.fetcher = fetcher
        self.freeDiskSpace = freeDiskSpace
        self.diskSpaceMargin = diskSpaceMargin
    }

    static func systemFreeDiskSpace(_ url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    enum Phase: Sendable, Equatable {
        case downloading(file: String)
        case verifying(file: String)
        case finishing
    }

    struct Progress: Sendable, Equatable {
        var completedBytes: Int64
        var totalBytes: Int64
        var phase: Phase

        var fraction: Double {
            totalBytes > 0 ? min(1, Double(completedBytes) / Double(totalBytes)) : 0
        }
    }

    private var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }

    private func stagedSize(_ file: Qwen3LargeModelFile, in staging: URL) -> Int64? {
        let path = staging.appendingPathComponent(file.name).path
        return (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value
    }

    @discardableResult
    func run(onProgress: @escaping @Sendable (Progress) -> Void) async throws -> URL {
        let fm = FileManager.default
        let finalDir = Qwen3LargeModel.installDirectory(baseDirectory: baseDirectory)
        let staging = Qwen3LargeModel.stagingDirectory(baseDirectory: baseDirectory)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)

        let alreadyStaged = files.reduce(Int64(0)) { sum, file in
            stagedSize(file, in: staging) == file.size ? sum + file.size : sum
        }
        let remaining = totalBytes - alreadyStaged
        if let free = freeDiskSpace(baseDirectory), free < remaining + diskSpaceMargin {
            throw Qwen3LargeModelError.insufficientDiskSpace(
                requiredGB: String(format: "%.1f", Double(remaining + diskSpaceMargin) / 1e9),
                freeGB: String(format: "%.1f", Double(free) / 1e9)
            )
        }

        // Pending downloads from an interrupted run are never trusted. The
        // installer runs one job at a time, so nothing else is writing here.
        if let leftovers = try? fm.contentsOfDirectory(atPath: staging.path) {
            for name in leftovers where name.hasSuffix(".download") {
                try? fm.removeItem(at: staging.appendingPathComponent(name))
            }
        }

        var completed: Int64 = 0
        for file in files {
            try Task.checkCancellation()
            let target = staging.appendingPathComponent(file.name)
            if let size = stagedSize(file, in: staging) {
                // A file staged by an earlier attempt is hashed again before it
                // can be published; anything that changed since is replaced.
                if size == file.size {
                    onProgress(Progress(completedBytes: completed + file.size, totalBytes: totalBytes,
                                        phase: .verifying(file: file.name)))
                    let digest: String?
                    do {
                        digest = try Qwen3LargeModel.sha256Hex(of: target)
                    } catch is CancellationError {
                        throw CancellationError()  // keep the staged file for the next retry
                    } catch {
                        digest = nil
                    }
                    if digest == file.sha256 {
                        completed += file.size
                        continue
                    }
                }
                try? fm.removeItem(at: target)
            }

            var lastError: Error?
            var installed = false
            for url in sources(file) {
                try Task.checkCancellation()
                let base = completed
                onProgress(Progress(completedBytes: base, totalBytes: totalBytes, phase: .downloading(file: file.name)))
                let temp: URL
                do {
                    temp = try await fetcher.fetch(url) { written in
                        let clamped = min(max(0, written), file.size)
                        onProgress(Progress(
                            completedBytes: base + clamped,
                            totalBytes: self.totalBytes,
                            phase: .downloading(file: file.name)
                        ))
                    }
                } catch {
                    if Task.isCancelled || error is CancellationError { throw CancellationError() }
                    lastError = Qwen3LargeModelError.downloadFailed(
                        file: file.name, detail: error.localizedDescription
                    )
                    continue
                }

                onProgress(Progress(completedBytes: base + file.size, totalBytes: totalBytes, phase: .verifying(file: file.name)))
                // Unique per attempt, so an overlapping cancelled attempt can
                // never move or delete this attempt's file.
                let pending = staging.appendingPathComponent("\(file.name).\(UUID().uuidString).download")
                do {
                    try? fm.removeItem(at: pending)
                    try fm.moveItem(at: temp, to: pending)
                    let size = (try fm.attributesOfItem(atPath: pending.path)[.size] as? NSNumber)?.int64Value
                    let digest = size == file.size ? try Qwen3LargeModel.sha256Hex(of: pending) : ""
                    guard size == file.size, digest == file.sha256 else {
                        try? fm.removeItem(at: pending)
                        lastError = Qwen3LargeModelError.verificationFailed(file: file.name)
                        continue
                    }
                    try fm.moveItem(at: pending, to: target)
                    installed = true
                    break
                } catch {
                    try? fm.removeItem(at: pending)
                    try? fm.removeItem(at: temp)
                    if Task.isCancelled || error is CancellationError { throw CancellationError() }
                    throw error
                }
            }
            guard installed else {
                throw lastError ?? Qwen3LargeModelError.verificationFailed(file: file.name)
            }
            completed += file.size
        }

        try Task.checkCancellation()
        onProgress(Progress(completedBytes: totalBytes, totalBytes: totalBytes, phase: .finishing))
        let marker = Qwen3LargeModel.expectedMarker(files: files)
        let markerData = try JSONEncoder().encode(marker)
        try markerData.write(to: staging.appendingPathComponent(Qwen3LargeModel.markerFileName), options: .atomic)

        if fm.fileExists(atPath: finalDir.path) {
            try fm.removeItem(at: finalDir)
        }
        try fm.moveItem(at: staging, to: finalDir)
        return finalDir
    }
}

// MARK: - Shared installer state (Settings UI)

/// User-initiated download state for the 1.7B checkpoint. Shared so a
/// download keeps going while the Settings window is closed. Nothing here
/// downloads on its own; `startDownload()` is only called from a button.
@Observable @MainActor
final class Qwen3LargeModelInstaller {
    static let shared = Qwen3LargeModelInstaller()

    enum State: Equatable {
        case notInstalled
        case downloading(Qwen3LargeModelInstallJob.Progress)
        case installed
        case failed(Qwen3LargeModelError?)
    }

    private(set) var state: State
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var downloadID = 0
    /// Most recent job task, kept after cancel so the next job can await it.
    @ObservationIgnored private var lastJobTask: Task<Void, Never>?
    @ObservationIgnored private let makeJob: @Sendable () -> Qwen3LargeModelInstallJob
    @ObservationIgnored private let baseDirectory: URL
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let logger = Logger(subsystem: "com.type4me.models", category: "Qwen3Large")

    init(
        baseDirectory: URL = Qwen3LargeModel.defaultBaseDirectory,
        defaults: UserDefaults = .standard,
        makeJob: (@Sendable () -> Qwen3LargeModelInstallJob)? = nil
    ) {
        self.baseDirectory = baseDirectory
        self.defaults = defaults
        let fetcher = URLSessionModelFileFetcher()
        self.makeJob = makeJob ?? { Qwen3LargeModelInstallJob(baseDirectory: baseDirectory, fetcher: fetcher) }
        self.state = Qwen3LargeModel.isInstalled(baseDirectory: baseDirectory) ? .installed : .notInstalled
    }

    var isDownloading: Bool {
        if case .downloading = state { return true }
        return false
    }

    func refresh() {
        guard !isDownloading else { return }
        if Qwen3LargeModel.isInstalled(baseDirectory: baseDirectory) {
            state = .installed
        } else if case .failed = state {
            return
        } else {
            state = .notInstalled
        }
    }

    func startDownload() {
        guard !isDownloading else { return }
        let job = makeJob()
        downloadID += 1
        let id = downloadID
        state = .downloading(.init(completedBytes: 0, totalBytes: job.files.reduce(0) { $0 + $1.size },
                                   phase: .downloading(file: job.files.first?.name ?? "")))
        logger.info("Qwen3-ASR-1.7B download started by user")
        let report: @Sendable (Qwen3LargeModelInstallJob.Progress) -> Void = { progress in
            Task { @MainActor [weak self] in
                self?.applyProgress(progress, downloadID: id)
            }
        }
        // Jobs share the staging directory, so a retry waits for a cancelled
        // job to unwind before touching any file.
        let previous = lastJobTask
        task = Task { @MainActor [weak self, job] in
            let outcome: State
            do {
                await previous?.value
                try Task.checkCancellation()
                try await job.run(onProgress: report)
                outcome = .installed
            } catch is CancellationError {
                outcome = .notInstalled
            } catch {
                self?.logger.error("Qwen3-ASR-1.7B download failed: \(error.localizedDescription)")
                outcome = .failed(error as? Qwen3LargeModelError ?? .downloadFailed(
                    file: Qwen3LargeModel.directoryName, detail: error.localizedDescription
                ))
            }
            self?.finishDownload(outcome, downloadID: id)
        }
        lastJobTask = task
    }

    private func applyProgress(_ progress: Qwen3LargeModelInstallJob.Progress, downloadID id: Int) {
        guard id == downloadID, isDownloading else { return }
        state = .downloading(progress)
    }

    private func finishDownload(_ outcome: State, downloadID id: Int) {
        // A cancelled or superseded download must not overwrite newer state.
        guard id == downloadID else { return }
        state = outcome
        task = nil
    }

    /// Stops the download. Verified files stay staged so a retry resumes.
    func cancelDownload() {
        downloadID += 1
        task?.cancel()
        task = nil
        state = .notInstalled
    }

    /// Removes the installed and partial model and returns to the standard engine.
    func deleteModel() {
        cancelDownload()
        let fm = FileManager.default
        try? fm.removeItem(at: Qwen3LargeModel.installDirectory(baseDirectory: baseDirectory))
        try? fm.removeItem(at: Qwen3LargeModel.stagingDirectory(baseDirectory: baseDirectory))
        if LocalASREngine.selected(in: defaults) == .qwen3Large {
            LocalASREngine.setSelected(.standard, in: defaults)
        }
        state = .notInstalled
    }
}
