import AppKit
import CommonCrypto
import os

// MARK: - App Updater

@Observable @MainActor
final class AppUpdater {

    enum State: Equatable {
        case idle
        case downloading(progress: Double)
        case verifying
        case readyToInstall
        case installing
        case failed(UpdateFailure)
    }

    private(set) var state: State = .idle
    private(set) var downloadedVersion: String?

    /// Detected once at init
    let isLocalInstallation: Bool
    /// False for Dev and self-built apps, which are not ours to replace.
    let canInstallUpdates: Bool

    /// The user asked for this install, so its failure should not wait to be found.
    @ObservationIgnored var onInstallFailure: (() -> Void)?
    /// True while quitting would cut off something the user is doing.
    @ObservationIgnored var isBusy: () -> Bool = { false }
    @ObservationIgnored var quit: () -> Void = { NSApplication.shared.terminate(nil) }
    /// The update is ready and the app restarts as soon as it is no longer busy.
    private(set) var isWaitingForIdle = false

    static let releasesPage = URL(string: "https://github.com/joewongjc/type4me/releases")!

    private let policy: UpdatePolicy
    private let logger = Logger(subsystem: "com.type4me", category: "AppUpdater")
    private var downloadSession: URLSession?
    private var downloadTask: URLSessionDownloadTask?
    private var activeDownloadID: UUID?
    private var resumeData: Data?
    private var currentRelease: UpdateInfo?
    private var retryAttempt = 0
    private var lastDownloadProgress: Double = 0

    private static let maxAutomaticRetryAttempts = 3
    private static let minimumDownloadResourceTimeout: TimeInterval = 2 * 60 * 60
    private static let minimumAssumedBytesPerSecond: Double = 128 * 1024
    private nonisolated static let tooManyOpenFilesCode = 24

    // MARK: - Directories

    private var stagingDir: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent(AppDataLocation.runtimeDirectoryName, isDirectory: true)
            .appendingPathComponent("Updates", isDirectory: true)
    }

    // MARK: - Init

    /// `canInstallUpdates` is for tests, which do not run from a signed app.
    init(policy: UpdatePolicy = .official, canInstallUpdates: Bool? = nil) {
        self.policy = policy
        self.canInstallUpdates = canInstallUpdates ?? policy.runningAppQualifies()
        let resourcesURL = Bundle.main.resourceURL
        isLocalInstallation = FileManager.default.fileExists(
            atPath: resourcesURL?.appendingPathComponent("qwen3-asr-server-dist").path ?? ""
        )
    }

    // MARK: - Public API

    func downloadUpdate(release: UpdateInfo) {
        switch state {
        case .idle, .failed: break
        default: return
        }

        guard canInstallUpdates else { return }

        currentRelease = release
        downloadedVersion = release.version
        retryAttempt = 0
        lastDownloadProgress = 0
        resumeData = nil
        let url = release.downloadURL(isLocalInstallation: isLocalInstallation)
        let size = release.dmgSize(isLocalInstallation: isLocalInstallation)
        guard release.dmgSHA256(isLocalInstallation: isLocalInstallation)?.isEmpty == false,
              size.map(UpdateInfo.plausibleSizes.contains) ?? true,
              policy.allowsDownload(from: url)
        else {
            state = .failed(.invalidRelease)
            return
        }
        guard Self.canReplaceApp(at: installTargetURL()) else {
            state = .failed(.noPermission)
            return
        }
        // The image and the copy made from it exist side by side.
        let needed = 2 * (size ?? 0) + Self.spareDiskSpace
        guard Self.hasRoom(for: needed, at: FileManager.default.homeDirectoryForCurrentUser) else {
            state = .failed(.diskFull(needed: needed))
            return
        }

        // Ensure staging directory
        try? FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        startDownload(url: url, release: release, resetProgress: true)
    }

    func cancelDownload() {
        let cancelledDownloadID = activeDownloadID
        let cancelledVersion = currentRelease?.version
        let task = downloadTask
        let session = downloadSession
        downloadTask = nil
        downloadSession = nil
        activeDownloadID = nil
        state = .idle

        guard let task else {
            session?.invalidateAndCancel()
            return
        }

        task.cancel(byProducingResumeData: { [weak self] data in
            Task { @MainActor [weak self] in
                guard let self,
                      self.activeDownloadID == nil,
                      self.currentRelease?.version == cancelledVersion,
                      cancelledDownloadID != nil
                else { return }
                self.resumeData = data
            }
        })
        session?.finishTasksAndInvalidate()
    }

    func canRetry(latest: UpdateInfo?) -> Bool { (latest ?? currentRelease) != nil }

    /// Prefers `latest`, because what was wrong may have been corrected since.
    func retryDownload(latest: UpdateInfo?) {
        guard let release = latest ?? currentRelease else {
            NSWorkspace.shared.open(Self.releasesPage)
            return
        }
        // Part of another download.
        if release != currentRelease { resumeData = nil }
        state = .idle
        retryAttempt = 0
        if resumeData != nil {
            startDownload(url: release.downloadURL(isLocalInstallation: isLocalInstallation), release: release, resetProgress: false)
        } else {
            downloadUpdate(release: release)
        }
    }

    func installAndRestart() {
        guard case .readyToInstall = state else { return }
        guard let version = downloadedVersion else { return }

        state = .installing
        let dmgPath = dmgPath(for: version, isLocal: isLocalInstallation)

        guard FileManager.default.fileExists(atPath: dmgPath.path) else {
            state = .failed(.fileMissing)
            return
        }

        let targetAppURL = installTargetURL()
        guard Self.canReplaceApp(at: targetAppURL) else {
            state = .failed(.noPermission)
            return
        }
        let dmgSize = (try? dmgPath.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let needed = Int64(dmgSize) + Self.spareDiskSpace
        guard Self.hasRoom(for: needed, at: targetAppURL.deletingLastPathComponent()) else {
            state = .failed(.diskFull(needed: needed))
            return
        }

        let process = UpdateInstallScript.makeProcess(.init(
            appPID: ProcessInfo.processInfo.processIdentifier,
            appName: ProcessInfo.processInfo.processName,
            appPath: targetAppURL.path,
            runningPath: Bundle.main.bundlePath,
            dmgPath: dmgPath.path,
            version: version,
            stateDirectory: stagingDir.path,
            isLocal: isLocalInstallation,
            policy: policy
        ))
        process.qualityOfService = .userInitiated

        do {
            try process.run()
            logger.info("Updater script launched, PID=\(process.processIdentifier)")
        } catch {
            logger.error("Updater script did not start: \(error)")
            state = .failed(.install(.unexpected))
            return
        }

        followInstaller(pid: process.processIdentifier) { process.isRunning }
    }

    /// The app keeps running until the new version has been copied and checked,
    /// then quits once the user is not in the middle of something. If the installer
    /// ends while this app is still alive, nothing was installed.
    private func followInstaller(pid: Int32, isRunning: @escaping @MainActor () -> Bool) {
        state = .installing
        Task { @MainActor [weak self] in
            var idleSince: ContinuousClock.Instant?
            while isRunning() {
                guard let self else { return }
                if self.readState("ready") == "\(pid)" {
                    if self.isBusy() {
                        idleSince = nil
                        self.isWaitingForIdle = true
                    } else if let since = idleSince {
                        if since.duration(to: .now) >= .seconds(1) {
                            idleSince = nil
                            self.quit()
                        }
                    } else {
                        idleSince = .now
                    }
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
            guard let self else { return }
            self.isWaitingForIdle = false
            self.reportInstallFailure(self.readInstallResult() ?? .unexpected)
        }
    }

    private func reportInstallFailure(_ reason: UpdateFailure.InstallReason) {
        logger.error("Update was not installed: \(reason.rawValue, privacy: .public)")
        cleanupStaging()
        state = .failed(.install(reason))
        onInstallFailure?()
    }

    private func readInstallResult() -> UpdateFailure.InstallReason? {
        readState("result").map { .init(rawValue: $0) ?? .unexpected }
    }

    private func readState(_ name: String) -> String? {
        (try? String(contentsOf: stagingDir.appendingPathComponent(name), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Call at launch: finishes or reports the update that relaunched the app.
    func checkPostUpdateStatus() {
        if let pid = runningInstaller {
            if readState("awaiting-launch") == Self.currentVersion {
                // The installer still holds the previous version. Give a crash right
                // after launch the chance to happen before telling it to let go.
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(2))
                    self?.confirmLaunch()
                }
            } else {
                // Reopened by the user while the update is being installed.
                followInstaller(pid: pid) { [weak self] in self?.runningInstaller == pid }
            }
        } else if let reason = readInstallResult() {
            reportInstallFailure(reason)
        } else if FileManager.default.fileExists(atPath: stagingDir.path) {
            cleanupStaging()
        }
    }

    /// Call when the app is really quitting. Closing the new version within the
    /// first seconds does not undo the update, and the installer waits only a
    /// minute for an instance that hangs from here on.
    func appWillTerminate() {
        confirmLaunch()
        guard runningInstaller != nil else { return }
        let marker = "quitting.\(ProcessInfo.processInfo.processIdentifier)"
        try? Data().write(to: stagingDir.appendingPathComponent(marker))
    }

    /// Tells the installer that this version works.
    func confirmLaunch() {
        guard runningInstaller != nil, readState("awaiting-launch") == Self.currentVersion else { return }
        try? Data(Self.currentVersion.utf8)
            .write(to: stagingDir.appendingPathComponent("launched"), options: .atomic)
    }

    /// The installer's PID, unless the file is a leftover. The PID may belong to
    /// something else by now, so the program is checked too.
    private var runningInstaller: Int32? {
        guard let pid = readState("installer").flatMap({ Int32($0) }), pid > 0 else { return nil }
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        return String(cString: path) == "/bin/bash" ? pid : nil
    }

    nonisolated static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }

    func reset() {
        state = .idle
        downloadedVersion = nil
        currentRelease = nil
        resumeData = nil
        cleanupDownloadSession(cancel: true)
    }

    // MARK: - Download

    private func dmgPath(for version: String, isLocal: Bool) -> URL {
        let suffix = isLocal ? "local-apple-silicon" : "cloud"
        return stagingDir.appendingPathComponent("Type4Me-v\(version)-\(suffix).dmg")
    }

    private func startDownload(url: URL, release: UpdateInfo, resetProgress: Bool) {
        cleanupDownloadSession(cancel: true)
        let downloadID = UUID()
        activeDownloadID = downloadID
        if resetProgress {
            lastDownloadProgress = 0
        }
        state = .downloading(progress: lastDownloadProgress)

        let delegate = UpdateDownloadDelegate(
            expectedBytes: release.dmgSize(isLocalInstallation: isLocalInstallation),
            onProgress: { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard let self, self.activeDownloadID == downloadID else { return }
                    let clamped = min(max(fraction, 0), 1)
                    self.lastDownloadProgress = clamped
                    self.state = .downloading(progress: clamped)
                }
            },
            onComplete: { [weak self] fileURL, _, error in
                Task { @MainActor [weak self] in
                    guard let self, self.activeDownloadID == downloadID else { return }
                    self.activeDownloadID = nil
                    self.cleanupDownloadSession(cancel: false)

                    if let error {
                        self.handleDownloadError(error)
                        return
                    }
                    guard let fileURL else {
                        self.state = .failed(.download(URLError(.unknown) as NSError))
                        return
                    }
                    self.finalizeDownload(tempURL: fileURL, release: release)
                }
            }
        )

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = downloadResourceTimeout(for: release)
        config.waitsForConnectivity = true
        config.allowsExpensiveNetworkAccess = true
        config.allowsConstrainedNetworkAccess = true
        config.httpMaximumConnectionsPerHost = 2
        config.httpAdditionalHeaders = [
            "Accept": "application/octet-stream,*/*",
            "User-Agent": updaterUserAgent
        ]
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        self.downloadSession = session

        if let resumeData {
            self.resumeData = nil
            downloadTask = session.downloadTask(withResumeData: resumeData)
        } else {
            downloadTask = session.downloadTask(with: url)
        }
        downloadTask?.resume()
    }

    private func handleDownloadError(_ error: Error) {
        let nsError = error as NSError
        // Capture resume data for retry
        if let data = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
            resumeData = data
        }
        // Also check underlying error
        if resumeData == nil,
           let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
           let data = underlying.userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
            resumeData = data
        }

        if nsError.code == NSURLErrorCancelled { return } // User cancelled
        if shouldAutomaticallyRetry(nsError),
           retryAttempt < Self.maxAutomaticRetryAttempts,
           let retryVersion = currentRelease?.version {
            retryAttempt += 1
            let scheduledRetryAttempt = retryAttempt
            let delay = retryDelay(for: retryAttempt)
            logger.warning("Update download failed with code \(nsError.code); retrying attempt \(self.retryAttempt) after \(delay, privacy: .public)s")
            state = .downloading(progress: lastDownloadProgress)

            Task { @MainActor [weak self] in
                let nanoseconds = UInt64(delay * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanoseconds)
                guard let self, let release = self.currentRelease else { return }
                guard case .downloading = self.state else { return }
                guard self.retryAttempt == scheduledRetryAttempt,
                      release.version == retryVersion
                else { return }
                self.startDownload(
                    url: release.downloadURL(isLocalInstallation: self.isLocalInstallation),
                    release: release,
                    resetProgress: false
                )
            }
            return
        }

        state = .failed(resumeData != nil ? .downloadInterrupted : .download(nsError))
    }

    private func finalizeDownload(tempURL: URL, release: UpdateInfo) {
        let destination = dmgPath(for: release.version, isLocal: isLocalInstallation)

        // Move downloaded file to staging
        try? FileManager.default.removeItem(at: destination)
        do {
            try FileManager.default.moveItem(at: tempURL, to: destination)
        } catch {
            state = .failed(.cannotSave(error.localizedDescription))
            return
        }

        // Catches a damaged download. Who made it is checked by the installer.
        state = .verifying
        let expectedHash = release.dmgSHA256(isLocalInstallation: isLocalInstallation)
        guard let expectedHash, sha256(fileAt: destination) == expectedHash.lowercased() else {
            try? FileManager.default.removeItem(at: destination)
            state = .failed(.checksumMismatch)
            return
        }

        resumeData = nil
        retryAttempt = 0
        state = .readyToInstall
    }

    private var updaterUserAgent: String {
        "Type4Me-Updater/\(Self.currentVersion)"
    }

    private func downloadResourceTimeout(for release: UpdateInfo) -> TimeInterval {
        guard let size = release.dmgSize(isLocalInstallation: isLocalInstallation), size > 0 else {
            return Self.minimumDownloadResourceTimeout
        }
        let estimated = Double(size) / Self.minimumAssumedBytesPerSecond
        return max(Self.minimumDownloadResourceTimeout, estimated)
    }

    private func retryDelay(for attempt: Int) -> TimeInterval {
        min(pow(2, Double(attempt - 1)), 8)
    }

    private func shouldAutomaticallyRetry(_ error: NSError) -> Bool {
        if error.domain == NSURLErrorDomain {
            switch error.code {
            case NSURLErrorTimedOut,
                 NSURLErrorCannotFindHost,
                 NSURLErrorCannotConnectToHost,
                 NSURLErrorDNSLookupFailed,
                 NSURLErrorNetworkConnectionLost,
                 NSURLErrorNotConnectedToInternet,
                 NSURLErrorDataNotAllowed,
                 NSURLErrorCannotLoadFromNetwork:
                return true
            default:
                break
            }
        }

        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return shouldAutomaticallyRetry(underlying)
        }
        return false
    }

    nonisolated static func downloadFailureMessage(for error: NSError, fallback: String) -> String {
        if isTooManyOpenFiles(error) {
            return L(
                "系统打开文件过多，请完全退出 Type4Me 后重新打开再试；如果仍失败，请手动下载 DMG 安装",
                "Too many files are open. Quit and reopen Type4Me, then try again; if it still fails, install the DMG manually"
            )
        }

        if error.domain == NSURLErrorDomain {
            switch error.code {
            case NSURLErrorTimedOut:
                return L("下载超时，请重试", "Download timed out, please retry")
            case NSURLErrorCannotFindHost,
                 NSURLErrorCannotConnectToHost,
                 NSURLErrorDNSLookupFailed:
                return L("无法连接下载服务器，请稍后重试", "Could not connect to the download server, please retry later")
            case NSURLErrorNetworkConnectionLost:
                return L("网络中断，请重试", "Network connection was lost, please retry")
            case NSURLErrorNotConnectedToInternet,
                 NSURLErrorDataNotAllowed,
                 NSURLErrorCannotLoadFromNetwork:
                return L("网络不可用，请检查连接后重试", "Network is unavailable, please check the connection and retry")
            default:
                break
            }
        }

        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return Self.downloadFailureMessage(for: underlying, fallback: fallback)
        }
        return L("下载失败: \(fallback)", "Download failed: \(fallback)")
    }

    private nonisolated static func isTooManyOpenFiles(_ error: NSError) -> Bool {
        if error.domain == NSPOSIXErrorDomain && error.code == tooManyOpenFilesCode {
            return true
        }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isTooManyOpenFiles(underlying)
        }
        return false
    }

    private func cleanupDownloadSession(cancel: Bool) {
        if cancel {
            downloadTask?.cancel()
            downloadSession?.invalidateAndCancel()
        } else {
            downloadSession?.finishTasksAndInvalidate()
        }
        downloadTask = nil
        downloadSession = nil
        activeDownloadID = nil
    }

    private func installTargetURL() -> URL {
        let currentURL = Bundle.main.bundleURL.standardizedFileURL.resolvingSymlinksInPath()
        let path = currentURL.path
        if currentURL.lastPathComponent == "Type4Me-backup.app"
            || path.contains("/Type4Me/Updates/")
            || path.contains("/.Type4Me-update.")
            || path.contains("/AppTranslocation/")
            || path.hasPrefix("/Volumes/") {
            return URL(fileURLWithPath: policy.fallbackInstallPath)
        }
        return currentURL
    }

    /// Moving a bundle aside also needs write access to the bundle itself, which
    /// is missing when another administrator installed it.
    static func canReplaceApp(at url: URL) -> Bool {
        let fm = FileManager.default
        guard fm.isWritableFile(atPath: url.deletingLastPathComponent().path) else { return false }
        return !fm.fileExists(atPath: url.path) || fm.isWritableFile(atPath: url.path)
    }

    private static let spareDiskSpace: Int64 = 200_000_000

    static func hasRoom(for bytes: Int64, at url: URL) -> Bool {
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return true }
        // The first one counts space macOS can free, but is 0 on some volumes.
        let available = max(values.volumeAvailableCapacityForImportantUsage ?? 0,
                            Int64(values.volumeAvailableCapacity ?? 0))
        return available >= bytes
    }

    // MARK: - SHA256

    private func sha256(fileAt url: URL) -> String? {
        guard let stream = InputStream(url: url) else { return nil }
        stream.open()
        defer { stream.close() }

        var context = CC_SHA256_CTX()
        CC_SHA256_Init(&context)

        let bufferSize = 64 * 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }

        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read > 0 {
                CC_SHA256_Update(&context, buffer, CC_LONG(read))
            }
        }

        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        CC_SHA256_Final(&digest, &context)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Cleanup

    /// Keeps the log, which is small and the only trace of what went wrong.
    private func cleanupStaging() {
        let fm = FileManager.default
        for file in (try? fm.contentsOfDirectory(at: stagingDir, includingPropertiesForKeys: nil)) ?? []
        where file.lastPathComponent != "update.log" {
            try? fm.removeItem(at: file)
        }
    }
}

// MARK: - Download Delegate

private final class UpdateDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let expectedBytes: Int64?
    let onProgress: @Sendable (Double) -> Void
    let onComplete: @Sendable (URL?, URLResponse?, Error?) -> Void
    private var completedURL: URL?

    init(
        expectedBytes: Int64?,
        onProgress: @escaping @Sendable (Double) -> Void,
        onComplete: @escaping @Sendable (URL?, URLResponse?, Error?) -> Void
    ) {
        self.expectedBytes = expectedBytes
        self.onProgress = onProgress
        self.onComplete = onComplete
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let expected = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : (expectedBytes ?? 0)
        guard expected > 0 else { return }
        let fraction = Double(totalBytesWritten) / Double(expected)
        onProgress(fraction)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".dmg")
        try? FileManager.default.copyItem(at: location, to: temp)
        completedURL = temp
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        if let error {
            onComplete(nil, nil, error)
        } else {
            onComplete(completedURL, task.response, nil)
        }
    }
}
