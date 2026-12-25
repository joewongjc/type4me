import XCTest
@testable import Type4Me

private final class HealthPathBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _path: String?
    init(_ path: String?) { _path = path }
    var path: String? {
        get { lock.withLock { _path } }
        set { lock.withLock { _path = newValue } }
    }
}

private final class LaunchRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _engine: LocalASREngine = .standard
    private var _launches: [String] = []
    private var _nextPort = 42_000

    var engine: LocalASREngine {
        get { lock.withLock { _engine } }
        set { lock.withLock { _engine = newValue } }
    }
    var launches: [String] { lock.withLock { _launches } }

    func launch(_ path: String) -> Int {
        lock.withLock {
            _launches.append(path)
            _nextPort += 1
            return _nextPort
        }
    }
}

private final class HungResolver: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Int, Never>?
    private var released = false

    func wait() async -> Int {
        await withCheckedContinuation { continuation in
            lock.lock()
            if released {
                lock.unlock()
                continuation.resume(returning: 0)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }
    }

    func release() {
        lock.lock()
        released = true
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: 0)
    }
}

private final class CallFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _called = false
    var called: Bool { lock.withLock { _called } }
    func mark() { lock.withLock { _called = true } }
}

private final class TranscribeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _ports: [Int] = []
    var ports: [Int] { lock.withLock { _ports } }

    func transcribe(_ audio: Data, port: Int) -> String? {
        lock.withLock { _ports.append(port) }
        return "calibrated"
    }
}

final class SenseVoiceStandardEndpointTests: XCTestCase {

    func testEnsureStandardEndpointRejectsLargeHealthAndAcceptsStandard() async throws {
        let launches = LaunchRecorder()
        let healthPath = HealthPathBox(FakeServerHostPaths.large)
        let manager = SenseVoiceServerManager(testEnvironment: .init(
            engine: { launches.engine },
            qwen3FinalEnabled: { true },
            modelPath: { $0 == .qwen3Large ? FakeServerHostPaths.large : FakeServerHostPaths.standard },
            launch: { path in .init(port: launches.launch(path)) },
            health: { _ in
                SenseVoiceServerManager.Health(modelPath: healthPath.path, liveStreaming: false)
            }
        ))

        do {
            _ = try await manager.ensureStandardQwen3Endpoint()
            XCTFail("a 1.7B health response must be rejected")
        } catch let error as SenseVoiceServerManager.ServerError {
            guard case .wrongModelLoaded = error else { return XCTFail("\(error)") }
        }

        healthPath.path = FakeServerHostPaths.standard
        let port = try await manager.ensureStandardQwen3Endpoint()
        let published = await manager.qwen3Port
        XCTAssertEqual(port, published)
        XCTAssertEqual(launches.launches, [FakeServerHostPaths.standard])
    }

    func testEnsureStandardEndpointRestartsLeftoverLargeServer() async throws {
        let launches = LaunchRecorder()
        launches.engine = .qwen3Large
        let healthPath = HealthPathBox(FakeServerHostPaths.large)
        let manager = SenseVoiceServerManager(testEnvironment: .init(
            engine: { launches.engine },
            qwen3FinalEnabled: { true },
            modelPath: { $0 == .qwen3Large ? FakeServerHostPaths.large : FakeServerHostPaths.standard },
            launch: { path in .init(port: launches.launch(path)) },
            health: { _ in
                SenseVoiceServerManager.Health(modelPath: healthPath.path, liveStreaming: false)
            }
        ))

        try await manager.start()
        XCTAssertEqual(launches.launches, [FakeServerHostPaths.large])

        launches.engine = .standard
        healthPath.path = FakeServerHostPaths.standard
        let port = try await manager.ensureStandardQwen3Endpoint()
        let modelPath = await manager.qwen3ModelPath
        XCTAssertEqual(modelPath, FakeServerHostPaths.standard)
        XCTAssertEqual(launches.launches, [FakeServerHostPaths.large, FakeServerHostPaths.standard])
        let published = await manager.qwen3Port
        XCTAssertEqual(port, published)
    }

    func testStandardEndpointErrorsAreBilingual() {
        let wrong = SenseVoiceServerManager.ServerError.wrongModelLoaded.errorDescription ?? ""
        let unhealthy = SenseVoiceServerManager.ServerError.serverNotHealthy.errorDescription ?? ""
        XCTAssertFalse(wrong.isEmpty)
        XCTAssertFalse(unhealthy.isEmpty)
    }

    #if HAS_SHERPA_ONNX
    func testSenseVoiceCalibrationDoesNotTranscribeWhenStandardEndpointIsRejected() async throws {
        let client = SenseVoiceASRClient()
        let recorder = TranscribeRecorder()
        await client.configureStandardCalibrationTest(
            resolveEndpoint: {
                throw SenseVoiceServerManager.ServerError.wrongModelLoaded
            },
            transcribe: { audio, port in recorder.transcribe(audio, port: port) }
        )
        await client.seedCalibrationAudioForTest(Data(count: 4000))

        let text = await client.runQwen3CalibrationForTest(fallbackText: "sensevoice")
        XCTAssertNil(text, "rejected calibration must keep the SenseVoice fallback")
        XCTAssertTrue(recorder.ports.isEmpty, "audio must not be sent to a 1.7B server")
    }

    func testSenseVoiceCalibrationSkipsImmediatelyWhenNoServerPortExists() async throws {
        let client = SenseVoiceASRClient()
        let recorder = TranscribeRecorder()
        let resolver = CallFlag()
        await client.configureStandardCalibrationTest(
            portAvailable: false,
            resolveEndpoint: {
                resolver.mark()
                try await Task.sleep(for: .seconds(30))
                return 43_001
            },
            transcribe: { audio, port in recorder.transcribe(audio, port: port) }
        )
        await client.seedCalibrationAudioForTest(Data(count: 4000))

        let started = ContinuousClock.now
        let text = await client.runQwen3CalibrationForTest(fallbackText: "sensevoice")
        let elapsed = ContinuousClock.now - started

        XCTAssertNil(text, "missing port must keep the SenseVoice fallback")
        XCTAssertEqual(text ?? "sensevoice", "sensevoice")
        XCTAssertLessThan(elapsed, .milliseconds(200), "no port must not wait for start()")
        XCTAssertFalse(resolver.called, "calibration must not resolve or launch while endAudio is waiting")
        XCTAssertTrue(recorder.ports.isEmpty)
        let backgroundStarts = await client.testBackgroundStartCount
        XCTAssertEqual(backgroundStarts, 1)
    }

    func testHungEndpointResolverReturnsFallbackWithinDeadline() async throws {
        let client = SenseVoiceASRClient()
        let recorder = TranscribeRecorder()
        let hang = HungResolver()
        await client.configureStandardCalibrationTest(
            endpointDeadline: .milliseconds(200),
            resolveEndpoint: { await hang.wait() },
            transcribe: { audio, port in recorder.transcribe(audio, port: port) }
        )
        await client.seedCalibrationAudioForTest(Data(count: 4000))

        let started = ContinuousClock.now
        let text = await client.runQwen3CalibrationForTest(fallbackText: "sensevoice")
        let elapsed = ContinuousClock.now - started
        hang.release()

        XCTAssertNil(text, "a hung resolver must keep the SenseVoice fallback")
        XCTAssertLessThan(elapsed, .seconds(2), "the hard deadline must return without waiting for the hung resolver")
        XCTAssertTrue(recorder.ports.isEmpty, "audio must not be sent after an endpoint timeout")
    }

    func testSenseVoiceCalibrationTranscribesOnlyAfterStandardEndpointResolves() async throws {
        let client = SenseVoiceASRClient()
        let recorder = TranscribeRecorder()
        await client.configureStandardCalibrationTest(
            resolveEndpoint: { 43_001 },
            transcribe: { audio, port in recorder.transcribe(audio, port: port) }
        )
        await client.seedCalibrationAudioForTest(Data(count: 4000))

        let text = await client.runQwen3CalibrationForTest(fallbackText: "sensevoice")
        XCTAssertEqual(text, "calibrated")
        XCTAssertEqual(recorder.ports, [43_001])
    }
    #endif
}

private enum FakeServerHostPaths {
    static let large = "/models/Qwen3-ASR-1.7B"
    static let standard = "/bundle/Models/Qwen3-ASR"
}
