import os
import XCTest
@testable import Type4Me
@testable import Type4MeIntelliSenseCore

final class LLMPostProcessTimeoutTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var previousStandardTimeout: Any?
    private var previousLanguage: String?

    override func setUp() {
        super.setUp()
        suiteName = "LLMPostProcessTimeoutTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
        previousStandardTimeout = UserDefaults.standard.object(forKey: LLMPostProcessTimeout.storageKey)
        previousLanguage = UserDefaults.standard.string(forKey: "tf_language")
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        if let previousStandardTimeout {
            UserDefaults.standard.set(previousStandardTimeout, forKey: LLMPostProcessTimeout.storageKey)
        } else {
            UserDefaults.standard.removeObject(forKey: LLMPostProcessTimeout.storageKey)
        }
        if let previousLanguage {
            UserDefaults.standard.set(previousLanguage, forKey: "tf_language")
        } else {
            UserDefaults.standard.removeObject(forKey: "tf_language")
        }
        TimeoutCaptureProtocol.clearHandler()
        super.tearDown()
    }

    func testDefaultIsFifteenWhenUnset() {
        XCTAssertNil(defaults.object(forKey: LLMPostProcessTimeout.storageKey))
        XCTAssertEqual(LLMPostProcessTimeout.seconds(defaults: defaults), 15)
        XCTAssertEqual(LLMPostProcessTimeout.defaultSeconds, 15)
    }

    func testStoredValidValueIsUsed() {
        defaults.set(60, forKey: LLMPostProcessTimeout.storageKey)
        XCTAssertEqual(LLMPostProcessTimeout.seconds(defaults: defaults), 60)

        defaults.set(10, forKey: LLMPostProcessTimeout.storageKey)
        XCTAssertEqual(LLMPostProcessTimeout.seconds(defaults: defaults), 10)

        defaults.set(120, forKey: LLMPostProcessTimeout.storageKey)
        XCTAssertEqual(LLMPostProcessTimeout.seconds(defaults: defaults), 120)
    }

    func testInvalidOrOutOfRangeValueFallsBackOrClamps() {
        defaults.set(5, forKey: LLMPostProcessTimeout.storageKey)
        XCTAssertEqual(LLMPostProcessTimeout.seconds(defaults: defaults), 10)

        defaults.set(0, forKey: LLMPostProcessTimeout.storageKey)
        XCTAssertEqual(LLMPostProcessTimeout.seconds(defaults: defaults), 10)

        defaults.set(-20, forKey: LLMPostProcessTimeout.storageKey)
        XCTAssertEqual(LLMPostProcessTimeout.seconds(defaults: defaults), 10)

        defaults.set(999, forKey: LLMPostProcessTimeout.storageKey)
        XCTAssertEqual(LLMPostProcessTimeout.seconds(defaults: defaults), 120)

        defaults.set("nope", forKey: LLMPostProcessTimeout.storageKey)
        XCTAssertEqual(LLMPostProcessTimeout.seconds(defaults: defaults), 15)

        defaults.set(["bad"], forKey: LLMPostProcessTimeout.storageKey)
        XCTAssertEqual(LLMPostProcessTimeout.seconds(defaults: defaults), 15)
    }

    func testHTTPClientTimeoutsFollowConfiguredValue() {
        UserDefaults.standard.set(60, forKey: LLMPostProcessTimeout.storageKey)

        XCTAssertEqual(LLMPostProcessTimeout.seconds(), 60)
        XCTAssertGreaterThanOrEqual(LLMPostProcessTimeout.httpRequestTimeout, 60)
        XCTAssertGreaterThanOrEqual(LLMPostProcessTimeout.httpResourceTimeout, 60)
        XCTAssertGreaterThanOrEqual(LLMPostProcessTimeout.codexInferenceDuration, .seconds(60))

        let resources = LLMURLSessionFactory.make(
            providerID: "doubao",
            bypassProxy: false,
            requestTimeout: LLMPostProcessTimeout.httpRequestTimeout,
            resourceTimeout: LLMPostProcessTimeout.httpResourceTimeout
        )
        defer { resources.session.finishTasksAndInvalidate() }
        XCTAssertGreaterThanOrEqual(resources.session.configuration.timeoutIntervalForRequest, 60)
        XCTAssertGreaterThanOrEqual(resources.session.configuration.timeoutIntervalForResource, 60)

        let defaultFloor = LLMURLSessionFactory.make(providerID: "pricing", bypassProxy: false)
        defer { defaultFloor.session.finishTasksAndInvalidate() }
        XCTAssertEqual(defaultFloor.session.configuration.timeoutIntervalForRequest, 30)
        XCTAssertEqual(defaultFloor.session.configuration.timeoutIntervalForResource, 60)
    }

    func testDefaultClientTimeoutsStayAtPreviousFloors() {
        UserDefaults.standard.removeObject(forKey: LLMPostProcessTimeout.storageKey)
        XCTAssertEqual(LLMPostProcessTimeout.httpRequestTimeout, 30)
        XCTAssertEqual(LLMPostProcessTimeout.httpResourceTimeout, 60)
        XCTAssertEqual(LLMPostProcessTimeout.codexInferenceDuration, .seconds(15))
    }

    func testDoubaoAndClaudeProcessRequestsUseConfiguredTimeout() async throws {
        UserDefaults.standard.set(90, forKey: LLMPostProcessTimeout.storageKey)
        let captured = OSAllocatedUnfairLock(initialState: [TimeInterval]())

        TimeoutCaptureProtocol.setHandler { request in
            captured.withLock { $0.append(request.timeoutInterval) }
            let sse: String
            if request.url?.path.contains("/messages") == true {
                sse = """
                data: {"type":"content_block_delta","delta":{"text":"ok"}}
                data: {"type":"message_stop"}

                """
            } else {
                sse = """
                data: {"choices":[{"delta":{"content":"ok"}}]}
                data: [DONE]

                """
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (response, Data(sse.utf8))
        }

        let session = makeMockSession()
        let doubao = DoubaoChatClient(customSession: session)
        _ = try await doubao.process(
            text: "hi",
            prompt: "{text}",
            config: LLMConfig(apiKey: "test", model: "doubao-pro"),
            inputBoundary: .inline
        )
        _ = try await doubao.processStreaming(
            text: "hi",
            prompt: "{text}",
            config: LLMConfig(apiKey: "test", model: "doubao-pro"),
            inputBoundary: .inline
        ) { _ in }

        let claude = ClaudeChatClient(customSession: session)
        _ = try await claude.process(
            text: "hi",
            prompt: "{text}",
            config: LLMConfig(apiKey: "test", model: "claude-haiku-5-5", baseURL: LLMProvider.claude.defaultBaseURL),
            inputBoundary: .inline
        )

        let timeouts = captured.withLock { $0 }
        XCTAssertEqual(timeouts.count, 3)
        XCTAssertTrue(timeouts.allSatisfy { $0 >= 90 })
    }

    func testChineseAndEnglishLabelsExistForTheNewSetting() {
        UserDefaults.standard.set("zh", forKey: "tf_language")
        XCTAssertEqual(LLMPostProcessTimeout.settingsCardTitle, "超时")
        XCTAssertEqual(LLMPostProcessTimeout.settingsLabel, "后处理超时")
        XCTAssertEqual(
            LLMPostProcessTimeout.settingsSubtitle,
            "听写时每次等待大模型的最长时间，超时后使用原始识别文本；翻译会提示失败，且可能重试一次，总等待最长可达两倍。较长的设置也会延长随便问、改口和连接测试的超时。"
        )
        XCTAssertEqual(LLMPostProcessTimeout.optionLabel(for: 15), "15 秒（默认）")
        XCTAssertEqual(LLMPostProcessTimeout.optionLabel(for: 60), "60 秒")

        UserDefaults.standard.set("en", forKey: "tf_language")
        XCTAssertEqual(LLMPostProcessTimeout.settingsCardTitle, "Timeout")
        XCTAssertEqual(LLMPostProcessTimeout.settingsLabel, "Post-processing Timeout")
        XCTAssertEqual(
            LLMPostProcessTimeout.settingsSubtitle,
            "Longest wait for each model request during dictation. After that, the raw transcript is used; translation reports an error instead, and may retry once, for up to twice the total wait. Longer settings also extend timeouts for Ask Anything, Revise, and connection tests."
        )
        XCTAssertEqual(LLMPostProcessTimeout.optionLabel(for: 15), "15 seconds (default)")
        XCTAssertEqual(LLMPostProcessTimeout.optionLabel(for: 60), "60 seconds")

        UserDefaults.standard.set("zh", forKey: "tf_language")
        XCTAssertEqual(LLMPostProcessTimeout.settingsCardTitle, "超时")
        XCTAssertEqual(LLMPostProcessTimeout.settingsLabel, "后处理超时")
    }

    func testCacheKeyInvalidatesWhenTimeoutChanges() {
        var cache = LLMClientCache()
        let first = cache.resolve(
            key: LLMClientCacheKey(
                providerID: "doubao",
                apiKey: "key",
                model: "model",
                baseURL: "https://example.com/v1",
                bypassProxy: false,
                timeoutSeconds: 15
            )
        ) { StubTimeoutLLMClient() }
        let second = cache.resolve(
            key: LLMClientCacheKey(
                providerID: "doubao",
                apiKey: "key",
                model: "model",
                baseURL: "https://example.com/v1",
                bypassProxy: false,
                timeoutSeconds: 60
            )
        ) { StubTimeoutLLMClient() }

        XCTAssertFalse(first.reused)
        XCTAssertFalse(second.reused)
        XCTAssertEqual(second.reasons, ["timeout"])
        XCTAssertNotNil(second.invalidated)
    }

    func testSyncedPreferenceIsClassified() {
        XCTAssertTrue(SyncedPreferences.synced.contains(LLMPostProcessTimeout.storageKey))
        XCTAssertFalse(SyncedPreferences.localOnly.contains(LLMPostProcessTimeout.storageKey))
    }

    // MARK: - Session LLM Wait Behavior

    func testConfiguredTimeoutBudgetControlsFallbackToRawText() async {
        let raw = "raw transcript words"

        for useFinalTask in [false, true] {
            let slowClient = DelayedTimeoutLLMClient(output: "polished", delay: .milliseconds(600), ignoresCancellation: true)
            let slowResult = await self.runSessionPostProcessing(
                client: slowClient,
                rawText: raw,
                policy: .cancelProcessed,
                useFinalLLMTask: useFinalTask,
                timeoutOverride: .milliseconds(150)
            )
            XCTAssertEqual(slowResult, raw)

            let enoughBudget = await runSessionPostProcessing(
                client: DelayedTimeoutLLMClient(output: "polished", delay: .milliseconds(80)),
                rawText: raw,
                policy: .cancelProcessed,
                useFinalLLMTask: useFinalTask,
                timeoutOverride: .seconds(2)
            )
            XCTAssertEqual(enoughBudget, "polished")
        }
    }

    func testLateModelResultAfterTimeoutDoesNotOverrideFallback() async {
        let raw = "raw transcript words"
        let result = await runSessionPostProcessing(
            client: DelayedTimeoutLLMClient(output: "late polished", delay: .milliseconds(400), ignoresCancellation: true),
            rawText: raw,
            policy: .cancelProcessed,
            useFinalLLMTask: false,
            timeoutOverride: .milliseconds(100)
        )
        XCTAssertEqual(result, raw)
        try? await Task.sleep(for: .milliseconds(450))
    }

    func testCancelDuringLLMWaitReleasesImmediatelyForRawAndNeverPolicies() async {
        UserDefaults.standard.set(120, forKey: LLMPostProcessTimeout.storageKey)
        let raw = "raw transcript words"

        for policy in [ClipboardOutputPolicy.cancelRawTranscript, .neverCopy] {
            for useFinalTask in [false, true] {
                let started = expectation(description: "LLM started")
                let client = NeverReturningTimeoutLLMClient(onStart: { started.fulfill() })
                defer { client.releaseAll() }
                let session = await makeSession(client: client)

                let run = Task {
                    await session.processLLMPostProcessingForTesting(
                        text: raw,
                        policy: policy,
                        useFinalLLMTask: useFinalTask
                    )
                }
                let finished = expectation(description: "LLM wait released")
                let outputBox = OSAllocatedUnfairLock<String?>(initialState: nil)
                let waiter = Task {
                    let text = await run.value
                    outputBox.withLock { $0 = text }
                    finished.fulfill()
                }

                await fulfillment(of: [started], timeout: 2)
                let cancelTime = ContinuousClock.now
                await session.abortInjection()
                await fulfillment(of: [finished], timeout: 2)
                let elapsed = ContinuousClock.now - cancelTime

                XCTAssertEqual(outputBox.withLock { $0 }, raw, "\(policy.rawValue), useFinalTask=\(useFinalTask)")
                XCTAssertLessThan(elapsed, .seconds(2), "Cancel should release immediately, not after the 120s timeout")
                let canStart = await session.canStartRecording
                XCTAssertTrue(canStart)
                waiter.cancel()
            }
        }
    }

    func testCancelBeforeLLMWaitReleasesImmediatelyForRawPolicy() async {
        let client = NeverReturningTimeoutLLMClient()
        defer { client.releaseAll() }
        let session = await makeSession(client: client)
        let start = ContinuousClock.now
        for policy in [ClipboardOutputPolicy.cancelRawTranscript, .neverCopy] {
            let text = await session.processLLMPostProcessingForTesting(
                text: "raw text",
                policy: policy,
                cancelled: true,
                useFinalLLMTask: true,
                timeoutOverride: .seconds(60)
            )
            XCTAssertEqual(text, "raw text")
        }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
        let canStart = await session.canStartRecording
        XCTAssertTrue(canStart)
    }

    func testDefaultPolicyCancelWaitsUpToGraceThenFallsBack() async {
        for useFinalTask in [false, true] {
            let started = expectation(description: "LLM started")
            let finished = expectation(description: "LLM wait finished after grace")
            let client = NeverReturningTimeoutLLMClient(onStart: { started.fulfill() })
            defer { client.releaseAll() }
            let session = await makeSession(client: client)
            let finishedFlag = OSAllocatedUnfairLock(initialState: false)
            let outputBox = OSAllocatedUnfairLock<String?>(initialState: nil)

            Task {
                let text = await session.processLLMPostProcessingForTesting(
                    text: "raw text",
                    policy: .cancelProcessed,
                    useFinalLLMTask: useFinalTask,
                    timeoutOverride: .seconds(60),
                    cancelGraceOverride: .milliseconds(350)
                )
                outputBox.withLock { $0 = text }
                finishedFlag.withLock { $0 = true }
                finished.fulfill()
            }

            await fulfillment(of: [started], timeout: 2)
            let cancelTime = ContinuousClock.now
            await session.abortInjection()
            XCTAssertFalse(finishedFlag.withLock { $0 }, "Default policy should still wait briefly for processed output")

            await fulfillment(of: [finished], timeout: 3)
            let elapsed = ContinuousClock.now - cancelTime
            XCTAssertEqual(outputBox.withLock { $0 }, "raw text")
            XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(200))
            XCTAssertLessThan(elapsed, .seconds(3))
        }
    }

    /// The time after Escape ends at once when the next recording is requested,
    /// even if the client ignores cancellation. Without Escape it does not.
    func testNextRecordingEndsTheGraceAfterCancel() async {
        for useFinalTask in [false, true] {
            let started = expectation(description: "LLM started")
            let finished = expectation(description: "LLM wait released")
            let client = NeverReturningTimeoutLLMClient(onStart: { started.fulfill() })
            defer { client.releaseAll() }
            let session = await makeSession(client: client)
            let output = OSAllocatedUnfairLock<String?>(initialState: nil)

            Task {
                let text = await session.processLLMPostProcessingForTesting(
                    text: "raw text",
                    policy: .cancelProcessed,
                    useFinalLLMTask: useFinalTask,
                    timeoutOverride: .seconds(60)
                )
                output.withLock { $0 = text }
                finished.fulfill()
            }

            await fulfillment(of: [started], timeout: 2)
            await session.finishCancelledRecordingEarly()
            await session.abortInjection()
            try? await Task.sleep(for: .milliseconds(300))
            XCTAssertNil(output.withLock { $0 }, "Escape alone leaves the AI its time")

            await session.finishCancelledRecordingEarly()
            await fulfillment(of: [finished], timeout: 2)
            XCTAssertEqual(output.withLock { $0 }, "raw text")
        }
    }

    func testDefaultPolicyCancelDoesNotExtendShorterRemainingBudget() async {
        let started = expectation(description: "LLM started")
        let finished = expectation(description: "LLM wait finished at original deadline")
        let client = NeverReturningTimeoutLLMClient(onStart: { started.fulfill() })
        defer { client.releaseAll() }
        let session = await makeSession(client: client)
        let outputBox = OSAllocatedUnfairLock<String?>(initialState: nil)

        Task {
            let text = await session.processLLMPostProcessingForTesting(
                text: "raw text",
                policy: .cancelProcessed,
                timeoutOverride: .milliseconds(350),
                cancelGraceOverride: .seconds(10)
            )
            outputBox.withLock { $0 = text }
            finished.fulfill()
        }

        await fulfillment(of: [started], timeout: 2)
        try? await Task.sleep(for: .milliseconds(50))
        let cancelTime = ContinuousClock.now
        await session.abortInjection()
        await fulfillment(of: [finished], timeout: 2)
        let elapsed = ContinuousClock.now - cancelTime

        XCTAssertEqual(outputBox.withLock { $0 }, "raw text")
        XCTAssertLessThan(elapsed, .seconds(2), "Remaining budget (~0.3s) must not be extended to the 10s grace")
    }

    func testTranslationRetryAfterCancelSharesOneGracePeriod() async {
        for policy in [ClipboardOutputPolicy.cancelProcessed, .alwaysCopy] {
            let started = expectation(description: "first translation request started")
            let client = WrongLanguageThenHangingLLMClient(
                firstDelay: .milliseconds(1500),
                onFirstStart: { started.fulfill() }
            )
            defer { client.hanging.releaseAll() }
            let session = await makeSession(client: client)
            let run = Task {
                await session.processLLMPostProcessingForTesting(
                    text: "原始识别文本",
                    policy: policy,
                    translationTarget: .simplifiedChinese,
                    timeoutOverride: .seconds(20),
                    cancelGraceOverride: .seconds(2)
                )
            }

            await fulfillment(of: [started], timeout: 2)
            let cancelTime = ContinuousClock.now
            await session.abortInjection()
            _ = await run.value
            let elapsed = ContinuousClock.now - cancelTime

            XCTAssertEqual(client.callCount, 2, "The wrong-language reply must trigger the retry")
            XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(1900))
            // A fresh grace period for the retry would take about 3.5 seconds.
            XCTAssertLessThan(elapsed, .seconds(3), "The retry must not restart the grace period")
        }
    }

    func testCancelDuringTranslationRetryReleasesImmediatelyForRawAndNeverPolicies() async {
        for policy in [ClipboardOutputPolicy.cancelRawTranscript, .neverCopy] {
            let retryStarted = expectation(description: "translation retry started")
            let client = WrongLanguageThenHangingLLMClient(onRetryStart: { retryStarted.fulfill() })
            defer { client.hanging.releaseAll() }
            let session = await makeSession(client: client)
            let run = Task {
                await session.processLLMPostProcessingForTesting(
                    text: "原始识别文本",
                    policy: policy,
                    translationTarget: .simplifiedChinese,
                    timeoutOverride: .seconds(20)
                )
            }

            await fulfillment(of: [retryStarted], timeout: 5)
            let cancelTime = ContinuousClock.now
            await session.abortInjection()
            let text = await run.value

            XCTAssertEqual(text, "原始识别文本")
            XCTAssertLessThan(ContinuousClock.now - cancelTime, .seconds(2))
        }
    }

    func testDefaultPolicyCancelKeepsModelResultArrivingWithinGrace() async {
        let started = expectation(description: "LLM started")
        let client = DelayedTimeoutLLMClient(
            output: "polished after cancel",
            delay: .milliseconds(200),
            onStart: { started.fulfill() }
        )
        let session = await makeSession(client: client)

        let start = ContinuousClock.now
        let task = Task {
            await session.processLLMPostProcessingForTesting(
                text: "raw text",
                policy: .cancelProcessed,
                useFinalLLMTask: true,
                timeoutOverride: .seconds(30),
                cancelGraceOverride: .seconds(5)
            )
        }
        await fulfillment(of: [started], timeout: 2)
        await session.abortInjection()
        let result = await task.value
        XCTAssertEqual(result, "polished after cancel")
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
    }

    private func makeSession(client: any LLMClient) async -> RecognitionSession {
        let session = RecognitionSession(
            intelliSenseSettingsLoader: { IntelliSenseSettings() }
        )
        await session.setInjectedLLMClientForTesting(client)
        return session
    }

    private func runSessionPostProcessing(
        client: any LLMClient,
        rawText: String,
        policy: ClipboardOutputPolicy,
        useFinalLLMTask: Bool,
        timeoutOverride: Duration
    ) async -> String? {
        let session = await makeSession(client: client)
        return await session.processLLMPostProcessingForTesting(
            text: rawText,
            policy: policy,
            useFinalLLMTask: useFinalLLMTask,
            timeoutOverride: timeoutOverride
        )
    }

    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TimeoutCaptureProtocol.self]
        return URLSession(configuration: config)
    }
}

private final class NeverReturningTimeoutLLMClient: LLMClient {
    private struct State {
        var released = false
        var pending: [CheckedContinuation<String, Never>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let onStart: @Sendable () -> Void

    init(onStart: @escaping @Sendable () -> Void = {}) {
        self.onStart = onStart
    }

    func process(
        text: String,
        prompt: String,
        config: LLMConfig,
        inputBoundary: LLMInputBoundary
    ) async throws -> String {
        onStart()
        // Never resumes until releaseAll(), ignoring task cancellation so tests
        // prove the session releases its own wait without client cooperation.
        return await withCheckedContinuation { continuation in
            let resumeNow = state.withLock { state -> Bool in
                if state.released { return true }
                state.pending.append(continuation)
                return false
            }
            if resumeNow { continuation.resume(returning: "") }
        }
    }

    func releaseAll() {
        let pending = state.withLock { state in
            state.released = true
            defer { state.pending.removeAll() }
            return state.pending
        }
        for continuation in pending {
            continuation.resume(returning: "")
        }
    }

    func warmUp(baseURL: String) async {}
    func invalidate() async {}
}

/// Replies in English first, which a Chinese target rejects, then hangs on the retry.
private final class WrongLanguageThenHangingLLMClient: LLMClient {
    let hanging: NeverReturningTimeoutLLMClient
    private let firstDelay: Duration
    private let onFirstStart: @Sendable () -> Void
    private let calls = OSAllocatedUnfairLock(initialState: 0)
    var callCount: Int { calls.withLock { $0 } }

    init(
        firstDelay: Duration = .zero,
        onFirstStart: @escaping @Sendable () -> Void = {},
        onRetryStart: @escaping @Sendable () -> Void = {}
    ) {
        self.firstDelay = firstDelay
        self.onFirstStart = onFirstStart
        hanging = NeverReturningTimeoutLLMClient(onStart: onRetryStart)
    }

    func process(
        text: String,
        prompt: String,
        config: LLMConfig,
        inputBoundary: LLMInputBoundary
    ) async throws -> String {
        let call = calls.withLock { $0 += 1; return $0 }
        guard call == 1 else {
            return try await hanging.process(
                text: text, prompt: prompt, config: config, inputBoundary: inputBoundary)
        }
        onFirstStart()
        try await Task.sleep(for: firstDelay)
        return "This is clearly an English sentence that was never translated into the requested language."
    }

    func warmUp(baseURL: String) async {}
    func invalidate() async {}
}

private final class DelayedTimeoutLLMClient: LLMClient {
    let output: String
    let delay: Duration
    let ignoresCancellation: Bool
    let onStart: @Sendable () -> Void

    init(
        output: String,
        delay: Duration,
        ignoresCancellation: Bool = false,
        onStart: @escaping @Sendable () -> Void = {}
    ) {
        self.output = output
        self.delay = delay
        self.ignoresCancellation = ignoresCancellation
        self.onStart = onStart
    }

    func process(
        text: String,
        prompt: String,
        config: LLMConfig,
        inputBoundary: LLMInputBoundary
    ) async throws -> String {
        onStart()
        if ignoresCancellation {
            let deadline = ContinuousClock.now + delay
            while ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(20))
            }
        } else {
            try? await Task.sleep(for: delay)
        }
        return output
    }

    func warmUp(baseURL: String) async {}
    func invalidate() async {}
}

private final class TimeoutCaptureProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    static func setHandler(_ handler: @escaping (URLRequest) throws -> (HTTPURLResponse, Data)) {
        lock.lock()
        defer { lock.unlock() }
        self.handler = handler
    }

    static func clearHandler() {
        lock.lock()
        defer { lock.unlock() }
        handler = nil
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        TimeoutCaptureProtocol.lock.lock()
        let handler = TimeoutCaptureProtocol.handler
        TimeoutCaptureProtocol.lock.unlock()

        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private actor StubTimeoutLLMClient: LLMClient {
    func process(
        text: String,
        prompt: String,
        config: LLMConfig,
        inputBoundary: LLMInputBoundary
    ) async throws -> String {
        text
    }

    func warmUp(baseURL: String) async {}
    func invalidate() async {}
}
