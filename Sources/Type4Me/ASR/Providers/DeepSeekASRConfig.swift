import Foundation

struct DeepSeekASRConfig: ASRProviderConfig, Sendable {
    static let provider = ASRProvider.deepseek
    static let displayName = "DeepSeek"
    static let defaultEndpoint = URL(string: "https://api.deepseek.com/v1/tools/asr")!
    static let asrPath = "/v1/tools/asr"

    static var credentialFields: [CredentialField] {[
        CredentialField(
            key: "apiKey",
            label: "API Key",
            placeholder: "sk-...",
            isSecure: true,
            isOptional: false,
            defaultValue: ""
        ),
    ]}

    let apiKey: String
    /// Optional custom base/endpoint URL for testing or compatible self-hosted gateways.
    let customBaseURL: String?

    init?(credentials: [String: String]) {
        let key = credentials["apiKey"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !key.isEmpty else { return nil }
        self.apiKey = key

        let rawBaseURL = credentials["baseURL"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.customBaseURL = rawBaseURL.isEmpty ? nil : rawBaseURL
    }

    /// Resolves the ASR endpoint URL, accepting either the default DeepSeek host,
    /// a base URL (`https://example.com` or `https://example.com/v1`), or a full `/tools/asr` URL.
    var endpointURL: URL? {
        guard let customBaseURL else { return Self.defaultEndpoint }
        var normalized = customBaseURL
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        guard !normalized.isEmpty else { return Self.defaultEndpoint }

        if normalized.hasSuffix("/tools/asr") {
            return Self.validatedHTTPURL(normalized)
        }
        if normalized.hasSuffix("/v1") {
            return Self.validatedHTTPURL(normalized + "/tools/asr")
        }
        return Self.validatedHTTPURL(normalized + Self.asrPath)
    }

    private static func validatedHTTPURL(_ string: String) -> URL? {
        guard let url = URL(string: string),
              let scheme = url.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = url.host, !host.isEmpty
        else {
            return nil
        }
        return url
    }

    func toCredentials() -> [String: String] {
        var creds = ["apiKey": apiKey]
        if let customBaseURL {
            creds["baseURL"] = customBaseURL
        }
        return creds
    }

    var isValid: Bool {
        !apiKey.isEmpty && endpointURL != nil
    }
}
