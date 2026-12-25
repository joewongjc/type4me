import CryptoKit
import XCTest
@testable import Type4Me

/// Serves fake model files from memory, optionally per source host.
private final class FakeFetcher: ModelFileFetching, @unchecked Sendable {
    private let lock = NSLock()
    private var contents: [String: Data] = [:]  // url string -> body
    private var failures: [String: Error] = [:]
    private(set) var requested: [String] = []
    var blockForever = false

    func serve(_ url: URL, _ data: Data) { lock.withLock { contents[url.absoluteString] = data } }
    func fail(_ url: URL, _ error: Error) { lock.withLock { failures[url.absoluteString] = error } }
    var requestCount: Int { lock.withLock { requested.count } }

    func fetch(_ url: URL, progress: @escaping @Sendable (Int64) -> Void) async throws -> URL {
        lock.withLock { requested.append(url.absoluteString) }
        if blockForever {
            while true {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        if let error = lock.withLock({ failures[url.absoluteString] }) { throw error }
        guard let data = lock.withLock({ contents[url.absoluteString] }) else {
            throw URLError(.fileDoesNotExist)
        }
        progress(Int64(data.count / 2))
        progress(Int64(data.count))
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("qwen3-fake-\(UUID().uuidString)")
        try data.write(to: temp)
        return temp
    }
}

/// Fetch that ignores cancellation until `finish()`, like a URLSession
/// download completing just as the user cancels.
private final class GatedFetcher: ModelFileFetching, @unchecked Sendable {
    private let lock = NSLock()
    private let bodies: [String: Data]
    private let primary: String
    private var fetching = false
    private var gate: CheckedContinuation<Void, Never>?

    init(bodies: [String: Data], primary: String) {
        self.bodies = bodies
        self.primary = primary
    }

    var isFetching: Bool { lock.withLock { fetching } }

    func finish() {
        let gate = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            defer { self.gate = nil }
            return self.gate
        }
        gate?.resume()
    }

    func fetch(_ url: URL, progress: @escaping @Sendable (Int64) -> Void) async throws -> URL {
        await withCheckedContinuation { continuation in
            lock.withLock {
                fetching = true
                gate = continuation
            }
        }
        let name = url.lastPathComponent
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("qwen3-gated-\(UUID().uuidString)")
        try bodies[name, default: Data()].write(to: temp)
        return temp
    }
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Qwen3LargeModelInstallJob.Progress] = []
    func append(_ p: Qwen3LargeModelInstallJob.Progress) { lock.withLock { values.append(p) } }
    var all: [Qwen3LargeModelInstallJob.Progress] { lock.withLock { values } }
}

final class Qwen3LargeModelTests: XCTestCase {

    private var baseDir: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var previousLanguage: String?

    override func setUp() {
        super.setUp()
        baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Qwen3LargeModelTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        suiteName = "Qwen3LargeModelTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        previousLanguage = UserDefaults.standard.string(forKey: "tf_language")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: baseDir)
        defaults.removePersistentDomain(forName: suiteName)
        if let previousLanguage {
            UserDefaults.standard.set(previousLanguage, forKey: "tf_language")
        } else {
            UserDefaults.standard.removeObject(forKey: "tf_language")
        }
        super.tearDown()
    }

    // MARK: Fixtures

    private func fileSpec(_ name: String, _ data: Data) -> Qwen3LargeModelFile {
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return Qwen3LargeModelFile(name: name, size: Int64(data.count), sha256: digest)
    }

    private let primary = "https://primary.example/"
    private let mirror = "https://mirror.example/"

    private func sources(_ file: Qwen3LargeModelFile) -> [URL] {
        [URL(string: primary + file.name)!, URL(string: mirror + file.name)!]
    }

    private func makeFixture() -> ([Qwen3LargeModelFile], [String: Data]) {
        let bodies: [String: Data] = [
            "config.json": Data(#"{"model_type":"qwen3_asr"}"#.utf8),
            "vocab.json": Data(repeating: 7, count: 4096),
            "model-00001-of-00002.safetensors": Data((0..<20_000).map { UInt8($0 % 251) }),
        ]
        let files = bodies.keys.sorted().map { fileSpec($0, bodies[$0]!) }
        return (files, bodies)
    }

    private func makeJob(
        files: [Qwen3LargeModelFile],
        fetcher: any ModelFileFetching,
        freeSpace: Int64? = nil
    ) -> Qwen3LargeModelInstallJob {
        let primary = self.primary, mirror = self.mirror
        return Qwen3LargeModelInstallJob(
            baseDirectory: baseDir,
            files: files,
            sources: { [URL(string: primary + $0.name)!, URL(string: mirror + $0.name)!] },
            fetcher: fetcher,
            freeDiskSpace: { _ in freeSpace },
            diskSpaceMargin: 0
        )
    }

    // MARK: Manifest

    func testManifestPinsOfficialUnquantizedCheckpoint() {
        let names = Set(Qwen3LargeModel.files.map(\.name))
        // Files mlx-qwen3-asr reads: config, every *.safetensors shard, and the BPE tokenizer.
        for required in ["config.json", "vocab.json", "merges.txt", "tokenizer_config.json",
                         "model-00001-of-00002.safetensors", "model-00002-of-00002.safetensors"] {
            XCTAssertTrue(names.contains(required), required)
        }
        XCTAssertEqual(Qwen3LargeModel.files.count, names.count, "no duplicate entries")
        XCTAssertFalse(names.contains("quantization_config.json"))
        for file in Qwen3LargeModel.files {
            XCTAssertEqual(file.sha256.count, 64, file.name)
            XCTAssertTrue(file.sha256.allSatisfy { $0.isHexDigit && !$0.isUppercase }, file.name)
            XCTAssertGreaterThan(file.size, 0)
        }
        XCTAssertEqual(Qwen3LargeModel.totalBytes, 4_703_055_333)
        XCTAssertEqual(Qwen3LargeModel.repository, "Qwen/Qwen3-ASR-1.7B")
    }

    func testSourcesAreOfficialRepositoriesAndHuggingFaceIsPinned() {
        let file = Qwen3LargeModel.files[0]
        let urls = Qwen3LargeModel.sourceURLs(for: file)
        XCTAssertEqual(urls.map { $0.host }, ["modelscope.cn", "huggingface.co"])
        XCTAssertTrue(urls.allSatisfy { $0.scheme == "https" })
        XCTAssertTrue(urls.allSatisfy { $0.path.contains("/Qwen/Qwen3-ASR-1.7B/") })
        XCTAssertTrue(urls[1].path.contains(Qwen3LargeModel.huggingFaceRevision))
        XCTAssertTrue(urls.allSatisfy { $0.lastPathComponent == file.name })
    }

    func testModelLivesInApplicationSupportModelsDirectory() {
        let dir = Qwen3LargeModel.installDirectory()
        XCTAssertEqual(dir.lastPathComponent, "Qwen3-ASR-1.7B")
        XCTAssertEqual(dir.deletingLastPathComponent().path, ModelManager.defaultModelsDir)
        XCTAssertTrue(dir.path.contains("/Library/Application Support/"))
        XCTAssertFalse(dir.path.contains(".app/"))
    }

    // MARK: Install

    func testInstallVerifiesEveryFileAndPublishesAtomically() async throws {
        let (files, bodies) = makeFixture()
        let fetcher = FakeFetcher()
        for file in files { fetcher.serve(sources(file)[0], bodies[file.name]!) }
        let log = ProgressLog()

        XCTAssertFalse(Qwen3LargeModel.isInstalled(baseDirectory: baseDir, files: files))
        let dir = try await makeJob(files: files, fetcher: fetcher).run { log.append($0) }

        XCTAssertEqual(dir, Qwen3LargeModel.installDirectory(baseDirectory: baseDir))
        XCTAssertTrue(Qwen3LargeModel.isInstalled(baseDirectory: baseDir, files: files))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: Qwen3LargeModel.stagingDirectory(baseDirectory: baseDir).path))
        for file in files {
            XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(file.name)), bodies[file.name])
        }
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasSuffix(".download") }
        XCTAssertTrue(leftovers.isEmpty)

        let completed = log.all.map(\.completedBytes)
        XCTAssertEqual(completed, completed.sorted(), "progress never goes backwards")
        XCTAssertEqual(log.all.last?.phase, .finishing)
        XCTAssertEqual(log.all.last?.fraction, 1)
        XCTAssertTrue(log.all.contains { if case .verifying = $0.phase { return true }; return false })
    }

    func testCorruptFileFromPrimaryFallsBackToMirror() async throws {
        let (files, bodies) = makeFixture()
        let fetcher = FakeFetcher()
        for file in files {
            var bad = bodies[file.name]!
            bad[bad.startIndex] ^= 0xFF  // same size, wrong digest
            fetcher.serve(sources(file)[0], bad)
            fetcher.serve(sources(file)[1], bodies[file.name]!)
        }
        try await makeJob(files: files, fetcher: fetcher).run { _ in }
        XCTAssertTrue(Qwen3LargeModel.isInstalled(baseDirectory: baseDir, files: files))
        XCTAssertEqual(fetcher.requestCount, files.count * 2)
    }

    func testNetworkFailureFallsBackToMirror() async throws {
        let (files, bodies) = makeFixture()
        let fetcher = FakeFetcher()
        for file in files {
            fetcher.fail(sources(file)[0], URLError(.cannotConnectToHost))
            fetcher.serve(sources(file)[1], bodies[file.name]!)
        }
        try await makeJob(files: files, fetcher: fetcher).run { _ in }
        XCTAssertTrue(Qwen3LargeModel.isInstalled(baseDirectory: baseDir, files: files))
    }

    func testVerificationFailureLeavesNoInstallAndRetryKeepsVerifiedFiles() async throws {
        let (files, bodies) = makeFixture()
        let fetcher = FakeFetcher()
        let broken = files[1]
        for file in files where file != broken {
            fetcher.serve(sources(file)[0], bodies[file.name]!)
        }
        var truncated = bodies[broken.name]!
        truncated.removeLast()
        fetcher.serve(sources(broken)[0], truncated)
        fetcher.serve(sources(broken)[1], truncated)

        do {
            try await makeJob(files: files, fetcher: fetcher).run { _ in }
            XCTFail("expected verification failure")
        } catch let error as Qwen3LargeModelError {
            XCTAssertEqual(error, .verificationFailed(file: broken.name))
        }
        XCTAssertFalse(Qwen3LargeModel.isInstalled(baseDirectory: baseDir, files: files))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: Qwen3LargeModel.installDirectory(baseDirectory: baseDir).path))
        let staging = Qwen3LargeModel.stagingDirectory(baseDirectory: baseDir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staging.appendingPathComponent(files[0].name).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.appendingPathComponent(broken.name).path))

        // Retry: verified files are not fetched again; the job resumes at the failed file.
        let retryFetcher = FakeFetcher()
        for file in files { retryFetcher.serve(sources(file)[0], bodies[file.name]!) }
        try await makeJob(files: files, fetcher: retryFetcher).run { _ in }
        XCTAssertTrue(Qwen3LargeModel.isInstalled(baseDirectory: baseDir, files: files))
        XCTAssertEqual(retryFetcher.requested, files.dropFirst().map { sources($0)[0].absoluteString })
        XCTAssertFalse(retryFetcher.requested.contains(sources(files[0])[0].absoluteString))
    }

    func testStagedFileFromEarlierAttemptIsRehashedAndReplacedWhenCorrupt() async throws {
        let (files, bodies) = makeFixture()
        let staging = Qwen3LargeModel.stagingDirectory(baseDirectory: baseDir)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        // Same size as expected, different bytes (e.g. disk corruption or an
        // interrupted earlier version of the install).
        let corrupt = files[1]
        var bad = bodies[corrupt.name]!
        bad[bad.startIndex] ^= 0xFF
        try bad.write(to: staging.appendingPathComponent(corrupt.name))
        // A good staged file is kept without refetching.
        try bodies[files[0].name]!.write(to: staging.appendingPathComponent(files[0].name))
        // A pending file left behind by a cancelled attempt is discarded.
        try Data("junk".utf8).write(to: staging.appendingPathComponent("vocab.json.OLD.download"))

        let fetcher = FakeFetcher()
        for file in files { fetcher.serve(sources(file)[0], bodies[file.name]!) }
        let dir = try await makeJob(files: files, fetcher: fetcher).run { _ in }

        XCTAssertTrue(Qwen3LargeModel.isInstalled(baseDirectory: baseDir, files: files))
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(corrupt.name)), bodies[corrupt.name])
        XCTAssertEqual(fetcher.requested, files.dropFirst().map { sources($0)[0].absoluteString })
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasSuffix(".download") }
        XCTAssertTrue(leftovers.isEmpty)
    }

    func testDownloadFailureOnAllSourcesReportsFile() async throws {
        let (files, _) = makeFixture()
        let fetcher = FakeFetcher()
        do {
            try await makeJob(files: files, fetcher: fetcher).run { _ in }
            XCTFail("expected failure")
        } catch let error as Qwen3LargeModelError {
            guard case .downloadFailed(let file, _) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(file, files[0].name)
        }
        XCTAssertFalse(Qwen3LargeModel.isInstalled(baseDirectory: baseDir, files: files))
    }

    func testInsufficientDiskSpaceFailsBeforeDownloading() async throws {
        let (files, _) = makeFixture()
        let fetcher = FakeFetcher()
        do {
            try await makeJob(files: files, fetcher: fetcher, freeSpace: 10).run { _ in }
            XCTFail("expected disk space error")
        } catch let error as Qwen3LargeModelError {
            guard case .insufficientDiskSpace = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(fetcher.requestCount, 0)
    }

    func testCancellationStopsDownloadWithoutInstalling() async throws {
        let (files, _) = makeFixture()
        let fetcher = FakeFetcher()
        fetcher.blockForever = true
        let job = makeJob(files: files, fetcher: fetcher)
        let task = Task { try await job.run { _ in } }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertFalse(Qwen3LargeModel.isInstalled(baseDirectory: baseDir, files: files))
    }

    func testIsInstalledRejectsMissingMarkerWrongSizeAndOtherRevision() async throws {
        let (files, bodies) = makeFixture()
        let fetcher = FakeFetcher()
        for file in files { fetcher.serve(sources(file)[0], bodies[file.name]!) }
        let dir = try await makeJob(files: files, fetcher: fetcher).run { _ in }
        XCTAssertTrue(Qwen3LargeModel.isInstalled(baseDirectory: baseDir, files: files))

        // A file truncated after install.
        let target = dir.appendingPathComponent(files[0].name)
        let original = try Data(contentsOf: target)
        try original.dropLast().write(to: target)
        XCTAssertFalse(Qwen3LargeModel.isInstalled(baseDirectory: baseDir, files: files))
        try original.write(to: target)
        XCTAssertTrue(Qwen3LargeModel.isInstalled(baseDirectory: baseDir, files: files))

        // A marker written for a different manifest (e.g. an older revision).
        let markerURL = dir.appendingPathComponent(Qwen3LargeModel.markerFileName)
        let other = Qwen3LargeModel.InstallMarker(version: 0, repository: "Qwen/Qwen3-ASR-1.7B",
                                                  revision: "old", files: files)
        try JSONEncoder().encode(other).write(to: markerURL)
        XCTAssertFalse(Qwen3LargeModel.isInstalled(baseDirectory: baseDir, files: files))

        try FileManager.default.removeItem(at: markerURL)
        XCTAssertFalse(Qwen3LargeModel.isInstalled(baseDirectory: baseDir, files: files))
    }

    func testSHA256MatchesCryptoKit() throws {
        let url = baseDir.appendingPathComponent("blob")
        let data = Data((0..<100_000).map { UInt8($0 % 256) })
        try data.write(to: url)
        let expected = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(try Qwen3LargeModel.sha256Hex(of: url), expected)
    }

    // MARK: Engine selection

    func testEngineDefaultsToStandardAndPersistsLocally() {
        XCTAssertEqual(LocalASREngine.selected(in: defaults), .standard)
        LocalASREngine.setSelected(.qwen3Large, in: defaults)
        XCTAssertEqual(LocalASREngine.selected(in: defaults), .qwen3Large)
        defaults.set("bogus", forKey: LocalASREngine.defaultsKey)
        XCTAssertEqual(LocalASREngine.selected(in: defaults), .standard)
        XCTAssertTrue(SyncedPreferences.localOnly.contains(LocalASREngine.defaultsKey))
        XCTAssertFalse(SyncedPreferences.synced.contains(LocalASREngine.defaultsKey))
    }

    func testEffectiveEngineRequiresSelectionSupportAndCompleteInstall() {
        XCTAssertEqual(LocalASREngine.effective(selected: .qwen3Large, isSupported: true, isInstalled: true), .qwen3Large)
        XCTAssertEqual(LocalASREngine.effective(selected: .qwen3Large, isSupported: true, isInstalled: false), .standard)
        XCTAssertEqual(LocalASREngine.effective(selected: .qwen3Large, isSupported: false, isInstalled: true), .standard)
        XCTAssertEqual(LocalASREngine.effective(selected: .standard, isSupported: true, isInstalled: true), .standard)
    }

    // MARK: Installer state

    @MainActor
    func testInstallerDownloadsOnlyWhenAskedAndReachesInstalled() async throws {
        let (files, bodies) = makeFixture()
        let fetcher = FakeFetcher()
        for file in files { fetcher.serve(sources(file)[0], bodies[file.name]!) }
        let job = makeJob(files: files, fetcher: fetcher)
        let installer = Qwen3LargeModelInstaller(baseDirectory: baseDir, defaults: defaults, makeJob: { job })

        XCTAssertEqual(installer.state, .notInstalled)
        installer.refresh()
        XCTAssertEqual(fetcher.requestCount, 0, "no automatic download")

        installer.startDownload()
        XCTAssertTrue(installer.isDownloading)
        try await waitUntil { !installer.isDownloading }
        // The installer's manifest-default `isInstalled` uses the real file list,
        // so check the fixture install directly.
        XCTAssertTrue(Qwen3LargeModel.isInstalled(baseDirectory: baseDir, files: files))
        XCTAssertEqual(installer.state, .installed)
    }

    @MainActor
    func testInstallerReportsFailureThenRetrySucceeds() async throws {
        let (files, bodies) = makeFixture()
        let failing = FakeFetcher()
        let working = FakeFetcher()
        for file in files { working.serve(sources(file)[0], bodies[file.name]!) }
        var useWorking = false
        let failingJob = makeJob(files: files, fetcher: failing)
        let workingJob = makeJob(files: files, fetcher: working)
        let installer = Qwen3LargeModelInstaller(baseDirectory: baseDir, defaults: defaults,
                                                 makeJob: { useWorking ? workingJob : failingJob })
        installer.startDownload()
        try await waitUntil { !installer.isDownloading }
        guard case .failed(let error) = installer.state,
              case .downloadFailed = error else { return XCTFail("\(installer.state)") }

        useWorking = true
        installer.startDownload()
        try await waitUntil { !installer.isDownloading }
        XCTAssertEqual(installer.state, .installed)
    }

    @MainActor
    func testInstallerCancelReturnsToNotInstalledAndIgnoresLateCompletion() async throws {
        let (files, _) = makeFixture()
        let fetcher = FakeFetcher()
        fetcher.blockForever = true
        let job = makeJob(files: files, fetcher: fetcher)
        let installer = Qwen3LargeModelInstaller(baseDirectory: baseDir, defaults: defaults, makeJob: { job })
        installer.startDownload()
        try await Task.sleep(for: .milliseconds(50))
        installer.cancelDownload()
        XCTAssertEqual(installer.state, .notInstalled)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(installer.state, .notInstalled)
        XCTAssertFalse(Qwen3LargeModel.isInstalled(baseDirectory: baseDir, files: files))
    }

    @MainActor
    func testRapidCancelThenRetryWaitsForCancelledJobAndInstalls() async throws {
        let (files, bodies) = makeFixture()
        let slow = GatedFetcher(bodies: bodies, primary: primary)
        let working = FakeFetcher()
        for file in files { working.serve(sources(file)[0], bodies[file.name]!) }
        var useWorking = false
        let slowJob = makeJob(files: files, fetcher: slow)
        let workingJob = makeJob(files: files, fetcher: working)
        let installer = Qwen3LargeModelInstaller(baseDirectory: baseDir, defaults: defaults,
                                                 makeJob: { useWorking ? workingJob : slowJob })

        installer.startDownload()
        try await waitUntil { slow.isFetching }
        installer.cancelDownload()
        useWorking = true
        installer.startDownload()  // immediately, while the old job is still unwinding
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(working.requestCount, 0, "the retry waits for the cancelled job")

        slow.finish()  // the cancelled fetch returns a file late
        try await waitUntil { !installer.isDownloading }
        XCTAssertEqual(installer.state, .installed)
        XCTAssertTrue(Qwen3LargeModel.isInstalled(baseDirectory: baseDir, files: files))
    }

    @MainActor
    func testDeleteRemovesFilesAndFallsBackToStandardEngine() async throws {
        let (files, bodies) = makeFixture()
        let fetcher = FakeFetcher()
        for file in files { fetcher.serve(sources(file)[0], bodies[file.name]!) }
        try await makeJob(files: files, fetcher: fetcher).run { _ in }
        try FileManager.default.createDirectory(
            at: Qwen3LargeModel.stagingDirectory(baseDirectory: baseDir), withIntermediateDirectories: true)
        LocalASREngine.setSelected(.qwen3Large, in: defaults)

        let installer = Qwen3LargeModelInstaller(baseDirectory: baseDir, defaults: defaults)
        installer.deleteModel()
        XCTAssertEqual(installer.state, .notInstalled)
        XCTAssertEqual(LocalASREngine.selected(in: defaults), .standard)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: Qwen3LargeModel.installDirectory(baseDirectory: baseDir).path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: Qwen3LargeModel.stagingDirectory(baseDirectory: baseDir).path))
    }

    // MARK: Bilingual copy

    func testSettingsCopyAndErrorsSwitchLanguageAtRenderTime() {
        UserDefaults.standard.set("zh", forKey: "tf_language")
        XCTAssertEqual(Qwen3LargeSettingsCopy.cardTitle, "Qwen3-ASR 1.7B 单模型")
        XCTAssertEqual(Qwen3LargeSettingsCopy.useToggleTitle, "使用 1.7B 单模型")
        XCTAssertEqual(Qwen3LargeSettingsCopy.downloadButton(sizeGB: "4.7"), "下载 4.7 GB")
        XCTAssertEqual(Qwen3LargeSettingsCopy.retryButton, "重试")
        XCTAssertEqual(Qwen3LargeSettingsCopy.confirmDeleteButton, "确认删除")
        XCTAssertEqual(Qwen3LargeModelError.verificationFailed(file: "vocab.json").errorDescription,
                       "文件校验失败：vocab.json，请重试")
        XCTAssertEqual(Qwen3LargeASRError.modelNotInstalled.errorDescription,
                       "Qwen3-ASR 1.7B 模型未安装，请在设置中下载")
        let zhStrings = allCopy()

        UserDefaults.standard.set("en", forKey: "tf_language")
        XCTAssertEqual(Qwen3LargeSettingsCopy.cardTitle, "Qwen3-ASR 1.7B Single Model")
        XCTAssertEqual(Qwen3LargeSettingsCopy.useToggleTitle, "Use 1.7B single model")
        XCTAssertEqual(Qwen3LargeSettingsCopy.downloadButton(sizeGB: "4.7"), "Download 4.7 GB")
        XCTAssertEqual(Qwen3LargeSettingsCopy.retryButton, "Retry")
        XCTAssertEqual(Qwen3LargeSettingsCopy.confirmDeleteButton, "Confirm Delete")
        XCTAssertEqual(Qwen3LargeModelError.verificationFailed(file: "vocab.json").errorDescription,
                       "Verification failed for vocab.json. Please retry.")
        XCTAssertEqual(Qwen3LargeASRError.modelNotInstalled.errorDescription,
                       "Qwen3-ASR 1.7B is not installed. Download it in Settings.")
        let enStrings = allCopy()

        for (zh, en) in zip(zhStrings, enStrings) {
            XCTAssertNotEqual(zh, en, "every user-facing string must have both languages")
            XCTAssertFalse(en.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }, en)
        }
        XCTAssertEqual(Qwen3LargeSettingsCopy.gigabytes(Qwen3LargeModel.totalBytes), "4.7")
    }

    private func allCopy() -> [String] {
        [
            Qwen3LargeSettingsCopy.cardTitle,
            Qwen3LargeSettingsCopy.useToggleTitle,
            Qwen3LargeSettingsCopy.useToggleSubtitle,
            Qwen3LargeSettingsCopy.downloadTitle,
            Qwen3LargeSettingsCopy.downloadSubtitle(sizeGB: "4.7"),
            Qwen3LargeSettingsCopy.downloadButton(sizeGB: "4.7"),
            Qwen3LargeSettingsCopy.retryButton,
            Qwen3LargeSettingsCopy.cancelButton,
            Qwen3LargeSettingsCopy.downloadingTitle,
            Qwen3LargeSettingsCopy.verifyingLabel,
            Qwen3LargeSettingsCopy.finishingLabel,
            Qwen3LargeSettingsCopy.failedFallback,
            Qwen3LargeSettingsCopy.progressDetail(doneGB: "1.0", totalGB: "4.7"),
            Qwen3LargeSettingsCopy.modelFilesTitle,
            Qwen3LargeSettingsCopy.modelFilesSubtitle(sizeGB: "4.7"),
            Qwen3LargeSettingsCopy.deleteButton,
            Qwen3LargeSettingsCopy.confirmDeleteButton,
            Qwen3LargeSettingsCopy.standardEnginesInactive,
            Qwen3LargeModelError.insufficientDiskSpace(requiredGB: "5.2", freeGB: "1.0").errorDescription!,
            Qwen3LargeModelError.verificationFailed(file: "x").errorDescription!,
            Qwen3LargeModelError.downloadFailed(file: "x", detail: "y").errorDescription!,
            Qwen3LargeASRError.modelNotInstalled.errorDescription!,
            Qwen3LargeASRError.serverUnavailable.errorDescription!,
            Qwen3LargeASRError.wrongModelLoaded.errorDescription!,
        ]
    }

    // MARK: Helpers

    @MainActor
    private func waitUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline { return XCTFail("condition not met in time") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
