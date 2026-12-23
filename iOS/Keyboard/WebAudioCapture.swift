import UIKit
import WebKit

// Adapted from WebAudioCapture.swift in stephancill/ios-keyboard-dictation
// (https://github.com/stephancill/ios-keyboard-dictation), used under the
// MIT License:
//
// Copyright (c) 2026 Stephan Cilliers
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

/// Records inside the keyboard by running `getUserMedia` in a hidden
/// `WKWebView`: WebKit captures in its own processes, where the limits on
/// audio in a keyboard process don't apply. Experimental, public API only.
///
/// Loading the page doesn't touch the microphone; it opens in `start` and
/// closes in `stop`, on any failure, and when either side stops hearing
/// from the other.
@MainActor
final class WebAudioCapture: NSObject {
    /// ~100 ms of 16 kHz mono 16-bit PCM, the tail after `stop` included.
    var onAudio: ((Data) -> Void)?
    /// The capture is unusable from here on; call `tearDown`.
    var onFailure: ((String) -> Void)?
    /// The microphone opened, at this hardware rate.
    var onStarted: ((Double) -> Void)?

    private static let host = "keyboard-capture.type4me.invalid"
    private static let heartbeatInterval: Duration = .milliseconds(500)
    private static let stopLimit: Duration = .milliseconds(500)

    private let webView: WKWebView
    private var isReady = false
    private var captureID: String?
    private var startedAt: TimeInterval = 0
    private var lastAudioAt: TimeInterval?
    private var monitor: Task<Void, Never>?
    /// Set between `stop` and the page confirming it.
    private var stopCompletion: (() -> Void)?
    private var stopTimeout: Task<Void, Never>?

    init(in view: UIView) {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: configuration)
        super.init()
        webView.configuration.userContentController.add(WeakMessageHandler(self), name: "capture")
        webView.uiDelegate = self
        webView.navigationDelegate = self
        webView.alpha = 0.01
        webView.isUserInteractionEnabled = false
        webView.accessibilityElementsHidden = true
        // WebKit only captures for a web view that is in a window.
        view.insertSubview(webView, at: 0)
        // getUserMedia needs a secure context, which the https base URL gives.
        webView.loadHTMLString(WebAudioPage.html, baseURL: URL(string: "https://\(Self.host)/"))
    }

    func start() {
        let id = UUID().uuidString
        finishStop()
        captureID = id
        startedAt = ProcessInfo.processInfo.systemUptime
        lastAudioAt = nil
        if isReady { startPage(id) }
        monitor?.cancel()
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.heartbeatInterval)
                guard !Task.isCancelled, let self, self.captureID == id else { return }
                self.webView.evaluateJavaScript("captureHeartbeat()", completionHandler: nil)
                if let failure = KeyboardCapturePolicy.failure(
                    startedAt: self.startedAt, lastAudioAt: self.lastAudioAt,
                    now: ProcessInfo.processInfo.systemUptime
                ) {
                    self.fail(failure.rawValue)
                }
            }
        }
    }

    /// Closes the microphone. `completion` runs once the last audio has gone
    /// to `onAudio`, at once if nothing is being captured.
    func stop(then completion: @escaping () -> Void = {}) {
        guard let id = captureID, stopCompletion == nil else {
            completion()
            return
        }
        monitor?.cancel()
        guard isReady else {
            // Still loading: the microphone never opened.
            captureID = nil
            completion()
            return
        }
        stopCompletion = completion
        webView.evaluateJavaScript("stopCapture('\(id)'); 0", completionHandler: nil)
        stopTimeout = Task { [weak self] in
            try? await Task.sleep(for: Self.stopLimit)
            guard !Task.isCancelled, let self, self.captureID == id else { return }
            // A page that doesn't answer may still hold the microphone;
            // tearing the web view down takes it away.
            self.fail("stop-not-confirmed")
        }
    }

    func tearDown() {
        onFailure = nil
        monitor?.cancel()
        if let captureID { webView.evaluateJavaScript("stopCapture('\(captureID)'); 0", completionHandler: nil) }
        finishStop()
        captureID = nil
        webView.stopLoading()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "capture")
        webView.removeFromSuperview()
    }

    private func startPage(_ id: String) {
        webView.evaluateJavaScript("startCapture('\(id)'); 0") { [weak self] _, error in
            guard let error else { return }
            let reason = error.localizedDescription
            Task { @MainActor in
                guard let self, self.captureID == id else { return }
                self.fail("start-failed: \(reason)")
            }
        }
    }

    private func finishStop() {
        stopTimeout?.cancel()
        stopTimeout = nil
        guard let completion = stopCompletion else { return }
        stopCompletion = nil
        captureID = nil
        completion()
    }

    private func fail(_ reason: String) {
        monitor?.cancel()
        finishStop()
        captureID = nil
        onFailure?(reason)
    }

    fileprivate func handle(_ body: Any) {
        guard let message = body as? [String: Any], let type = message["type"] as? String else { return }
        if type == "ready" {
            isReady = true
            if let captureID, stopCompletion == nil { startPage(captureID) }
            return
        }
        // Late messages from an earlier capture.
        guard let captureID, message["id"] as? String == captureID else { return }
        switch type {
        case "started":
            onStarted?((message["sampleRate"] as? NSNumber)?.doubleValue ?? 0)
        case "audio":
            guard let text = message["data"] as? String, let pcm = KeyboardAudio.pcm(fromBase64: text) else { return }
            lastAudioAt = ProcessInfo.processInfo.systemUptime
            onAudio?(pcm)
        case "stopped":
            finishStop()
        case "failed":
            fail(message["reason"] as? String ?? "unknown")
        default:
            break
        }
    }
}

extension WebAudioCapture: WKUIDelegate, WKNavigationDelegate {
    /// Only answers for WebKit's own prompt. The system permission is still
    /// the one the app asked for.
    @objc(webView:requestMediaCapturePermissionForOrigin:initiatedByFrame:type:decisionHandler:)
    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void
    ) {
        decisionHandler(type == .microphone && origin.host == Self.host ? .grant : .deny)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        fail("web-process-terminated")
    }
}

/// `WKUserContentController` keeps its handlers alive; this one doesn't keep
/// the capture alive in turn.
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var target: WebAudioCapture?

    init(_ target: WebAudioCapture) { self.target = target }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated { target?.handle(message.body) }
    }
}
