import Foundation

// MARK: - Tag Protocol

/// Each OpenAI-compatible provider gets a zero-cost tag type
/// so the generic `OpenAICompatibleLLMConfig<Tag>` can map to the right `LLMProvider`.
protocol OpenAICompatibleLLMTag: Sendable {
    static var provider: LLMProvider { get }
}

// MARK: - Tags

enum DoubaoLLMTag:      OpenAICompatibleLLMTag { static let provider = LLMProvider.doubao }
enum MinimaxCNLLMTag:   OpenAICompatibleLLMTag { static let provider = LLMProvider.minimaxCN }
enum MinimaxIntlLLMTag: OpenAICompatibleLLMTag { static let provider = LLMProvider.minimaxIntl }
enum BailianLLMTag:     OpenAICompatibleLLMTag { static let provider = LLMProvider.bailian }
enum KimiLLMTag:        OpenAICompatibleLLMTag { static let provider = LLMProvider.kimi }
enum OpenRouterLLMTag:  OpenAICompatibleLLMTag { static let provider = LLMProvider.openrouter }
enum OpenAILLMTag:      OpenAICompatibleLLMTag { static let provider = LLMProvider.openai }
enum GeminiLLMTag:      OpenAICompatibleLLMTag { static let provider = LLMProvider.gemini }
enum DeepSeekLLMTag:    OpenAICompatibleLLMTag { static let provider = LLMProvider.deepseek }
enum ZhipuLLMTag:       OpenAICompatibleLLMTag { static let provider = LLMProvider.zhipu }
enum MiMoLLMTag:        OpenAICompatibleLLMTag { static let provider = LLMProvider.mimo }
enum OllamaLLMTag:      OpenAICompatibleLLMTag { static let provider = LLMProvider.ollama }
enum AzureLLMTag:       OpenAICompatibleLLMTag { static let provider = LLMProvider.azure }
enum CustomLLMTag:      OpenAICompatibleLLMTag { static let provider = LLMProvider.custom }

// MARK: - Generic Config

struct OpenAICompatibleLLMConfig<Tag: OpenAICompatibleLLMTag>: LLMProviderConfig, Sendable {

    static var provider: LLMProvider { Tag.provider }

    static var credentialFields: [CredentialField] {
        let p = Tag.provider
        let models = p.modelOptions
        let baseURLPlaceholder: String = {
            if p == .custom {
                return L("https://your-api.com/v1", "https://your-api.com/v1")
            }
            if p == .azure {
                return "https://<resource>.openai.azure.com/openai/v1"
            }
            return p.defaultBaseURL
        }()
        var fields = [
            CredentialField(
                key: "apiKey", label: L("API Key", "API Key"),
                placeholder: p.requiresAPIKey ? "sk-..." : L("可选", "Optional"),
                isSecure: true, isOptional: !p.requiresAPIKey, defaultValue: ""
            ),
            CredentialField(
                key: "model", label: L("模型", "Model"),
                placeholder: p == .azure
                    ? L("部署名称 (deployment name)", "Deployment name")
                    : L("模型名称或 endpoint ID", "Model name or endpoint ID"),
                // Azure routes by deployment name, so an empty model can never
                // work; Custom stays lenient because some gateways pick a
                // default model server-side.
                isSecure: false, isOptional: p == .custom,
                defaultValue: models.first?.value ?? "",
                options: models, allowCustomInput: true,
                hint: p == .azure
                    ? L("填 Azure 里创建的部署名称，不是模型 ID", "Enter the deployment name you created in Azure, not the model ID")
                    : nil
            ),
            CredentialField(
                key: "baseURL", label: L("Base URL", "Base URL"),
                placeholder: baseURLPlaceholder,
                // Azure has no default address (the resource name is the
                // user's), so the field is required there; elsewhere empty
                // falls back to the provider default.
                isSecure: false, isOptional: p != .azure, defaultValue: p.defaultBaseURL,
                hint: p == .azure
                    ? L("把 <resource> 换成你的 Azure 资源名", "Replace <resource> with your Azure resource name")
                    : nil
            ),
        ]
        if p == .custom || p == .azure {
            fields.append(CredentialField(
                key: "reasoningEffort", label: L("推理强度", "Reasoning Effort"),
                placeholder: "", isSecure: false, isOptional: true, defaultValue: "",
                options: reasoningEffortOptions,
                hint: L(
                    "支持的强度取决于模型和服务商，不支持时请求可能失败",
                    "Supported levels depend on the model and provider; unsupported values may fail the request"
                )
            ))
        }
        return fields
    }

    /// Values sent as OpenAI-style `reasoning_effort`; the empty value leaves the field out of the request.
    static var reasoningEffortOptions: [FieldOption] {[
        FieldOption(value: "", label: L("不指定（服务默认）", "Not set (service default)")),
        FieldOption(value: "none", label: L("关闭（none）", "Off (none)")),
        FieldOption(value: "minimal", label: L("最低（minimal）", "Minimal")),
        FieldOption(value: "low", label: L("低（low）", "Low")),
        FieldOption(value: "medium", label: L("中（medium）", "Medium")),
        FieldOption(value: "high", label: L("高（high）", "High")),
    ]}

    let apiKey: String
    let model: String
    let baseURL: String
    let reasoningEffort: String?

    init?(credentials: [String: String]) {
        let key = credentials["apiKey"] ?? ""
        if Tag.provider.requiresAPIKey {
            guard !key.isEmpty else { return nil }
        }
        let model = credentials["model"] ?? ""
        // Only Custom may omit the model (some gateways default it
        // server-side); Azure needs the deployment name to route at all.
        if Tag.provider != .custom {
            guard !model.isEmpty else { return nil }
        }
        self.apiKey = key
        self.model = model
        let rawURL = credentials["baseURL"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var url = rawURL.isEmpty ? Tag.provider.defaultBaseURL : rawURL
        // Users often paste a base URL with a trailing slash (e.g. Azure
        // Foundry's .../openai/v1/); the client appends "/chat/completions",
        // so strip trailing slashes to avoid a double-slash path.
        while url.hasSuffix("/") {
            url = String(url.dropLast())
        }
        // Azure has no default address to fall back to.
        if Tag.provider == .azure {
            guard !url.isEmpty else { return nil }
        }
        self.baseURL = url
        let effort = credentials["reasoningEffort"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.reasoningEffort = (Tag.provider == .custom || Tag.provider == .azure) && !effort.isEmpty ? effort : nil
    }

    func toCredentials() -> [String: String] {
        var result = ["apiKey": apiKey, "model": model, "baseURL": baseURL]
        if let reasoningEffort { result["reasoningEffort"] = reasoningEffort }
        return result
    }

    func toLLMConfig() -> LLMConfig {
        LLMConfig(apiKey: apiKey, model: model, baseURL: baseURL, reasoningEffort: reasoningEffort)
    }
}
