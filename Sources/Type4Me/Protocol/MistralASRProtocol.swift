import Foundation

// MARK: - Batch Transcription (Voxtral 3)

/// Protocol and transcriber implementation for Mistral AI Voxtral 3 batch models.
/// Both `voxtral-mini-transcribe-3-0` and `voxtral-small-transcribe-3-0` use `POST /v1/audio/transcriptions`.
struct MistralBatchTranscriber: BatchASRTranscriber {
    static let baseURL = URL(string: "https://api.mistral.ai/v1/")!
    static let transcriptionsURL = baseURL.appendingPathComponent("audio/transcriptions")

    let providerName = "Mistral AI"
    let maxDuration: TimeInterval? = nil

    static let maxContextBiasTerms = 100
    static let maxContextBiasTermLength = 100

    // MARK: - Hotwords

    /// Prepares hotwords for Voxtral 3 `context_bias` (shared by batch and realtime).
    /// Voxtral 3 natively accepts multi-word phrases, so internal spaces are preserved.
    static func contextBias(
        from hotwords: [String],
        mode: MistralContextBiasMode = .enabled,
        isCJKLanguage: Bool = false
    ) -> [String] {
        guard mode != .disabled else { return [] }

        var seen = Set<String>()
        var terms: [String] = []
        let listSeparators = CharacterSet(charactersIn: ",，、|\r\n")

        for hotword in hotwords {
            for part in hotword.components(separatedBy: listSeparators) {
                let normalized = part
                    .components(separatedBy: .whitespacesAndNewlines)
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                guard !normalized.isEmpty, normalized.count <= maxContextBiasTermLength else {
                    continue
                }
                if mode == .languageMatched && isCJKLanguage,
                   !normalized.unicodeScalars.contains(where: isCJKKanaOrHangul) {
                    continue
                }
                let lower = normalized.lowercased()
                if seen.insert(lower).inserted {
                    terms.append(normalized)
                    if terms.count >= maxContextBiasTerms {
                        return terms
                    }
                }
            }
        }
        return terms
    }

    static func contextBias(from hotwords: [String], config: MistralASRConfig) -> [String] {
        contextBias(from: hotwords, mode: config.contextBiasMode, isCJKLanguage: config.isCJKLanguage)
    }

    private static func isCJKKanaOrHangul(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (0x4E00...0x9FFF).contains(v)
            || (0x3400...0x4DBF).contains(v)
            || (0x3040...0x30FF).contains(v)
            || (0xAC00...0xD7AF).contains(v)
    }

    // MARK: - Request Building

    func makeRequest(pcmData: Data, config: any ASRProviderConfig, options: ASRRequestOptions) throws -> URLRequest {
        guard let config = config as? MistralASRConfig else {
            throw BatchASRError.invalidConfig(provider: providerName)
        }

        var body = MultipartFormBody()
        body.append(name: "model", value: config.model.rawValue)

        if !config.apiLanguageCode.isEmpty {
            body.append(name: "language", value: config.apiLanguageCode)
        }

        for term in Self.contextBias(from: options.hotwords, config: config) {
            body.append(name: "context_bias", value: term)
        }

        let wavData = WAVEncoder.encode(pcmData: pcmData)
        body.append(name: "file", filename: "audio.wav", mimeType: "audio/wav", fileData: wavData)

        var request = URLRequest(url: Self.transcriptionsURL)
        request.httpMethod = "POST"
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue(body.contentType, forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = BatchASRHTTP.requestTimeout
        request.httpBody = body.finalized()
        return request
    }

    // MARK: - Parsing

    func parseTranscript(from data: Data, options: ASRRequestOptions) throws -> String {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = root["text"] as? String
        else {
            throw BatchASRError.invalidResponse(provider: providerName)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func parseTranscript(from data: Data, config: any ASRProviderConfig, options: ASRRequestOptions) throws -> String {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = root["text"] as? String
        else {
            throw BatchASRError.invalidResponse(provider: providerName)
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let mistralConfig = config as? MistralASRConfig else {
            return trimmed
        }
        let detectedLanguage = root["language"] as? String
        return mistralConfig.normalizeChineseScript(trimmed, detectedLanguage: detectedLanguage)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Realtime Transcription (Voxtral 3 WebSocket)

enum MistralRealtimeProtocolError: Error, LocalizedError, Equatable {
    case invalidConfig
    case handshakeFailed(statusCode: Int)
    case serverError(code: String?, message: String)
    case validationTimedOut

    var errorDescription: String? {
        switch self {
        case .invalidConfig:
            return L("Mistral AI API Key 无效", "Invalid Mistral AI API key")
        case .handshakeFailed(let statusCode):
            switch statusCode {
            case 401, 403:
                return L(
                    "Mistral AI 鉴权失败（HTTP \(statusCode)），请检查 API Key 是否有权访问实时转写",
                    "Mistral AI authentication failed (HTTP \(statusCode)). Check that your API key can access realtime transcription."
                )
            case 404:
                return L(
                    "Mistral AI 未找到实时转写接口或模型（HTTP 404）",
                    "Mistral AI realtime endpoint or model not found (HTTP 404)."
                )
            case 429:
                return L(
                    "Mistral AI 请求过于频繁或已达额度上限（HTTP 429）",
                    "Mistral AI rate limit or quota reached (HTTP 429)."
                )
            default:
                return L(
                    "Mistral AI 实时识别连接失败（HTTP \(statusCode)）",
                    "Mistral AI realtime connection failed (HTTP \(statusCode))."
                )
            }
        case .serverError(let code, let message):
            if let code, !code.isEmpty {
                return "Mistral AI [\(code)]: \(message)"
            }
            return "Mistral AI: \(message)"
        case .validationTimedOut:
            return L(
                "Mistral AI 未在规定时间内确认实时会话配置",
                "Mistral AI did not confirm the realtime session configuration in time."
            )
        }
    }
}

extension MistralRealtimeProtocolError: TerminalASRError {
    var isTerminalServerError: Bool {
        switch self {
        case .handshakeFailed(let statusCode):
            return [400, 401, 403, 404, 422, 429].contains(statusCode)
        case .serverError(let code, _):
            return code?.lowercased() != "server_error"
        case .invalidConfig:
            return true
        case .validationTimedOut:
            return false
        }
    }
}

enum MistralRealtimeEvent: Equatable {
    case sessionCreated
    case sessionUpdated
    /// Incremental newly transcribed text appended to the session transcript.
    case delta(String)
    /// Full finalized transcript sent after `input_audio.end`.
    case done(text: String, language: String?)
    case ignored
}

/// Wire format for Voxtral Mini Transcribe Realtime 3 over WebSocket.
enum MistralRealtimeProtocol {
    static let realtimeEndpoint = "wss://api.mistral.ai/v1/audio/transcriptions/realtime"
    static let sampleRate = 16_000
    static let audioEncoding = "pcm_s16le"

    static func realtimeURL(
        model: String = MistralASRConfig.streamingModel,
        proxyURL: String? = nil
    ) throws -> URL {
        let base = proxyURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let urlString = (base?.isEmpty == false ? base! : realtimeEndpoint)
        guard var components = URLComponents(string: urlString) else {
            throw MistralRealtimeProtocolError.invalidConfig
        }
        var items = components.queryItems ?? []
        items.removeAll { $0.name == "model" }
        items.append(URLQueryItem(name: "model", value: model))
        components.queryItems = items
        guard let url = components.url else {
            throw MistralRealtimeProtocolError.invalidConfig
        }
        return url
    }

    static func makeRequest(
        config: MistralASRConfig,
        options: ASRRequestOptions = ASRRequestOptions()
    ) throws -> URLRequest {
        guard config.isValid else {
            throw MistralRealtimeProtocolError.invalidConfig
        }
        var request = URLRequest(url: try realtimeURL(proxyURL: options.cloudProxyURL))
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// Must be sent after `session.created` and before the first audio chunk; Voxtral 3 locks
    /// session fields as soon as audio streaming begins. `turn_detection` is omitted because
    /// Type4Me explicitly ends recording on hotkey release.
    static func sessionUpdateMessage(config: MistralASRConfig, hotwords: [String] = []) -> String {
        var session: [String: Any] = [
            "audio_format": [
                "encoding": audioEncoding,
                "sample_rate": sampleRate,
            ] as [String: Any],
            "target_streaming_delay_ms": config.streamingDelayMs,
        ]
        if !config.apiLanguageCode.isEmpty {
            session["language"] = config.apiLanguageCode
        }
        let bias = MistralBatchTranscriber.contextBias(from: hotwords, config: config)
        if !bias.isEmpty {
            session["context_bias"] = bias
        }
        return jsonString([
            "type": "session.update",
            "session": session,
        ])
    }

    static func appendMessage(pcmData: Data) -> String {
        jsonString([
            "type": "input_audio.append",
            "audio": pcmData.base64EncodedString(),
        ])
    }

    static let endAudioMessage = #"{"type":"input_audio.end"}"#

    static func parseEvent(_ data: Data) throws -> MistralRealtimeEvent {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String
        else { return .ignored }

        switch type {
        case "session.created":
            return .sessionCreated
        case "session.updated":
            return .sessionUpdated
        case "transcription.text.delta":
            return .delta(json["text"] as? String ?? "")
        case "transcription.done":
            let rawLang = (json["language"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return .done(
                text: json["text"] as? String ?? "",
                language: rawLang?.isEmpty == false ? rawLang : nil
            )
        case "error":
            throw serverError(from: json)
        default:
            return .ignored
        }
    }

    private static func serverError(from json: [String: Any]) -> MistralRealtimeProtocolError {
        let error = json["error"] as? [String: Any]
        let code = (error?["code"] as? String)
            ?? (error?["code"] as? Int).map(String.init)
            ?? (error?["type"] as? String)
        let message = (error?["message"] as? String)
            ?? (json["error"] as? String)
            ?? (json["message"] as? String)
            ?? L("未知错误", "Unknown error")
        return .serverError(code: code, message: message)
    }

    private static func jsonString(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8)
        else { return "{}" }
        return string
    }
}
