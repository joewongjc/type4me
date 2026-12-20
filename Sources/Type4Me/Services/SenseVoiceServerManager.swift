import Foundation
import os

/// Manages the local Qwen3-ASR Python server process.
/// SenseVoice streaming is now handled natively via sherpa-onnx (SenseVoiceASRClient).
actor SenseVoiceServerManager {
    static let shared = SenseVoiceServerManager()

    /// Synchronous kill of all server processes. Safe to call from applicationWillTerminate.
    /// Reads PIDs from disk file, only kills processes we spawned.
    nonisolated static func killAllServerProcesses() {
        if let content = try? String(contentsOf: pidFileURL, encoding: .utf8) {
            for line in content.split(separator: "\n") {
                if let pid = Int32(line.trimmingCharacters(in: .whitespaces)), pid > 0 {
                    kill(pid, SIGTERM)
                }
            }
        }
        clearPidFile()
        currentQwen3Port = nil
    }

    /// Write effective hotwords (builtin + user) to hotwords.txt for Qwen3 server.
    nonisolated static func syncHotwordsFile() {
        let words = HotwordStorage.loadEffective()
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent(AppDataLocation.profileDirectoryName)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("hotwords.txt")
        let content = words.joined(separator: "\n")
        try? content.write(to: path, atomically: true, encoding: .utf8)
        DebugFileLogger.log("Synced \(words.count) hotwords to hotwords.txt")
    }

    /// Sync hotwords and restart Qwen3 server to pick up changes.
    nonisolated static func syncHotwordsAndRestart() {
        syncHotwordsFile()
        Task {
            let mgr = shared
            await mgr.restartForHotwordUpdate()
        }
    }

    /// Port of the running Qwen3-ASR server.
    private static let _portLock = OSAllocatedUnfairLock(initialState: Int?(nil))
    static var currentQwen3Port: Int? {
        get { _portLock.withLock { $0 } }
        set { _portLock.withLock { $0 = newValue } }
    }

    private let logger = Logger(subsystem: "com.type4me.sensevoice", category: "ServerManager")

    private var qwen3Process: Process?
    private(set) var qwen3Port: Int?
    /// Model directory the running server was launched with.
    private(set) var qwen3ModelPath: String?
    private var qwen3StdoutPipe: Pipe?
    private var qwen3StderrPipe: Pipe?
    private var qwen3CrashRestarts = 0
    private let maxCrashRestarts = 3
    private var qwen3Starting = false
    /// Bumped by `stop()` so an in-flight launch discards its process instead
    /// of publishing a port for a server the caller already abandoned.
    private var launchEpoch = 0
    /// Process started by the current launch, held until health succeeds.
    /// Not published as `qwen3Process` until the launch is committed.
    private var launchingProcess: Process?
    /// stop() calls waiting for a process to exit.
    private var stopsInFlight = 0
    /// Servers that ignored SIGTERM and SIGKILL within the wait. Held strongly
    /// so they stay tracked (PID file, retry) and nothing launches beside them.
    private var unexitedProcesses: [Process] = []
    private var gracefulStopTimeout: Duration = .seconds(3)
    private var forceStopTimeout: Duration = .seconds(2)

    /// A launch or stop is in progress; lifecycle changes wait for it.
    private var lifecycleBusy: Bool { qwen3Starting || stopsInFlight > 0 }
    private var hotwordRestartInFlight = false
    /// Set to true when we intentionally stop the process (prevents crash handler from firing).
    private var intentionalStop = false

    var isRunning: Bool { serverIsRunning }

    private var serverIsRunning: Bool {
        #if DEBUG
        if isTestInstance, qwen3Process == nil { return testServerRunning && qwen3Port != nil }
        #endif
        return (qwen3Process?.isRunning ?? false) && qwen3Port != nil
    }

    private var didCleanOrphans = false
    /// Successful launches by `start()`; lets tests prove a running server is reused.
    private(set) var launchCount = 0

    init() {}

    #if DEBUG
    /// Replaces process launch and settings for unit tests. A test instance
    /// never reads or writes the PID file, hotwords file, or the shared port.
    struct TestEnvironment: Sendable {
        struct Launched: @unchecked Sendable {
            var port: Int
            /// An isolated test subprocess standing in for the server, so the
            /// real stop/exit-wait path runs. nil simulates a process-less server.
            var process: Process? = nil
        }

        var engine: @Sendable () -> LocalASREngine
        var qwen3FinalEnabled: @Sendable () -> Bool
        var modelPath: @Sendable (LocalASREngine) -> String?
        var launch: @Sendable (String) async throws -> Launched
        /// Delivers stop signals; tests can swallow one to simulate a stuck process.
        var signal: @Sendable (pid_t, Int32) -> Void = { pid, sig in _ = kill(pid, sig) }
        /// Stand-in for `/health` so tests never talk to a real server.
        var health: (@Sendable (Int) async -> Health?)? = nil
        var gracefulStopTimeout: Duration = .seconds(3)
        var forceStopTimeout: Duration = .seconds(2)
    }

    private var testEnvironment: TestEnvironment?
    private var testServerRunning = false

    init(testEnvironment: TestEnvironment) {
        self.testEnvironment = testEnvironment
        self.gracefulStopTimeout = testEnvironment.gracefulStopTimeout
        self.forceStopTimeout = testEnvironment.forceStopTimeout
    }

    private var isTestInstance: Bool { testEnvironment != nil }

    /// Test hook: register the process a blocked launch is waiting on, so
    /// `stop()` can kill it before the launch reports a port.
    func noteLaunchingProcess(_ proc: Process) {
        launchingProcess = proc
    }
    #else
    private var isTestInstance: Bool { false }
    #endif

    private func currentEngine() -> LocalASREngine {
        #if DEBUG
        if let testEnvironment { return testEnvironment.engine() }
        #endif
        return LocalASREngine.effective
    }

    private func currentQwen3FinalEnabled() -> Bool {
        #if DEBUG
        if let testEnvironment { return testEnvironment.qwen3FinalEnabled() }
        #endif
        return UserDefaults.standard.object(forKey: "tf_qwen3FinalEnabled") as? Bool ?? true
    }

    var qwen3WSURL: URL? {
        guard let qwen3Port else { return nil }
        return URL(string: "ws://127.0.0.1:\(qwen3Port)/ws")
    }

    /// What `start()` should do for the current settings and server state.
    enum StartAction: Equatable {
        case none, reuse, launch, restart, stop
    }

    nonisolated static func startAction(
        needsServer: Bool,
        isRunning: Bool,
        runningModelPath: String?,
        desiredModelPath: String?,
        standardModelPath: String?
    ) -> StartAction {
        guard needsServer else {
            // Leaving the single-model engine with calibration off: release the 1.7B model.
            if isRunning, runningModelPath != nil, !samePath(runningModelPath, standardModelPath) {
                return .stop
            }
            return .none
        }
        guard isRunning else { return .launch }
        // Running with the other engine's model: relaunch so a session never
        // talks to a stale model.
        return samePath(runningModelPath, desiredModelPath) ? .reuse : .restart
    }

    /// Ensures the server matches the selected engine. Cheap when it already
    /// does, so it is safe to call before every recording. Orphans from an
    /// earlier app run are cleaned up once per manager lifetime.
    func start() async throws {
        if !didCleanOrphans {
            didCleanOrphans = true
            if !isTestInstance { killOrphanedServers() }
        }

        // A launch or stop in flight may be for a model that is no longer
        // selected; wait for it, then decide against the latest settings.
        try await waitForLifecycleIdle()

        let engine = currentEngine()
        let qwen3Enabled = currentQwen3FinalEnabled()
        // The single-model engine always needs the server; the standard
        // pipeline only when Qwen3 calibration is enabled.
        let needsServer = engine == .qwen3Large || qwen3Enabled
        let action = Self.startAction(
            needsServer: needsServer,
            isRunning: serverIsRunning,
            runningModelPath: qwen3ModelPath,
            desiredModelPath: desiredModelPath(for: engine),
            standardModelPath: desiredModelPath(for: .standard)
        )
        DebugFileLogger.log("start(): q3=\(qwen3Enabled) engine=\(engine.rawValue) action=\(action)")

        switch action {
        case .none, .reuse:
            return
        case .stop:
            if await !stop() { throw ServerError.previousServerStillRunning }
            return
        case .restart, .launch:
            break
        }

        // Marked busy before stopping, so concurrent start() calls wait for
        // the whole replacement instead of launching beside it.
        qwen3Starting = true
        let epoch = launchEpoch
        defer { qwen3Starting = false }
        if action == .restart, await !stopServerAndWait() {
            throw ServerError.previousServerStillRunning
        }
        try throwIfLaunchSuperseded(epoch)
        guard await reapUnexitedProcesses() else {
            throw ServerError.previousServerStillRunning
        }
        if !isTestInstance { Self.syncHotwordsFile() }
        do {
            try await launchQwen3Server(modelPath: desiredModelPath(for: engine), epoch: epoch)
            launchCount += 1
        } catch {
            logger.warning("Qwen3-ASR failed to start: \(error)")
            DebugFileLogger.log("Qwen3-ASR launch failed: \(error)")
            throw error
        }

        DebugFileLogger.log("start() done: q3Port=\(qwen3Port ?? -1)")
    }

    /// Brings the local server to the standard 0.6B model and returns its port.
    /// `start()` restarts or stops a server still holding the 1.7B weights;
    /// `/health` must then report a model path other than the installed 1.7B.
    func ensureStandardQwen3Endpoint() async throws -> Int {
        try await start()
        guard currentEngine() == .standard else {
            throw ServerError.wrongModelLoaded
        }
        guard let port = qwen3Port else {
            throw ServerError.serverNotRunning
        }
        guard let health = await fetchHealth(port: port) else {
            throw ServerError.serverNotHealthy
        }
        if Self.standardClientRejectsHealth(
            health, largeModelPath: desiredModelPath(for: .qwen3Large)
        ) {
            throw ServerError.wrongModelLoaded
        }
        return port
    }

    private func fetchHealth(port: Int) async -> Health? {
        #if DEBUG
        if let health = testEnvironment?.health {
            return await health(port)
        }
        #endif
        return await Self.health(port: port)
    }

    /// Launch the Qwen3-ASR server (final calibration + LLM).
    private func launchQwen3Server(
        modelPath requestedModelPath: String? = nil,
        epoch: Int? = nil
    ) async throws {
        let epoch = epoch ?? launchEpoch
        try throwIfLaunchSuperseded(epoch)
        #if DEBUG
        if let env = testEnvironment {
            guard let modelPath = requestedModelPath ?? desiredModelPath(for: currentEngine()) else {
                throw ServerError.modelNotFound
            }
            let launched = try await env.launch(modelPath)
            if launchSuperseded(epoch) {
                if let proc = launched.process {
                    launchingProcess = proc
                    await discardLaunchedProcess(proc)
                    launchingProcess = nil
                }
                throw ServerError.launchCancelled
            }
            if let proc = launched.process {
                qwen3Process = proc
                intentionalStop = false
                proc.terminationHandler = { [weak self] terminatedProc in
                    let status = terminatedProc.terminationStatus
                    let pid = terminatedProc.processIdentifier
                    Task { await self?.handleQwen3Termination(pid: pid, status: status) }
                }
            }
            qwen3Port = launched.port
            qwen3ModelPath = modelPath
            testServerRunning = true
            return
        }
        #endif
        let proc = Process()
        var args: [String] = []

        let modelPath = try configureQwen3Server(proc: proc, args: &args, modelPath: requestedModelPath)

        proc.arguments = args

        let pipe = Pipe()
        proc.standardOutput = pipe
        let errPipe = Pipe()
        proc.standardError = errPipe
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let msg = String(data: data, encoding: .utf8) else { return }
            for line in msg.split(separator: "\n") where !line.isEmpty {
                DebugFileLogger.log("qwen3-asr-server: \(line)")
            }
        }
        self.qwen3StdoutPipe = pipe
        self.qwen3StderrPipe = errPipe

        logger.info("Starting Qwen3-ASR server: \(proc.executableURL?.path ?? "?")")

        do {
            try proc.run()
        } catch {
            cleanupQwen3Process(proc, intentional: true)
            logger.error("Failed to start Qwen3-ASR server: \(error)")
            throw ServerError.launchFailed(error)
        }
        // Keep the process off the published fields until port discovery and
        // health succeed, so a concurrent stop() cannot observe a half-started
        // server. stop() supersedes this launch and waits for it to settle.
        self.launchingProcess = proc
        self.intentionalStop = false

        proc.terminationHandler = { [weak self] terminatedProc in
            let status = terminatedProc.terminationStatus
            let pid = terminatedProc.processIdentifier
            Task { await self?.handleQwen3Termination(pid: pid, status: status) }
        }

        let portResult = await readPortFromStdout(pipe: pipe, timeout: 120)
        if launchSuperseded(epoch) {
            await discardLaunchedProcess(proc)
            launchingProcess = nil
            throw ServerError.launchCancelled
        }
        guard let discoveredPort = portResult else {
            await discardLaunchedProcess(proc)
            launchingProcess = nil
            throw ServerError.portDiscoveryFailed
        }
        logger.info("Qwen3-ASR server discovered port \(discoveredPort)")

        // Health check for Qwen3
        let qwen3HealthURL = URL(string: "http://127.0.0.1:\(discoveredPort)/health")!
        var healthy = false
        for _ in 0..<30 {
            if launchSuperseded(epoch) { break }
            do {
                let (_, response) = try await URLSession.shared.data(from: qwen3HealthURL)
                if (response as? HTTPURLResponse)?.statusCode == 200 { healthy = true; break }
            } catch {}
            try? await Task.sleep(for: .seconds(1))
        }
        if launchSuperseded(epoch) {
            await discardLaunchedProcess(proc)
            launchingProcess = nil
            throw ServerError.launchCancelled
        }
        if !healthy {
            logger.error("Qwen3-ASR server started but health check failed after 30s")
            DebugFileLogger.log("Qwen3-ASR health check failed — server may be non-functional")
            await discardLaunchedProcess(proc)
            launchingProcess = nil
            throw ServerError.launchFailed(
                NSError(domain: "SenseVoiceServerManager", code: -1,
                        userInfo: [NSLocalizedDescriptionKey: L("服务启动后健康检查失败", "Health check failed after server start")])
            )
        }
        self.qwen3Process = proc
        self.qwen3ModelPath = modelPath
        self.qwen3Port = discoveredPort
        Self.currentQwen3Port = discoveredPort
        self.launchingProcess = nil
        logger.info("Qwen3-ASR server started on port \(discoveredPort)")
        savePidsToFile()
    }

    /// Start the Qwen3-ASR server independently.
    func startQwen3() async throws {
        try await waitForLifecycleIdle()
        guard qwen3Process == nil else { return }
        qwen3Starting = true
        let epoch = launchEpoch
        defer { qwen3Starting = false }
        guard await reapUnexitedProcesses() else { throw ServerError.previousServerStillRunning }
        try await launchQwen3Server(epoch: epoch)
    }

    /// Stop the Qwen3-ASR server independently (e.g. when user disables verification).
    @discardableResult
    func stopQwen3() async -> Bool {
        let exited = await stop()
        DebugFileLogger.log("Qwen3-ASR server stopped (user toggle, exited=\(exited))")
        return exited
    }

    /// Stop the server and wait (bounded) for the process to exit.
    /// Returns false when it is still alive after SIGTERM and SIGKILL.
    @discardableResult
    func stop() async -> Bool {
        stopsInFlight += 1
        defer { stopsInFlight -= 1 }
        // Supersede any in-flight launch, then kill a half-started process
        // immediately. Port discovery waits until server.py finishes loading
        // the model, and the health loop can sit on a dead socket; both only
        // notice the bumped epoch after they return. start()'s own restart
        // path calls stopServerAndWait() directly so it does not wait on the
        // qwen3Starting flag it set.
        launchEpoch += 1
        await abortLaunchingProcessIfNeeded()
        while qwen3Starting {
            // The launch may register its process after stop() begins.
            await abortLaunchingProcessIfNeeded()
            try? await Task.sleep(for: .milliseconds(25))
        }
        let exited = await stopServerAndWait()
        logger.info("Qwen3-ASR server stopped (exited=\(exited))")
        return exited
    }

    private func launchSuperseded(_ epoch: Int) -> Bool { epoch != launchEpoch }

    private func throwIfLaunchSuperseded(_ epoch: Int) throws {
        if launchSuperseded(epoch) { throw ServerError.launchCancelled }
    }

    // MARK: - Process Exit

    private func waitForLifecycleIdle() async throws {
        while lifecycleBusy {
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    /// SIGTERM a launch that has not published a port yet, escalating through
    /// `terminateAndWait`. Closing the process unblocks stdout reads and health
    /// checks so the launch can observe the superseded epoch.
    private func abortLaunchingProcessIfNeeded() async {
        guard let proc = launchingProcess else { return }
        // Mark the exit intentional before the signal, otherwise the
        // termination handler treats the kill as a crash and auto-restarts.
        intentionalStop = true
        _ = await terminateAndWait(proc)
    }

    /// Clears tracking for the current server, then waits for it to exit.
    private func stopServerAndWait() async -> Bool {
        let proc = qwen3Process ?? launchingProcess
        cleanupQwen3Process(intentional: true)
        launchingProcess = nil
        guard let proc else { return true }
        return await terminateAndWait(proc)
    }

    /// A launch that failed after the process started must also be gone
    /// before anything else launches.
    private func discardLaunchedProcess(_ proc: Process) async {
        cleanupQwen3Process(proc, intentional: true)
        _ = await terminateAndWait(proc)
    }

    /// SIGTERM, bounded wait, SIGKILL, bounded wait. `proc` is held strongly
    /// for the whole wait; a process that survives is kept in
    /// `unexitedProcesses` so launches refuse to run beside it.
    private func terminateAndWait(_ proc: Process) async -> Bool {
        guard proc.isRunning else { return true }
        let pid = proc.processIdentifier
        sendSignal(pid, SIGTERM)
        if await Self.waitForExit(proc, timeout: gracefulStopTimeout) { return true }
        DebugFileLogger.log("Qwen3 server pid=\(pid) ignored SIGTERM, sending SIGKILL")
        if proc.isRunning { sendSignal(pid, SIGKILL) }
        if await Self.waitForExit(proc, timeout: forceStopTimeout) { return true }
        DebugFileLogger.log("Qwen3 server pid=\(pid) still alive after SIGKILL; refusing to launch another")
        if !unexitedProcesses.contains(where: { $0 === proc }) {
            unexitedProcesses.append(proc)
        }
        if !isTestInstance { savePidsToFile() }
        return false
    }

    /// Retries servers that did not exit earlier; false while any is alive.
    private func reapUnexitedProcesses() async -> Bool {
        unexitedProcesses.removeAll { !$0.isRunning }
        for proc in unexitedProcesses {
            guard proc.isRunning else { continue }
            sendSignal(proc.processIdentifier, SIGKILL)
            _ = await Self.waitForExit(proc, timeout: forceStopTimeout)
        }
        unexitedProcesses.removeAll { !$0.isRunning }
        if !isTestInstance { savePidsToFile() }
        return unexitedProcesses.isEmpty
    }

    private func sendSignal(_ pid: pid_t, _ signal: Int32) {
        guard pid > 0 else { return }
        #if DEBUG
        if let testEnvironment { testEnvironment.signal(pid, signal); return }
        #endif
        kill(pid, signal)
    }

    /// Polls without blocking the actor. Runs in an unstructured task so a
    /// cancelled caller still waits the full bound instead of spinning.
    private static func waitForExit(_ proc: Process, timeout: Duration) async -> Bool {
        let box = ProcessBox(proc)
        return await Task.detached {
            let deadline = ContinuousClock.now + timeout
            while box.process.isRunning {
                if ContinuousClock.now >= deadline { return false }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return true
        }.value
    }

    private final class ProcessBox: @unchecked Sendable {
        let process: Process
        init(_ process: Process) { self.process = process }
    }

    // MARK: - Crash Handling

    private func cleanupQwen3Process(_ proc: Process? = nil, intentional: Bool) {
        if intentional {
            intentionalStop = true
        }

        if proc == nil || qwen3Process === proc {
            qwen3Process?.terminationHandler = nil
            qwen3Process = nil
        } else {
            proc?.terminationHandler = nil
        }
        if proc == nil || launchingProcess === proc {
            launchingProcess = nil
        }

        qwen3StdoutPipe?.fileHandleForReading.readabilityHandler = nil
        qwen3StderrPipe?.fileHandleForReading.readabilityHandler = nil
        qwen3StdoutPipe = nil
        qwen3StderrPipe = nil
        qwen3Port = nil
        qwen3ModelPath = nil
        #if DEBUG
        testServerRunning = false
        #endif
        guard !isTestInstance else { return }
        Self.currentQwen3Port = nil
        savePidsToFile()
    }

    private func handleQwen3Termination(pid: Int32, status: Int32) {
        let current = qwen3Process ?? launchingProcess
        if let current, current.processIdentifier != pid {
            DebugFileLogger.log("Ignored stale Qwen3 termination pid=\(pid)")
            return
        }
        guard !intentionalStop else {
            cleanupQwen3Process(current, intentional: true)
            return
        }
        // Abnormal exit: clear state and optionally restart
        NSLog("[SenseVoiceServerManager] Qwen3 process crashed with exit status %d", status)
        DebugFileLogger.log("Qwen3 process crashed (exit \(status))")
        cleanupQwen3Process(current, intentional: false)

        if qwen3CrashRestarts < maxCrashRestarts {
            qwen3CrashRestarts += 1
            NSLog("[SenseVoiceServerManager] Auto-restarting Qwen3 (attempt %d/%d)", qwen3CrashRestarts, maxCrashRestarts)
            DebugFileLogger.log("Qwen3 auto-restart attempt \(qwen3CrashRestarts)/\(maxCrashRestarts)")
            Task {
                try? await Task.sleep(for: .seconds(2))
                guard !lifecycleBusy, qwen3Process == nil,
                      !unexitedProcesses.contains(where: { $0.isRunning }) else {
                    DebugFileLogger.log("Qwen3 auto-restart skipped: start already in progress or process exists")
                    return
                }
                qwen3Starting = true
                let epoch = launchEpoch
                defer { qwen3Starting = false }
                do {
                    try await launchQwen3Server(epoch: epoch)
                } catch {
                    NSLog("[SenseVoiceServerManager] Qwen3 restart failed: %@", error.localizedDescription)
                    DebugFileLogger.log("Qwen3 restart failed: \(error)")
                }
            }
        } else {
            NSLog("[SenseVoiceServerManager] Qwen3 crash restart limit reached (%d)", maxCrashRestarts)
            DebugFileLogger.log("Qwen3 crash restart limit reached")
        }
    }

    private func restartForHotwordUpdate() async {
        guard qwen3Port != nil || qwen3Process != nil else { return }
        guard !hotwordRestartInFlight else {
            DebugFileLogger.log("Qwen3 hotword restart skipped: already in flight")
            return
        }
        hotwordRestartInFlight = true
        defer { hotwordRestartInFlight = false }

        guard await stop() else {
            DebugFileLogger.log("Qwen3 hotword restart skipped: old server did not exit")
            return
        }
        do {
            try await start()
            DebugFileLogger.log("Qwen3 server restarted for hotword update")
        } catch {
            DebugFileLogger.log("Qwen3 hotword restart failed: \(error)")
        }
    }

    // MARK: - PID File Management

    private static var pidFileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return dir.appendingPathComponent(AppDataLocation.runtimeDirectoryName, isDirectory: true)
            .appendingPathComponent("server-pids.txt")
    }

    /// Save current managed PIDs to disk so we can clean up after a crash.
    private func savePidsToFile() {
        var pids: [String] = []
        if let p = qwen3Process, p.isRunning { pids.append(String(p.processIdentifier)) }
        if let p = launchingProcess, p.isRunning { pids.append(String(p.processIdentifier)) }
        for p in unexitedProcesses where p.isRunning { pids.append(String(p.processIdentifier)) }
        try? pids.joined(separator: "\n").write(to: Self.pidFileURL, atomically: true, encoding: .utf8)
    }

    private static func clearPidFile() {
        try? FileManager.default.removeItem(at: pidFileURL)
    }

    /// Kill orphaned server processes from previous app runs using saved PID file.
    /// Only kills PIDs we previously spawned, never touches other users' processes.
    /// Verifies the process is actually a Python/qwen3 process before killing to avoid
    /// killing unrelated processes after PID reuse.
    private func killOrphanedServers() {
        guard let content = try? String(contentsOf: Self.pidFileURL, encoding: .utf8) else { return }
        for line in content.split(separator: "\n") {
            guard let pid = Int32(line.trimmingCharacters(in: .whitespaces)), pid > 0 else { continue }
            // Never treat the server this manager is running as an orphan.
            if let own = qwen3Process, own.isRunning, own.processIdentifier == pid { continue }
            if let launching = launchingProcess, launching.isRunning, launching.processIdentifier == pid { continue }
            // Verify process is still alive before killing
            guard kill(pid, 0) == 0 else { continue }
            // Verify the process is actually a Python/qwen3 process (guard against PID reuse)
            guard isQwen3Process(pid: pid) else {
                DebugFileLogger.log("Skipped orphan PID \(pid): not a qwen3/python process")
                continue
            }
            kill(pid, SIGTERM)
            DebugFileLogger.log("Killed orphaned server PID \(pid)")
        }
        // Rewrite rather than clear, so a server we already run stays tracked.
        savePidsToFile()
    }

    /// Check if a PID belongs to a Python or qwen3-asr-server process.
    private func isQwen3Process(pid: Int32) -> Bool {
        let check = Process()
        check.executableURL = URL(fileURLWithPath: "/bin/ps")
        check.arguments = ["-p", "\(pid)", "-o", "comm="]
        let pipe = Pipe()
        check.standardOutput = pipe
        check.standardError = Pipe()
        do {
            try check.run()
            check.waitUntilExit()
        } catch {
            return false
        }
        guard let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) else {
            return false
        }
        let comm = output.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return comm.contains("python") || comm.contains("qwen3")
    }

    /// Check if the Qwen3 server is healthy.
    nonisolated func isHealthy() async -> Bool {
        guard let port = await qwen3Port else { return false }
        let url = URL(string: "http://127.0.0.1:\(port)/health")!
        do {
            let (_, response) = try await URLSession.shared.data(from: url)
            return (response as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }

    struct Health: Sendable, Equatable {
        let modelPath: String?
        let liveStreaming: Bool
    }

    /// Fetch `/health` from a server on `port`; nil when it does not answer OK.
    nonisolated static func health(port: Int, timeout: TimeInterval = 5) async -> Health? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/health") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return parseHealth(data)
    }

    nonisolated static func parseHealth(_ data: Data) -> Health? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["status"] as? String == "ok"
        else { return nil }
        return Health(
            modelPath: json["model_path"] as? String,
            liveStreaming: json["live_streaming"] as? Bool ?? false
        )
    }

    /// Whether a health response is good enough for `engine`. The single-model
    /// engine also requires the server to report the installed 1.7B model;
    /// HTTP 200 alone could be a server still holding the 0.6B model.
    nonisolated static func healthMatches(
        _ health: Health?,
        engine: LocalASREngine,
        expectedLargeModelPath: String?
    ) -> Bool {
        guard let health else { return false }
        guard engine == .qwen3Large else { return true }
        return samePath(health.modelPath, expectedLargeModelPath)
    }

    /// The standard calibration client must not talk to a server still holding
    /// the 1.7B weights. A missing large-model path means 1.7B is not installed.
    nonisolated static func standardClientRejectsHealth(
        _ health: Health?,
        largeModelPath: String?
    ) -> Bool {
        guard let health, let largeModelPath else { return false }
        return samePath(health.modelPath, largeModelPath)
    }

    nonisolated static func samePath(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs else { return false }
        let l = URL(fileURLWithPath: lhs).standardizedFileURL.resolvingSymlinksInPath().path
        let r = URL(fileURLWithPath: rhs).standardizedFileURL.resolvingSymlinksInPath().path
        return l == r
    }

    // MARK: - Qwen3-ASR

    /// Model the server should load for `engine`.
    private func desiredModelPath(for engine: LocalASREngine) -> String? {
        #if DEBUG
        if let testEnvironment { return testEnvironment.modelPath(engine) }
        #endif
        switch engine {
        case .qwen3Large: return Qwen3LargeModel.installedModelPath()
        case .standard: return resolveQwen3ModelPath()
        }
    }

    @discardableResult
    private func configureQwen3Server(
        proc: Process,
        args: inout [String],
        modelPath requestedModelPath: String? = nil
    ) throws -> String {
        let serverScript: String
        let executable: String

        // Dev mode: Sources/qwen3-asr-server/.venv/bin/python + server.py
        // Production: bundled binary at Contents/MacOS/qwen3-asr-server
        let devDir = findDevServerDir(name: "qwen3-asr-server")
        if let dir = devDir {
            executable = (dir as NSString).appendingPathComponent(".venv/bin/python")
            serverScript = (dir as NSString).appendingPathComponent("server.py")
            guard FileManager.default.fileExists(atPath: executable) else {
                throw ServerError.venvNotFound
            }
        } else {
            let bundledBinary = Bundle.main.executableURL?
                .deletingLastPathComponent()
                .appendingPathComponent("qwen3-asr-server")
                .path
            guard let bin = bundledBinary, FileManager.default.fileExists(atPath: bin) else {
                throw ServerError.serverNotFound
            }
            executable = bin
            serverScript = ""
        }

        // Model path: the installed 1.7B in single-model mode, otherwise
        // bundled or ModelScope cache
        guard let modelPath = requestedModelPath ?? desiredModelPath(for: LocalASREngine.effective) else {
            throw ServerError.modelNotFound
        }
        logger.info("Qwen3-ASR model: \(modelPath)")

        // Hotwords file
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let hotwordsPath = appSupport
            .appendingPathComponent(AppDataLocation.profileDirectoryName)
            .appendingPathComponent("hotwords.txt")
        let hotwordsFile = FileManager.default.fileExists(atPath: hotwordsPath.path) ? hotwordsPath.path : ""

        proc.executableURL = URL(fileURLWithPath: executable)
        if !serverScript.isEmpty {
            args.append(serverScript)
        }
        args += [
            "--model-path", modelPath,
            "--port", "0",
            "--hotwords-file", hotwordsFile,
        ]
        logger.info("Starting Qwen3-ASR server")
        return modelPath
    }

    private func resolveQwen3ModelPath() -> String? {
        // 1. Bundled in app (production DMG)
        let bundled = Bundle.main.resourceURL?
            .appendingPathComponent("Models")
            .appendingPathComponent("Qwen3-ASR")
        if let b = bundled, FileManager.default.fileExists(atPath: b.path) {
            return b.path
        }
        // 2. App Support (user-downloaded)
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let userModel = appSupport
            .appendingPathComponent(AppDataLocation.profileDirectoryName)
            .appendingPathComponent("Models/Qwen3-ASR")
        if FileManager.default.fileExists(atPath: userModel.path) {
            return userModel.path
        }
        // 3. ModelScope cache (dev fallback)
        let cache06 = NSHomeDirectory() + "/.cache/modelscope/hub/models/Qwen/Qwen3-ASR-0.6B"
        if FileManager.default.fileExists(atPath: cache06) { return cache06 }
        let cache17 = NSHomeDirectory() + "/.cache/modelscope/hub/models/Qwen/Qwen3-ASR-1.7B"
        if FileManager.default.fileExists(atPath: cache17) { return cache17 }
        return nil
    }

    // MARK: - Dev server discovery

    private func findDevServerDir(name: String) -> String? {
        // Walk up from binary location to find server directory
        var dir = Bundle.main.bundlePath
        for _ in 0..<5 {
            dir = (dir as NSString).deletingLastPathComponent
            let candidate = (dir as NSString).appendingPathComponent("Sources/\(name)")
            if FileManager.default.fileExists(atPath: (candidate as NSString).appendingPathComponent("server.py")) {
                return candidate
            }
        }
        let home = NSHomeDirectory()
        let fallback = (home as NSString).appendingPathComponent("projects/type4me/Sources/\(name)")
        if FileManager.default.fileExists(atPath: (fallback as NSString).appendingPathComponent("server.py")) {
            return fallback
        }
        return nil
    }

    private func readPortFromStdout(pipe: Pipe, timeout: Int) async -> Int? {
        return await withCheckedContinuation { continuation in
            let handle = pipe.fileHandleForReading
            let lock = NSLock()
            var resolved = false

            // Read in background
            DispatchQueue.global().async {
                while true {
                    let data = handle.availableData
                    guard !data.isEmpty else { break }
                    if let output = String(data: data, encoding: .utf8) {
                        for line in output.split(separator: "\n") {
                            if line.hasPrefix("PORT:"),
                               let portNum = Int(line.dropFirst(5)) {
                                lock.lock()
                                guard !resolved else { lock.unlock(); return }
                                resolved = true
                                lock.unlock()
                                continuation.resume(returning: portNum)
                                return
                            }
                        }
                    }
                }
                lock.lock()
                guard !resolved else { lock.unlock(); return }
                resolved = true
                lock.unlock()
                continuation.resume(returning: nil)
            }

            // Timeout
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(timeout)) {
                lock.lock()
                guard !resolved else { lock.unlock(); return }
                resolved = true
                lock.unlock()
                continuation.resume(returning: nil)
            }
        }
    }

    // MARK: - Errors

    enum ServerError: Error, LocalizedError {
        case serverNotFound
        case venvNotFound
        case modelNotFound
        case launchFailed(Error)
        case portDiscoveryFailed
        case previousServerStillRunning
        case launchCancelled
        case serverNotRunning
        case serverNotHealthy
        case wrongModelLoaded

        var errorDescription: String? {
            switch self {
            case .serverNotFound:
                return L("Qwen3-ASR 服务未找到", "Qwen3-ASR server not found")
            case .venvNotFound:
                return L("Python 环境未配置", "Python environment not configured")
            case .modelNotFound:
                return L("本地 ASR 模型未找到，请先下载", "Local ASR model not found, please download first")
            case .launchFailed(let e):
                return L("服务启动失败: \(e.localizedDescription)", "Server launch failed: \(e.localizedDescription)")
            case .portDiscoveryFailed:
                return L("服务端口发现失败", "Server port discovery failed")
            case .previousServerStillRunning:
                return L("上一个识别服务仍未退出，请稍后重试", "The previous recognition service has not exited yet. Try again shortly.")
            case .launchCancelled:
                return L("服务启动已取消", "Server start was cancelled")
            case .serverNotRunning:
                return L("识别服务未启动", "ASR server not running")
            case .serverNotHealthy:
                return L("识别服务未就绪", "ASR server not ready")
            case .wrongModelLoaded:
                return L("本地识别服务加载的模型不正确，请稍后重试", "The local recognition service loaded a different model. Try again shortly.")
            }
        }
    }
}
