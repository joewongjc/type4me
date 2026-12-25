import XCTest
@testable import Type4Me

/// Simulated server launches for `SenseVoiceServerManager(testEnvironment:)`.
private final class FakeServerHost: @unchecked Sendable {
    private let lock = NSLock()
    private var _engine: LocalASREngine = .qwen3Large
    private var _qwen3Final = true
    private var _launches: [String] = []
    private var gates: [String: CheckedContinuation<Void, Never>] = [:]
    private var gatedPaths: Set<String> = []

    static let largePath = "/models/Qwen3-ASR-1.7B"
    static let standardPath = "/bundle/Models/Qwen3-ASR"

    var engine: LocalASREngine {
        get { lock.withLock { _engine } }
        set { lock.withLock { _engine = newValue } }
    }
    var qwen3Final: Bool {
        get { lock.withLock { _qwen3Final } }
        set { lock.withLock { _qwen3Final = newValue } }
    }
    var launches: [String] { lock.withLock { _launches } }

    /// The next launch of `path` suspends until `release(path)`.
    func holdNextLaunch(of path: String) { lock.withLock { _ = gatedPaths.insert(path) } }

    func release(_ path: String) {
        let gate = lock.withLock { gates.removeValue(forKey: path) }
        gate?.resume()
    }

    func isWaiting(_ path: String) -> Bool { lock.withLock { gates[path] != nil } }

    func launch(_ path: String) async -> Int {
        lock.withLock { _launches.append(path) }
        let held = lock.withLock { gatedPaths.remove(path) != nil }
        if held {
            await withCheckedContinuation { continuation in
                lock.withLock { gates[path] = continuation }
            }
        }
        return 40_000 + launches.count
    }

    func environment() -> SenseVoiceServerManager.TestEnvironment {
        SenseVoiceServerManager.TestEnvironment(
            engine: { [self] in engine },
            qwen3FinalEnabled: { [self] in qwen3Final },
            modelPath: { $0 == .qwen3Large ? Self.largePath : Self.standardPath },
            launch: { [self] path in .init(port: await launch(path)) }
        )
    }
}

/// Launches isolated `/bin/sh` subprocesses (never the user's server) so the
/// manager's real stop / exit-wait path runs against real processes.
private final class SubprocessHost: @unchecked Sendable {
    enum Behavior {
        /// Exits `delay` seconds after SIGTERM.
        case exitsAfterTerm(delay: Double)
        /// Ignores SIGTERM; only SIGKILL ends it.
        case ignoresTerm
    }

    private let lock = NSLock()
    private var _engine: LocalASREngine
    private var _behavior: Behavior
    private var _swallowKill = false
    private var _processes: [Process] = []
    private var _launches: [String] = []
    private var _overlaps: [String] = []

    init(engine: LocalASREngine, behavior: Behavior) {
        _engine = engine
        _behavior = behavior
    }

    var engine: LocalASREngine {
        get { lock.withLock { _engine } }
        set { lock.withLock { _engine = newValue } }
    }
    var swallowKill: Bool {
        get { lock.withLock { _swallowKill } }
        set { lock.withLock { _swallowKill = newValue } }
    }
    var processes: [Process] { lock.withLock { _processes } }
    var launches: [String] { lock.withLock { _launches } }
    /// Launches that happened while an earlier server process was still alive.
    var overlaps: [String] { lock.withLock { _overlaps } }

    func launch(_ path: String) throws -> Int {
        let alive = processes.filter(\.isRunning)
        let behavior = lock.withLock { _behavior }
        let script: String
        switch behavior {
        case .exitsAfterTerm(let delay):
            script = "trap 'sleep \(delay); exit 0' TERM; while :; do sleep 0.02; done"
        case .ignoresTerm:
            script = "trap '' TERM; exec /bin/sleep 60"
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", script]
        try proc.run()
        lock.withLock {
            if !alive.isEmpty { _overlaps.append(path) }
            _launches.append(path)
            _processes.append(proc)
        }
        Thread.sleep(forTimeInterval: 0.05)  // let the shell install its trap
        return 41_000 + launches.count
    }

    func environment(graceful: Duration = .seconds(2), force: Duration = .seconds(1)) -> SenseVoiceServerManager.TestEnvironment {
        SenseVoiceServerManager.TestEnvironment(
            engine: { [self] in engine },
            qwen3FinalEnabled: { true },
            modelPath: { $0 == .qwen3Large ? FakeServerHost.largePath : FakeServerHost.standardPath },
            launch: { [self] path in
                let port = try launch(path)
                return .init(port: port, process: processes.last)
            },
            signal: { [self] pid, sig in
                if sig == SIGKILL && swallowKill { return }
                kill(pid, sig)
            },
            gracefulStopTimeout: graceful,
            forceStopTimeout: force
        )
    }

    func killAll() {
        for proc in processes where proc.isRunning {
            kill(proc.processIdentifier, SIGKILL)
            proc.waitUntilExit()
        }
    }
}

final class Qwen3LargeServerLifecycleTests: XCTestCase {

    private var subprocessHosts: [SubprocessHost] = []

    override func tearDown() {
        subprocessHosts.forEach { $0.killAll() }
        subprocessHosts = []
        super.tearDown()
    }

    private func makeSubprocessHost(engine: LocalASREngine, behavior: SubprocessHost.Behavior) -> SubprocessHost {
        let host = SubprocessHost(engine: engine, behavior: behavior)
        subprocessHosts.append(host)
        return host
    }

    func testEngineSwitchLaunchesOnlyAfterOldProcessExited() async throws {
        let host = makeSubprocessHost(engine: .standard, behavior: .exitsAfterTerm(delay: 0.4))
        let manager = SenseVoiceServerManager(testEnvironment: host.environment())
        try await manager.start()
        let old = try XCTUnwrap(host.processes.first)
        XCTAssertTrue(old.isRunning)

        host.engine = .qwen3Large
        let started = ContinuousClock.now
        try await manager.start()

        XCTAssertFalse(old.isRunning)
        XCTAssertEqual(host.launches, [FakeServerHost.standardPath, FakeServerHost.largePath])
        XCTAssertTrue(host.overlaps.isEmpty, "the 1.7B launched while the 0.6B was still alive")
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - started, .milliseconds(300),
                                    "replacement waited for the graceful exit")
        let path = await manager.qwen3ModelPath
        XCTAssertEqual(path, FakeServerHost.largePath)
    }

    func testProcessIgnoringTermIsForceKilledBeforeReplacement() async throws {
        let host = makeSubprocessHost(engine: .standard, behavior: .ignoresTerm)
        let manager = SenseVoiceServerManager(
            testEnvironment: host.environment(graceful: .milliseconds(200), force: .seconds(1)))
        try await manager.start()
        let old = try XCTUnwrap(host.processes.first)

        host.engine = .qwen3Large
        try await manager.start()
        XCTAssertFalse(old.isRunning)
        XCTAssertTrue(host.overlaps.isEmpty)
        XCTAssertEqual(host.launches.count, 2)
    }

    func testStuckProcessBlocksReplacementLaunch() async throws {
        let host = makeSubprocessHost(engine: .standard, behavior: .ignoresTerm)
        host.swallowKill = true  // simulate a process the kill cannot end in time
        let manager = SenseVoiceServerManager(
            testEnvironment: host.environment(graceful: .milliseconds(150), force: .milliseconds(150)))
        try await manager.start()
        let old = try XCTUnwrap(host.processes.first)

        host.engine = .qwen3Large
        do {
            try await manager.start()
            XCTFail("must not launch next to a live server")
        } catch let error as SenseVoiceServerManager.ServerError {
            guard case .previousServerStillRunning = error else { return XCTFail("\(error)") }
        }
        XCTAssertTrue(old.isRunning)
        XCTAssertEqual(host.launches, [FakeServerHost.standardPath])

        // A later attempt that can kill it proceeds, still without overlap.
        host.swallowKill = false
        try await manager.start()
        XCTAssertFalse(old.isRunning)
        XCTAssertEqual(host.launches, [FakeServerHost.standardPath, FakeServerHost.largePath])
        XCTAssertTrue(host.overlaps.isEmpty)
    }

    func testConcurrentStartsAndStopThenStartNeverOverlap() async throws {
        let host = makeSubprocessHost(engine: .standard, behavior: .exitsAfterTerm(delay: 0.15))
        let manager = SenseVoiceServerManager(testEnvironment: host.environment())
        try await manager.start()

        host.engine = .qwen3Large
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                do { try await manager.start() }
                catch let error as SenseVoiceServerManager.ServerError {
                    guard case .launchCancelled = error else {
                        XCTFail("unexpected start error: \(error)")
                        return
                    }
                } catch {
                    XCTFail("unexpected start error: \(error)")
                }
            }
            group.addTask { _ = await manager.stop() }
            group.addTask {
                do { try await manager.start() }
                catch let error as SenseVoiceServerManager.ServerError {
                    guard case .launchCancelled = error else {
                        XCTFail("unexpected start error: \(error)")
                        return
                    }
                } catch {
                    XCTFail("unexpected start error: \(error)")
                }
            }
            group.addTask {
                do { try await manager.start() }
                catch let error as SenseVoiceServerManager.ServerError {
                    guard case .launchCancelled = error else {
                        XCTFail("unexpected start error: \(error)")
                        return
                    }
                } catch {
                    XCTFail("unexpected start error: \(error)")
                }
            }
        }

        // Stop then start right away.
        _ = await manager.stop()
        try await manager.start()

        XCTAssertTrue(host.overlaps.isEmpty, "overlapping launches: \(host.overlaps)")
        XCTAssertEqual(host.processes.filter(\.isRunning).count, 1)
        let running = await manager.isRunning
        XCTAssertTrue(running)
        let path = await manager.qwen3ModelPath
        XCTAssertEqual(path, FakeServerHost.largePath)
    }

    func testStopWaitsForExitAndTerminationCallbackIsIgnored() async throws {
        let host = makeSubprocessHost(engine: .qwen3Large, behavior: .exitsAfterTerm(delay: 0.2))
        let manager = SenseVoiceServerManager(testEnvironment: host.environment())
        try await manager.start()
        let proc = try XCTUnwrap(host.processes.first)

        let exited = await manager.stop()
        XCTAssertTrue(exited)
        XCTAssertFalse(proc.isRunning, "stop() returns only after the process exited")
        try await Task.sleep(for: .milliseconds(100))
        // An intentional stop is not treated as a crash (no auto-restart).
        XCTAssertEqual(host.launches.count, 1)
        let running = await manager.isRunning
        XCTAssertFalse(running)
    }

    func testRepeatedStartBeforeEachRecordingReusesRunningServer() async throws {
        let host = FakeServerHost()
        let manager = SenseVoiceServerManager(testEnvironment: host.environment())

        try await manager.start()
        let port = await manager.qwen3Port
        for _ in 0..<5 {
            try await manager.start()  // what every 1.7B recording does
        }

        XCTAssertEqual(host.launches, [FakeServerHost.largePath])
        let launchCount = await manager.launchCount
        XCTAssertEqual(launchCount, 1)
        let samePort = await manager.qwen3Port
        XCTAssertEqual(samePort, port, "the healthy server is kept, not killed and relaunched")
        let running = await manager.isRunning
        XCTAssertTrue(running)
    }

    func testEngineSwitchRelaunchesWithTheOtherModel() async throws {
        let host = FakeServerHost()
        let manager = SenseVoiceServerManager(testEnvironment: host.environment())
        try await manager.start()

        host.engine = .standard
        try await manager.start()
        let path = await manager.qwen3ModelPath
        XCTAssertEqual(path, FakeServerHost.standardPath)
        XCTAssertEqual(host.launches, [FakeServerHost.largePath, FakeServerHost.standardPath])

        // Standard engine with calibration off does not need the server; the
        // 1.7B must not stay resident either.
        host.engine = .qwen3Large
        try await manager.start()
        host.engine = .standard
        host.qwen3Final = false
        try await manager.start()
        let stopped = await manager.isRunning
        XCTAssertFalse(stopped)
    }

    func testSwitchWhileStartingEndsWithSelectedModel() async throws {
        let host = FakeServerHost()
        host.engine = .standard
        host.holdNextLaunch(of: FakeServerHost.standardPath)
        let manager = SenseVoiceServerManager(testEnvironment: host.environment())

        // App launch starts the 0.6B server; it is still loading...
        let first = Task { try await manager.start() }
        try await waitUntil { host.isWaiting(FakeServerHost.standardPath) }

        // ...when the user turns on the 1.7B engine and the toggle calls start().
        host.engine = .qwen3Large
        let toggle = Task { try await manager.start() }
        try await Task.sleep(for: .milliseconds(100))
        host.release(FakeServerHost.standardPath)
        try await first.value
        try await toggle.value

        let path = await manager.qwen3ModelPath
        XCTAssertEqual(path, FakeServerHost.largePath,
                       "the toggle must not finish while the 0.6B server stays active")
        XCTAssertEqual(host.launches, [FakeServerHost.standardPath, FakeServerHost.largePath])
    }

    func testStartActionDecisions() {
        typealias M = SenseVoiceServerManager
        let large = FakeServerHost.largePath, standard = FakeServerHost.standardPath
        XCTAssertEqual(M.startAction(needsServer: true, isRunning: false, runningModelPath: nil,
                                     desiredModelPath: large, standardModelPath: standard), .launch)
        XCTAssertEqual(M.startAction(needsServer: true, isRunning: true, runningModelPath: large,
                                     desiredModelPath: large, standardModelPath: standard), .reuse)
        XCTAssertEqual(M.startAction(needsServer: true, isRunning: true, runningModelPath: standard,
                                     desiredModelPath: large, standardModelPath: standard), .restart)
        XCTAssertEqual(M.startAction(needsServer: false, isRunning: true, runningModelPath: large,
                                     desiredModelPath: nil, standardModelPath: standard), .stop)
        XCTAssertEqual(M.startAction(needsServer: false, isRunning: true, runningModelPath: standard,
                                     desiredModelPath: nil, standardModelPath: standard), .none)
        XCTAssertEqual(M.startAction(needsServer: false, isRunning: false, runningModelPath: nil,
                                     desiredModelPath: nil, standardModelPath: standard), .none)
    }

    func testHealthCheckRequiresExpectedModelForSingleModelEngine() {
        typealias M = SenseVoiceServerManager
        let large = M.Health(modelPath: FakeServerHost.largePath, liveStreaming: true)
        let small = M.Health(modelPath: FakeServerHost.standardPath, liveStreaming: true)
        let legacy = M.Health(modelPath: nil, liveStreaming: false)
        let expected = FakeServerHost.largePath
        XCTAssertTrue(M.healthMatches(large, engine: .qwen3Large, expectedLargeModelPath: expected))
        XCTAssertFalse(M.healthMatches(small, engine: .qwen3Large, expectedLargeModelPath: expected))
        XCTAssertFalse(M.healthMatches(legacy, engine: .qwen3Large, expectedLargeModelPath: expected))
        XCTAssertFalse(M.healthMatches(large, engine: .qwen3Large, expectedLargeModelPath: nil))
        XCTAssertFalse(M.healthMatches(nil, engine: .qwen3Large, expectedLargeModelPath: expected))
        XCTAssertTrue(M.healthMatches(small, engine: .standard, expectedLargeModelPath: expected))
        XCTAssertFalse(M.healthMatches(nil, engine: .standard, expectedLargeModelPath: expected))
    }

    func testEngineSwitchRestartsResidentLargeServerWhenProviderIsNotDefault() async throws {
        let host = FakeServerHost()
        let manager = SenseVoiceServerManager(testEnvironment: host.environment())
        try await manager.start()
        let started = await manager.isRunning
        XCTAssertTrue(started)
        XCTAssertTrue(
            Qwen3LargeSettingsCopy.shouldRefreshServer(isLocalProviderDefault: false, isServerRunning: true),
            "a running server must be refreshed even when local ASR is not the default provider"
        )
        XCTAssertFalse(
            Qwen3LargeSettingsCopy.shouldRefreshServer(isLocalProviderDefault: false, isServerRunning: false)
        )

        host.engine = .standard
        try await manager.start()
        let path = await manager.qwen3ModelPath
        XCTAssertEqual(path, FakeServerHost.standardPath)
        XCTAssertEqual(host.launches, [FakeServerHost.largePath, FakeServerHost.standardPath])

        // Calibration off while 1.7B is still resident must stop, not reuse.
        host.engine = .qwen3Large
        try await manager.start()
        host.engine = .standard
        host.qwen3Final = false
        try await manager.start()
        let stopped = await manager.isRunning
        XCTAssertFalse(stopped, "leaving 1.7B with calibration off must release the resident model")
    }

    func testStandardClientRejectsServerStillHoldingLargeModel() {
        typealias M = SenseVoiceServerManager
        let large = M.Health(modelPath: FakeServerHost.largePath, liveStreaming: true)
        let small = M.Health(modelPath: FakeServerHost.standardPath, liveStreaming: true)
        XCTAssertTrue(M.standardClientRejectsHealth(large, largeModelPath: FakeServerHost.largePath))
        XCTAssertFalse(M.standardClientRejectsHealth(small, largeModelPath: FakeServerHost.largePath))
        XCTAssertFalse(M.standardClientRejectsHealth(large, largeModelPath: nil))
        XCTAssertFalse(M.standardClientRejectsHealth(nil, largeModelPath: FakeServerHost.largePath))
    }

    func testStopDuringSlowLaunchCancelsAndLeavesNoServer() async throws {
        let host = FakeServerHost()
        host.holdNextLaunch(of: FakeServerHost.largePath)
        let manager = SenseVoiceServerManager(testEnvironment: host.environment())

        let starting = Task { try await manager.start() }
        try await waitUntil { host.isWaiting(FakeServerHost.largePath) }

        let stopping = Task { await manager.stop() }
        try await Task.sleep(for: .milliseconds(50))
        host.release(FakeServerHost.largePath)

        do {
            try await starting.value
            XCTFail("superseded launch must fail with cancellation")
        } catch let error as SenseVoiceServerManager.ServerError {
            guard case .launchCancelled = error else { return XCTFail("\(error)") }
        }
        let exited = await stopping.value
        XCTAssertTrue(exited)
        let port = await manager.qwen3Port
        let running = await manager.isRunning
        XCTAssertNil(port)
        XCTAssertFalse(running)

        try await manager.start()
        let restarted = await manager.isRunning
        XCTAssertTrue(restarted)
        XCTAssertEqual(host.launches, [FakeServerHost.largePath, FakeServerHost.largePath])
    }

    func testStopDuringLaunchBeforePortKillsProcessWithoutWaitingForTimeout() async throws {
        let host = makeSubprocessHost(engine: .qwen3Large, behavior: .exitsAfterTerm(delay: 0.05))
        final class ManagerBox: @unchecked Sendable {
            var manager: SenseVoiceServerManager?
        }
        let box = ManagerBox()
        let env = SenseVoiceServerManager.TestEnvironment(
            engine: { host.engine },
            qwen3FinalEnabled: { true },
            modelPath: { $0 == .qwen3Large ? FakeServerHost.largePath : FakeServerHost.standardPath },
            launch: { path in
                let port = try host.launch(path)
                guard let proc = host.processes.last, let manager = box.manager else {
                    throw SenseVoiceServerManager.ServerError.launchFailed(
                        NSError(domain: "Qwen3LargeServerLifecycleTests", code: -1)
                    )
                }
                // Register before blocking, matching production where the
                // process is held while server.py loads the model and only
                // then prints PORT.
                await manager.noteLaunchingProcess(proc)
                while proc.isRunning {
                    try await Task.sleep(for: .milliseconds(20))
                }
                return .init(port: port, process: proc)
            },
            signal: { pid, sig in kill(pid, sig) },
            gracefulStopTimeout: .seconds(2),
            forceStopTimeout: .seconds(1)
        )
        let manager = SenseVoiceServerManager(testEnvironment: env)
        box.manager = manager

        let starting = Task { try await manager.start() }
        try await waitUntil { host.processes.contains(where: \.isRunning) }
        let proc = try XCTUnwrap(host.processes.first)

        // If stop() waited for the 120 s port timeout, kill the subprocess so
        // the test fails quickly instead of hanging.
        let watchdog = Task {
            try await Task.sleep(for: .seconds(10))
            host.killAll()
        }
        let started = ContinuousClock.now
        let exited = await manager.stop()
        let elapsed = ContinuousClock.now - started
        watchdog.cancel()

        XCTAssertTrue(exited)
        XCTAssertLessThan(elapsed, .seconds(8), "stop() must return well under the 120 s port timeout")
        do {
            try await starting.value
            XCTFail("superseded launch must fail with cancellation")
        } catch let error as SenseVoiceServerManager.ServerError {
            guard case .launchCancelled = error else { return XCTFail("\(error)") }
        }
        XCTAssertFalse(proc.isRunning)
        XCTAssertTrue(host.processes.allSatisfy { !$0.isRunning })
        let port = await manager.qwen3Port
        let running = await manager.isRunning
        XCTAssertNil(port)
        XCTAssertFalse(running)
    }

    func testStopDuringSlowSubprocessLaunchKillsHalfStartedProcess() async throws {
        let host = makeSubprocessHost(engine: .qwen3Large, behavior: .exitsAfterTerm(delay: 0.05))
        let env = SenseVoiceServerManager.TestEnvironment(
            engine: { host.engine },
            qwen3FinalEnabled: { true },
            modelPath: { $0 == .qwen3Large ? FakeServerHost.largePath : FakeServerHost.standardPath },
            launch: { path in
                let port = try host.launch(path)
                try await Task.sleep(for: .milliseconds(500))
                return .init(port: port, process: host.processes.last)
            }
        )
        let manager = SenseVoiceServerManager(testEnvironment: env)

        let starting = Task { try await manager.start() }
        try await waitUntil { host.processes.contains(where: \.isRunning) }
        let proc = try XCTUnwrap(host.processes.first)

        let exited = await manager.stop()
        XCTAssertTrue(exited)
        do {
            try await starting.value
            XCTFail("superseded launch must fail with cancellation")
        } catch let error as SenseVoiceServerManager.ServerError {
            guard case .launchCancelled = error else { return XCTFail("\(error)") }
        }
        XCTAssertFalse(proc.isRunning)
        let port = await manager.qwen3Port
        let running = await manager.isRunning
        XCTAssertNil(port)
        XCTAssertFalse(running)
    }

    func testRestartPathDoesNotDeadlockWhenStopWaitsForLaunch() async throws {
        let host = makeSubprocessHost(engine: .standard, behavior: .exitsAfterTerm(delay: 0.1))
        let manager = SenseVoiceServerManager(testEnvironment: host.environment())
        try await manager.start()

        host.engine = .qwen3Large
        let started = ContinuousClock.now
        try await manager.start()  // internal stopServerAndWait must not wait on itself
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(3))
        let path = await manager.qwen3ModelPath
        XCTAssertEqual(path, FakeServerHost.largePath)
        XCTAssertTrue(host.overlaps.isEmpty)
    }

    private func waitUntil(timeout: Duration = .seconds(3), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline { return XCTFail("condition not met in time") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
