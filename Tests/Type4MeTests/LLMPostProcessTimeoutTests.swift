import os
import XCTest
@testable import Type4Me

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

    func testRecognitionSessionWaitSitesUseConfiguredTimeout() throws {
        let source = try String(contentsOf: sourceURL("Session/RecognitionSession.swift"), encoding: .utf8)
        XCTAssertFalse(source.contains("Task.sleep(for: .seconds(15))"))
        XCTAssertFalse(source.contains("timeout after 15s"))
        XCTAssertFalse(source.contains("durationSeconds: 15"))
        XCTAssertEqual(source.components(separatedBy: "LLMPostProcessTimeout.seconds()").count - 1, 3)
        XCTAssertTrue(source.contains("stop: final LLM timeout after \\(llmTimeoutSeconds)s"))
        XCTAssertTrue(source.contains("stop: sync LLM timeout after \\(llmTimeoutSeconds)s"))
        XCTAssertTrue(source.contains("translation retry timeout after \\(llmTimeoutSeconds)s"))
    }

    func testDictationClientTimeoutsHonorValueLongerThanFifteenAndThirty() throws {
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

        let pricing = LLMURLSessionFactory.make(providerID: "pricing", bypassProxy: false)
        defer { pricing.session.finishTasksAndInvalidate() }
        XCTAssertEqual(pricing.session.configuration.timeoutIntervalForRequest, 30)
        XCTAssertEqual(pricing.session.configuration.timeoutIntervalForResource, 60)

        let claudeSource = try String(contentsOf: sourceURL("LLM/ClaudeChatClient.swift"), encoding: .utf8)
        XCTAssertTrue(claudeSource.contains("request.timeoutInterval = LLMPostProcessTimeout.httpRequestTimeout"))
        XCTAssertTrue(claudeSource.contains("requestTimeout: LLMPostProcessTimeout.httpRequestTimeout"))
        XCTAssertTrue(claudeSource.contains("request.timeoutInterval = 5"))

        let doubaoSource = try String(contentsOf: sourceURL("LLM/DoubaoChatClient.swift"), encoding: .utf8)
        XCTAssertEqual(
            doubaoSource.components(separatedBy: "request.timeoutInterval = LLMPostProcessTimeout.httpRequestTimeout").count - 1,
            2
        )
        XCTAssertTrue(doubaoSource.contains("requestTimeout: LLMPostProcessTimeout.httpRequestTimeout"))
        XCTAssertTrue(doubaoSource.contains("request.timeoutInterval = 5"))

        let codexCLISource = try String(contentsOf: sourceURL("LLM/CodexCLIClient.swift"), encoding: .utf8)
        XCTAssertTrue(codexCLISource.contains("timeout: LLMPostProcessTimeout.codexInferenceDuration"))
        XCTAssertFalse(codexCLISource.contains(".seconds(14)"))

        let appServerSource = try String(contentsOf: sourceURL("LLM/CodexAppServerSession.swift"), encoding: .utf8)
        XCTAssertTrue(appServerSource.contains("LLMPostProcessTimeout.codexInferenceDuration"))
        XCTAssertFalse(appServerSource.contains(".seconds(14)"))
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

    func testChineseAndEnglishLabelsExistForTheNewSetting() throws {
        UserDefaults.standard.set("zh", forKey: "tf_language")
        XCTAssertEqual(LLMPostProcessTimeout.settingsCardTitle, "文本处理")
        XCTAssertEqual(LLMPostProcessTimeout.settingsLabel, "后处理超时")
        XCTAssertEqual(
            LLMPostProcessTimeout.settingsSubtitle,
            "听写结束后等待大模型处理的最长时间。超时后会使用原始识别文本。"
        )
        XCTAssertEqual(LLMPostProcessTimeout.optionLabel(for: 15), "15 秒（默认）")
        XCTAssertEqual(LLMPostProcessTimeout.optionLabel(for: 60), "60 秒")

        UserDefaults.standard.set("en", forKey: "tf_language")
        XCTAssertEqual(LLMPostProcessTimeout.settingsCardTitle, "Text Processing")
        XCTAssertEqual(LLMPostProcessTimeout.settingsLabel, "Post-processing Timeout")
        XCTAssertEqual(
            LLMPostProcessTimeout.settingsSubtitle,
            "How long to wait for the model after dictation. If it takes longer, the raw transcript is used."
        )
        XCTAssertEqual(LLMPostProcessTimeout.optionLabel(for: 15), "15 seconds (default)")
        XCTAssertEqual(LLMPostProcessTimeout.optionLabel(for: 60), "60 seconds")

        let uiSource = try String(
            contentsOf: sourceURL("UI/Settings/LLMProcessingSettingsSection.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(uiSource.contains("@AppStorage(\"tf_language\")"))
        XCTAssertTrue(uiSource.contains("LLMPostProcessTimeout.settingsLabel"))

        let tabSource = try String(contentsOf: sourceURL("UI/Settings/ModelSettingsTab.swift"), encoding: .utf8)
        XCTAssertTrue(tabSource.contains("LLMProcessingSettingsSection()"))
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

    private func sourceURL(_ relativePath: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/Type4Me")
            .appendingPathComponent(relativePath)
    }

    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TimeoutCaptureProtocol.self]
        return URLSession(configuration: config)
    }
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
