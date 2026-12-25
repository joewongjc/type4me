import SwiftUI

struct ASRProviderDetailView: View, SettingsCardHelpers {
    let provider: ASRProvider
    let isDefault: Bool
    var draftCoordinator: SettingsDraftCoordinator? = nil
    let onSetAsDefault: (ASRProvider) -> Void
    /// Called with the round-trip time of a successful connection test.
    var onTestSucceeded: ((Duration) -> Void)? = nil

    @State private var asrCredentialValues: [String: String] = [:]
    @State private var savedASRValues: [String: String] = [:]
    @State private var hasStoredCredentials = false
    @State private var customASRModeFields: Set<String> = []
    @State private var asrTestStatus: SettingsTestStatus = .idle
    @State private var testTask: Task<Void, Never>?
    @State private var didTestVolcanoModel1 = false
    @State private var draftRegistration: SettingsDraftCoordinator.Registration?

    private var isDirty: Bool {
        asrCredentialValues != savedASRValues
    }

    // Local model states
    @State private var localModelAvailable: Bool = ModelManager.isQwen3ASRBundled
    @State private var serverRunning = false
    @State private var qwen3Running = false
    @State private var svToggling = false
    @State private var qwen3Toggling = false
    @AppStorage("tf_qwen3FinalEnabled") private var qwen3FinalEnabled = true
    @AppStorage("tf_sensevoiceEnabled") private var sensevoiceEnabled = true
    @AppStorage(LocalASREngine.defaultsKey) private var localEngineRaw = LocalASREngine.standard.rawValue
    @State private var qwen3StartError: String?
    @State private var qwen3LargeInstaller = Qwen3LargeModelInstaller.shared

    /// The 1.7B single-model engine is selected and installed, so the
    /// standard SenseVoice / Qwen3 0.6B toggles do not apply.
    private var isQwen3LargeActive: Bool {
        localEngineRaw == LocalASREngine.qwen3Large.rawValue && qwen3LargeInstaller.state == .installed
    }

    private var currentASRFields: [CredentialField] {
        ASRProviderRegistry.configType(for: provider)?.credentialFields ?? []
    }

    private var supportsRecognitionModeSelection: Bool {
        ASRProviderRegistry.supportsRecognitionModeSelection(for: provider)
    }

    /// Mode chosen in the draft; drives which fields are shown and tested.
    private var draftRecognitionMode: ASRRecognitionMode {
        ASRRecognitionMode(credentials: effectiveASRValues)
    }

    /// Mode currently in effect for recording (the saved value), shown in the header badge.
    private var savedRecognitionMode: ASRRecognitionMode {
        guard supportsRecognitionModeSelection else { return .default }
        return ASRRecognitionMode(credentials: savedASRValues)
    }

    /// Fields required and shown for the draft values, excluding the recognition mode picker.
    private var requiredScopeFields: [CredentialField] {
        guard let configType = ASRProviderRegistry.configType(for: provider) else { return [] }
        return configType.displayedCredentialFields(for: effectiveASRValues)
            .filter { $0.key != ASRRecognitionMode.credentialKey }
    }

    private var displayedASRFields: [CredentialField] {
        guard provider == .volcano else { return requiredScopeFields }
        let authMode = VolcanoASRConfig.inferredAuthMode(in: effectiveASRValues)
        return currentASRFields.filter { field in
            switch field.key {
            case "apiKey":
                return authMode == VolcanoASRConfig.authModeAPIKey
            case "appKey", "accessKey":
                return authMode == VolcanoASRConfig.authModeLegacy
            default:
                return true
            }
        }
    }

    private var isZeroCredentialProvider: Bool {
        currentASRFields.isEmpty && !provider.isLocal
    }

    private var effectiveASRValues: [String: String] {
        var result = asrCredentialValues
        let fields = currentASRFields
        for field in fields where result[field.key] == nil && !field.defaultValue.isEmpty {
            result[field.key] = field.defaultValue
        }
        return result
    }

    private var hasASRCredentials: Bool {
        if isZeroCredentialProvider { return true }
        if provider.isLocal { return ModelManager.isQwen3ASRBundled }
        let effective = effectiveASRValues
        if provider == .volcano {
            return VolcanoASRConfig(credentials: effective) != nil
        }
        let required = requiredScopeFields.filter { !$0.isOptional }
        return required.allSatisfy { field in
            !(effective[field.key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty
        }
    }

    private var isASRProviderAvailable: Bool {
        ASRProviderRegistry.entry(for: provider)?.isAvailable ?? false
    }

    // MARK: - Guide Links

    private var currentASRGuideLinks: [(prefix: String?, label: String, url: URL)] {
        switch provider {
        case .volcano:
            return [
                (L("配置指南", "Setup guide"), L("查看", "view"), URL(string: "https://github.com/joewongjc/type4me/issues/388")!),
                ("API Key", L("获取", "get"), URL(string: "https://console.volcengine.com/speech/new/setting/apikeys?projectName=default")!),
                (L("官方文档", "Docs"), L("查看", "view"), URL(string: "https://www.volcengine.com/docs/6561/1354869?lang=zh")!),
            ]
        case .deepgram:
            return [
                (L("可用模型", "Models"), L("查看", "view"), URL(string: "https://developers.deepgram.com/docs/models-languages-overview/")!),
                (L("API Key", "API Key"), L("获取", "get"), URL(string: "https://developers.deepgram.com/docs/create-additional-api-keys")!),
            ]
        case .cartesia:
            return [
                (L("文档", "Docs"), L("查看", "view"), URL(string: "https://docs.cartesia.ai/use-the-api/stt/compare-endpoints")!),
                ("API Key", L("获取", "get"), URL(string: "https://play.cartesia.ai/keys")!),
            ]
        case .assemblyai:
            return [
                (L("可用模型", "Models"), L("查看", "view"), URL(string: "https://www.assemblyai.com/docs/getting-started/models")!),
                (L("API Key", "API Key"), L("获取", "get"), URL(string: "https://www.assemblyai.com/docs/faq/how-to-get-your-api-key")!),
            ]
        case .elevenlabs:
            return [
                (L("API Key", "API Key"), L("获取", "get"), URL(string: "https://elevenlabs.io/app/settings/api-keys")!),
            ]
        case .gemini:
            let docsURL = draftRecognitionMode == .batch
                ? "https://ai.google.dev/gemini-api/docs/speech-to-text"
                : "https://ai.google.dev/gemini-api/docs/live-api/live-transcribe"
            return [
                (L("官方文档", "Docs"), L("查看", "view"), URL(string: docsURL)!),
                ("API Key", L("获取", "get"), URL(string: "https://aistudio.google.com/app/apikey")!),
                (L("定价与限制", "Pricing & Limits"), L("查看", "view"), URL(string: "https://ai.google.dev/gemini-api/docs/pricing")!),
            ]
        case .grok:
            return [
                ("API Key", L("获取", "get"), URL(string: "https://console.x.ai/team/default/api-keys")!),
                (L("文档", "Docs"), L("查看", "view"), URL(string: "https://docs.x.ai/developers/model-capabilities/audio/speech-to-text")!),
            ]
        case .groq:
            return [
                ("API Key", L("获取", "get"), URL(string: "https://console.groq.com/keys")!),
                (L("文档", "Docs"), L("查看", "view"), URL(string: "https://console.groq.com/docs/speech-to-text")!),
                (L("定价与限制", "Pricing & Limits"), L("查看", "view"), URL(string: "https://groq.com/pricing")!),
            ]
        case .mistral:
            return [
                ("API Key", L("获取", "get"), URL(string: "https://console.mistral.ai/api-keys")!),
                (L("文档", "Docs"), L("查看", "view"), URL(string: "https://docs.mistral.ai/studio/audio/speech_to_text/offline_transcription")!),
                (L("定价", "Pricing"), L("查看", "view"), URL(string: "https://docs.mistral.ai/inference/pricing")!),
            ]
        case .tencent:
            let docsUrl = draftRecognitionMode == .batch
                ? "https://cloud.tencent.com/document/product/1093/37823"
                : "https://cloud.tencent.com/document/product/1093/131127"
            return [
                (L("API 密钥", "API Keys"), L("获取", "get"), URL(string: "https://console.cloud.tencent.com/cam/capi")!),
                (L("语音识别控制台", "Console"), L("开通", "open"), URL(string: "https://console.cloud.tencent.com/asr")!),
                (L("接入文档", "Docs"), L("查看", "view"), URL(string: docsUrl)!),
                (L("定价", "Pricing"), L("查看", "view"), URL(string: "https://cloud.tencent.com/document/product/1093/35686")!),
            ]
        case .soniox:
            return [
                (L("API Key", "API Key"), L("获取", "get"), URL(string: "https://console.soniox.com")!),
            ]
        case .azure:
            let docs = draftRecognitionMode == .batch
                ? "https://learn.microsoft.com/azure/ai-services/speech-service/mai-transcribe"
                : "https://learn.microsoft.com/azure/ai-services/speech-service/mai-transcribe-2-streaming-realtime"
            return [
                (L("接入文档", "Setup guide"), L("查看", "view"), URL(string: docs)!),
                (L("Foundry 资源", "Foundry resource"), L("创建", "create"), URL(string: "https://portal.azure.com/#create/Microsoft.CognitiveServicesAIFoundry")!),
                (L("模型部署", "Model deployment"), L("前往", "open"), URL(string: "https://ai.azure.com")!),
            ]
        case .metaMuse:
            return [
                (L("模型介绍", "Blog"), L("查看", "view"), URL(string: "https://research.meta.ai/blog/introducing-muse-voice-transcribe")!),
                (L("开发者文档", "Docs"), L("查看", "view"), URL(string: "https://dev.meta.ai/docs/speech-to-text")!),
            ]
        case .bailian:
            let isIntl = effectiveASRValues["region"] == BailianASRRegion.international.rawValue
            let region = isIntl ? BailianASRRegion.international : BailianASRRegion.china
            return [
                (L("可用模型", "Models"), L("查看", "view"), region.modelsURL),
                (L("API Key", "API Key"), L("获取", "get"), region.apiKeyURL),
            ]
        case .stepfun:
            if draftRecognitionMode == .batch {
                return [
                    (L("接入文档", "Setup guide"), L("查看", "view"), URL(string: "https://platform.stepfun.com/docs/zh/api-reference/audio/asr-sse")!),
                    ("API Key", L("获取", "get"), URL(string: "https://platform.stepfun.com/interface-key")!),
                ]
            }
            return [
                (L("接入文档", "Setup guide"), L("查看", "view"), stepFunRealtimeDocsURL),
                ("API Key", L("获取", "get"), stepFunPlatformURL.appendingPathComponent("interface-key")),
            ]
        case .deepseek:
            let docsURL = L(
                "https://api-docs.deepseek.com/zh-cn/guides/asr/",
                "https://api-docs.deepseek.com/guides/asr/"
            )
            return [
                ("API Key", L("获取", "get"), URL(string: "https://platform.deepseek.com/api_keys")!),
                (L("文档", "Docs"), L("查看", "view"), URL(string: docsURL)!),
                (L("定价", "Pricing"), L("查看", "view"), URL(string: docsURL + "#billing")!),
            ]
        case .mimo:
            return [
                (L("接入文档", "Setup guide"), L("查看", "view"), URL(string: "https://mimo.mi.com/docs/zh-CN/api/audio/Speech-Recognition")!),
                ("API Key", L("获取", "get"), URL(string: "https://platform.xiaomimimo.com")!),
            ]
        default:
            return []
        }
    }

    private var stepFunRegion: StepFunASRRegion {
        StepFunASRRegion(rawValue: effectiveASRValues["region"] ?? "") ?? StepFunASRConfig.defaultRegion
    }

    private var stepFunPlatformURL: URL {
        URL(string: stepFunRegion.platformBaseURL)!
    }

    private var stepFunRealtimeDocsURL: URL {
        if stepFunRegion == .global {
            return stepFunPlatformURL.appendingPathComponent("docs/en/api-reference/audio/asr-stream")
        }
        return stepFunPlatformURL.appendingPathComponent("docs/zh/api-reference/audio/asr-stream")
    }

    private var currentProviderNote: String? {
        switch provider {
        case .volcano:
            return L(
                "新版控制台使用 API Key；旧版控制台继续使用 App ID + Access Token。选择 API Key 时优先走新版鉴权。",
                "Use an API Key with the new console, or App ID + Access Token with the legacy console. API Key mode uses the new authentication flow."
            )
        case .deepgram:
            return L("受接口限制，热词仅取前 30 个", "Due to API limits, only the first 30 hotwords are used")
        case .gemini:
            if draftRecognitionMode == .batch {
                return L(
                    "Smart 模式会自动清理口语停顿、重复和自我纠正；如需逐字记录可切换为 Verbatim。非实时模式单次录音最长约 7 分钟。",
                    "Smart mode cleans up disfluencies, repetitions, and self-corrections; switch to Verbatim for literal transcripts. Batch mode accepts recordings up to about 7 minutes."
                )
            }
            return L(
                "Smart 模式会自动清理口语停顿、重复和自我纠正；如需逐字记录可切换为 Verbatim。",
                "Smart mode cleans up disfluencies, repetitions, and self-corrections; switch to Verbatim for literal transcripts."
            )
        case .bailian where draftRecognitionMode == .batch:
            return L(
                "非实时模式单次录音最长约 3.5 分钟，更长的录音请使用实时流式。",
                "Batch mode accepts recordings up to about 3.5 minutes. Use real-time mode for longer recordings."
            )
        case .metaMuse:
            return L(
                "实时语音识别，支持中英混输和关键词增强。Muse 的说话人分离与自动端点能力首版不用于控制 Type4Me 录音。",
                "Realtime transcription with code-switching and keyword biasing. Muse diarization and automatic endpointing do not control Type4Me recording in the first release."
            )
        case .azure:
            if draftRecognitionMode == .batch {
                return L(
                    "非实时模式使用 MAI-Transcribe-2，无需单独部署模型，支持热词。Clean 会去除口头语，Verbatim 保留原话。目前为公开预览。",
                    "Batch mode uses MAI-Transcribe-2, needs no separate deployment, and supports hotwords. Clean removes fillers; Verbatim keeps them. Currently in public preview."
                )
            }
            return L(
                "需先在 Microsoft Foundry 创建资源（瑞典中部、美国中部、美国东部 2 或东南亚），并部署 MAI-Transcribe-2-Streaming，部署名称需与此处一致。实时模式暂不支持热词，目前为公开预览。",
                "Create a Microsoft Foundry resource in Sweden Central, Central US, East US 2, or Southeast Asia, then deploy MAI-Transcribe-2-Streaming with the deployment name entered here. Real-time mode does not support hotwords. Currently in public preview."
            )
        case .openai:
            return L(
                "结束录音后提交完整录音进行转写。",
                "The complete recording is submitted when you stop recording."
            )
        case .stepfun:
            if draftRecognitionMode == .batch {
                return L(
                    "非实时模式推荐使用 StepAudio 3 ASR (Max)，目前仅支持中国站；Step Plan 需要单独的 Step Plan API Key。",
                    "Batch mode recommends StepAudio 3 ASR (Max) and is available on the China site only. Step Plan requires its own Step Plan API key."
                )
            }
            return L(
                "实时流式识别使用开放平台按量付费 API Key；可选择中国站或全球站，使用 StepAudio 2.5 流式模型。",
                "Real-time streaming recognition uses a standard pay-as-you-go API key. Choose the China or Global site; uses StepAudio 2.5 streaming model."
            )
        case .deepseek:
            return L(
                "结束录音后提交完整音频，不支持边说边出字。自动识别中、粤、英、日、韩等 21 种语言，单次录音最长 2 分钟（最大 8 MiB），暂不支持热词参数。",
                "Submits the complete recording when you stop; live transcription is not supported. Automatically detects 21 languages (including Mandarin, Cantonese, English, Japanese, and Korean), up to 2 minutes (8 MiB) per recording. Hotwords are not supported."
            )
        case .mimo:
            return L(
                "结束录音后提交完整录音；MiMo 的流式模式仅流式返回识别文本，不支持录音期间实时上传。",
                "The complete recording is submitted when you stop recording. MiMo streams transcript text only; it does not accept live audio chunks while recording."
            )
        case .groq:
            return L(
                "Groq 推理平台托管的 OpenAI Whisper 模型，结束录音后提交完整录音，不支持边说边出字。Turbo 速度最快、价格最低；Large v3 准确率更高。指定语言可提升准确率与速度。",
                "OpenAI Whisper models hosted on the Groq inference platform. The complete recording is submitted when you stop recording; live transcription is not supported. Turbo is the fastest and cheapest; Large v3 is more accurate. Choosing a language improves accuracy and speed."
            )
        case .mistral:
            return L(
                "结束录音后提交完整录音，不支持边说边出字。Voxtral Mini Transcribe 2 是专用转写模型，价格低、结果稳定，热词原生生效；Voxtral Small 是多模态理解模型，适合口音重或术语多的内容，极少数情况下可能改写措辞。热词中的空格会被拆分成单独的词。",
                "The complete recording is submitted when you stop recording; live transcription is not supported. Voxtral Mini Transcribe 2 is a dedicated transcription model: low cost, consistent output, with native hotword support. Voxtral Small is a multimodal understanding model suited to heavy accents or dense terminology, and may occasionally rephrase. Hotwords containing spaces are split into separate words."
            )
        case .tencent:
            if draftRecognitionMode == .batch {
                return L(
                    "使用中英大模型 2.0 引擎（16k_zh_en_2.0）。结束录音后提交识别任务，需多等几秒，单次录音最长约 2.5 分钟。后付费 ¥0.8/小时，每月免费 10 小时；后付费需在腾讯云控制台手动开启。含空格的热词不会发送给腾讯云。",
                    "Uses the Chinese-English large model 2.0 engine (16k_zh_en_2.0). The recording is submitted as a recognition task when you stop, which takes a few extra seconds; recordings up to about 2.5 minutes. Pay-as-you-go ¥0.8/hour with 10 free hours per month; pay-as-you-go must be enabled in the Tencent Cloud console. Hotwords with spaces will not be sent to Tencent Cloud."
                )
            }
            return L(
                "使用中英大模型 2.0 引擎（16k_zh_en_2.0），支持普通话、英语及多种方言，边说边出字。后付费 ¥1.0/小时，每月免费 5 小时；后付费需在腾讯云控制台手动开启。含空格的热词不会发送给腾讯云。",
                "Uses the Chinese-English large model 2.0 engine (16k_zh_en_2.0), covering Mandarin, English, and many dialects, with live transcription. Pay-as-you-go ¥1.0/hour with 5 free hours per month; pay-as-you-go must be enabled in the Tencent Cloud console. Hotwords with spaces will not be sent to Tencent Cloud."
            )
        default:
            return nil
        }
    }

    // MARK: - Body

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerSection

            if provider.isLocal {
                localModelSection
            } else {
                cloudModelSection
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .onAppear {
            loadCredentials()
            refreshModelStatus()
            registerDraftParticipant()
        }
        .onDisappear {
            testTask?.cancel()
            draftCoordinator?.unregister(draftRegistration)
        }
        .onChange(of: provider) { _, newProvider in
            testTask?.cancel()
            asrTestStatus = .idle
            didTestVolcanoModel1 = false
            loadCredentials()
            refreshModelStatus()
            registerDraftParticipant()
        }
    }

    private func registerDraftParticipant() {
        draftRegistration = draftCoordinator?.register(
            .asrCredentials,
            isDirty: { isDirty },
            save: { saveCredentials() },
            discard: { revertCredentials() }
        )
    }
    // MARK: - Header Section

    private var headerSection: some View {
        HStack(alignment: .center, spacing: 12) {
            BrandIconView(asr: provider, size: 32)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(provider.displayName)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(TF.settingsText)

                    let isBatch = !ASRProviderRegistry.capabilities(for: provider, mode: savedRecognitionMode)
                        .supportsRealtimeRecognition
                    if isBatch {
                        Text(L("非实时", "Batch"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(TF.settingsTextTertiary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(TF.settingsCardAlt))
                    } else if provider.isLocal {
                        Text(L("本地", "Local"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(TF.settingsTextTertiary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(TF.settingsCardAlt))
                    } else {
                        Text(L("实时流式", "Real-time Streaming"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(TF.settingsAccentBlue)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(TF.settingsAccentBlue.opacity(0.1)))
                    }
                }

                if !currentASRGuideLinks.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(Array(currentASRGuideLinks.enumerated()), id: \.offset) { index, link in
                            if index > 0 {
                                Text("·").font(.system(size: 10)).foregroundStyle(TF.settingsTextTertiary)
                            }
                            if let prefix = link.prefix {
                                Text(prefix).font(.system(size: 10)).foregroundStyle(TF.settingsTextTertiary)
                            }
                            Button {
                                NSWorkspace.shared.open(link.url)
                            } label: {
                                HStack(spacing: 2) {
                                    Text(link.label)
                                    Image(systemName: "arrow.up.right")
                                        .font(.system(size: 7))
                                }
                                .foregroundStyle(TF.settingsAccentBlue)
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 10, weight: .medium))
                        }
                    }
                }
            }

            Spacer()

            // Set as Default Button / Active Badge
            if isDefault {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(TF.settingsAccentBlue)
                    Text(L("默认引擎", "Default Engine"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(TF.settingsAccentBlue)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(TF.settingsAccentBlue.opacity(0.12)))
                .overlay(
                    Capsule()
                        .strokeBorder(TF.settingsAccentBlue.opacity(0.25), lineWidth: 0.5)
                )
            } else if provider.isDeprecated {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(TF.settingsAccentAmber)
                    Text(L("已弃用", "Deprecated"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(TF.settingsAccentAmber)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(TF.settingsAccentAmber.opacity(0.12)))
                .overlay(
                    Capsule()
                        .strokeBorder(TF.settingsAccentAmber.opacity(0.25), lineWidth: 0.5)
                )
            } else {
                Button {
                    handleSetAsDefault()
                } label: {
                    Label(L("设为默认", "Set as Default"), systemImage: "star")
                }
                .buttonStyle(.tf(.secondary, size: .small))
                .disabled(!hasASRCredentials)
                .settingsTooltip(
                    L("请先完善凭据", "Configure credentials first"),
                    isEnabled: !hasASRCredentials
                )
            }
        }
        .padding(.bottom, 4)
    }

    // MARK: - Cloud Model Configuration

    private var cloudModelSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            settingsGroupCard(L("参数配置", "Parameters"), icon: "slider.horizontal.3") {
                if supportsRecognitionModeSelection {
                    recognitionModeRow
                    SettingsDivider()
                }

                if let note = currentProviderNote {
                    Text(note)
                        .font(.system(size: 10))
                        .foregroundStyle(TF.settingsTextTertiary)
                        .padding(.vertical, 6)
                    SettingsDivider()
                }

                if isZeroCredentialProvider {
                    Text(L("此引擎无需 API 凭证，可直接测试和使用。", "This provider requires no API credentials and can be used directly."))
                        .font(.system(size: 11))
                        .foregroundStyle(TF.settingsTextSecondary)
                        .padding(.vertical, 8)
                } else {
                    dynamicCredentialFields
                }
            }

            if didTestVolcanoModel1 {
                Text(L("模型 1.0 测试通过", "Model 1.0 passed the connection test"))
                    .font(.system(size: 11))
                    .foregroundStyle(TF.settingsAccentAmber)
                    .padding(.horizontal, 2)
            }

            // Integrated Action Bar
            HStack(alignment: .center, spacing: 8) {
                // Left: Feedback / Error message
                testStatusMessage(status: asrTestStatus)

                Spacer(minLength: 8)

                testResultIndicator(status: asrTestStatus)

                // Right: Action buttons with unified design language
                if isDirty {
                    revertButton {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                            revertCredentials()
                        }
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
                }

                testButton(
                    L("测试连接", "Test"),
                    status: asrTestStatus,
                    isEnabled: (hasASRCredentials || isZeroCredentialProvider) && isASRProviderAvailable,
                    isProminent: !isDirty
                ) { testASRConnection() }

                if isDirty {
                    primaryButton(L("保存", "Save"), isEnabled: true) {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                            _ = saveCredentials()
                        }
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
                }
            }
            .padding(.top, 4)
            .animation(.spring(response: 0.28, dampingFraction: 0.86), value: asrTestStatus)

            if provider == .volcano {
                VolcRecognitionSettingsSection()
                    .padding(.top, 10)
            }
        }
    }

    // MARK: - Recognition Mode

    private var recognitionModeRow: some View {
        settingsOptionRow(
            L("识别方式", "Recognition"),
            subtitle: draftRecognitionMode.summary,
            controlWidth: SettingsControlWidth.inlineSegmented
        ) {
            settingsInlineSegmentedPicker(
                selection: Binding(
                    get: { draftRecognitionMode.rawValue },
                    set: { rawValue in
                        guard rawValue != draftRecognitionMode.rawValue else { return }
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                            asrCredentialValues[ASRRecognitionMode.credentialKey] = rawValue
                            asrTestStatus = .idle
                        }
                    }
                ),
                options: ASRRecognitionMode.allCases.map { ($0.rawValue, $0.displayName) }
            )
        }
    }

    // MARK: - Dynamic Credential Fields

    private var dynamicCredentialFields: some View {
        let fields = displayedASRFields
        return VStack(spacing: 0) {
            ForEach(Array(fields.enumerated()), id: \.element.id) { index, field in
                if index > 0 { SettingsDivider() }
                credentialFieldRow(field)
            }
        }
    }

    private func setCredentialValue(_ value: String, for key: String) {
        let previous = asrCredentialValues.updateValue(value, forKey: key)
        guard provider == .volcano, previous != value else { return }
        // The automatic resource was validated against the previous draft.
        asrCredentialValues.removeValue(forKey: "resolvedResourceId")
        testTask?.cancel()
        asrTestStatus = .idle
        didTestVolcanoModel1 = false
    }

    @ViewBuilder
    private func credentialFieldRow(_ field: CredentialField) -> some View {
        if field.isMultiline {
            let binding = Binding<String>(
                get: { asrCredentialValues[field.key] ?? field.defaultValue },
                set: {
                    setCredentialValue($0, for: field.key)
                }
            )
            settingsMultilineField(field.label, subtitle: field.hint, text: binding, prompt: field.placeholder)
        } else if !field.options.isEmpty && field.allowCustomInput {
            let allOptions = field.options + [
                FieldOption(
                    value: CredentialField.customValue,
                    label: provider == .deepgram
                        ? L("其他模型…", "Other model…")
                        : L("自定义…", "Custom…")
                )
            ]
            let pickerBinding = Binding<String>(
                get: {
                    if customASRModeFields.contains(field.key) {
                        return CredentialField.customValue
                    }
                    let val = asrCredentialValues[field.key] ?? ""
                    return val.isEmpty ? field.defaultValue : val
                },
                set: { newValue in
                    if newValue == CredentialField.customValue {
                        customASRModeFields.insert(field.key)
                        setCredentialValue("", for: field.key)
                    } else {
                        customASRModeFields.remove(field.key)
                        setCredentialValue(newValue, for: field.key)
                    }
                }
            )
            let customBinding = Binding<String>(
                get: { asrCredentialValues[field.key] ?? "" },
                set: {
                    setCredentialValue($0, for: field.key)
                }
            )
            settingsOptionRow(field.label, controlWidth: SettingsControlWidth.input) {
                VStack(alignment: .trailing, spacing: 8) {
                    settingsDropdown(
                        selection: pickerBinding,
                        options: allOptions.map { ($0.value, $0.label) }
                    )
                    if customASRModeFields.contains(field.key) {
                        FixedWidthTextField(text: customBinding, placeholder: field.placeholder)
                            .padding(.horizontal, 12)
                            .frame(width: SettingsControlWidth.input, height: 36)
                            .background(RoundedRectangle(cornerRadius: 8).fill(TF.settingsCardAlt))

                        if field.key == "model", provider == .deepgram,
                           DeepgramASRConfig.isFluxModel(customBinding.wrappedValue) {
                            Label(
                                L("已启用 Deepgram Flux 对话流式识别（自动路由至 V2 API）。",
                                  "Deepgram Flux conversational streaming enabled (routes to V2 API)."),
                                systemImage: "waveform.badge.mic"
                            )
                            .font(.system(size: 10))
                            .foregroundStyle(TF.settingsAccentBlue)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        } else if !field.options.isEmpty && field.isSegmented {
            let pickerBinding = Binding<String>(
                get: {
                    let val = asrCredentialValues[field.key] ?? ""
                    return val.isEmpty ? field.defaultValue : val
                },
                set: {
                    asrCredentialValues[field.key] = $0
                }
            )
            settingsOptionRow(
                field.label,
                subtitle: field.hint,
                controlWidth: SettingsControlWidth.inlineSegmented
            ) {
                settingsInlineSegmentedPicker(
                    selection: pickerBinding,
                    options: field.options.map { ($0.value, $0.label) }
                )
            }
        } else if !field.options.isEmpty {
            let pickerBinding = Binding<String>(
                get: {
                    let val = asrCredentialValues[field.key] ?? ""
                    return val.isEmpty ? field.defaultValue : val
                },
                set: {
                    setCredentialValue($0, for: field.key)
                }
            )
            settingsPickerField(field.label, selection: pickerBinding, options: field.options)
        } else if field.isSecure {
            let binding = Binding<String>(
                get: { asrCredentialValues[field.key] ?? "" },
                set: {
                    setCredentialValue($0, for: field.key)
                }
            )
            settingsSecureField(
                field.label,
                text: binding,
                prompt: field.placeholder
            )
        } else {
            let binding = Binding<String>(
                get: {
                    let val = asrCredentialValues[field.key] ?? ""
                    return val.isEmpty ? field.defaultValue : val
                },
                set: {
                    setCredentialValue($0, for: field.key)
                }
            )
            settingsField(field.label, subtitle: field.hint, text: binding, prompt: field.placeholder)
        }
    }

    // MARK: - Local Model Section

    private var hasQwen3ASR: Bool {
        let home = NSHomeDirectory()
        let devQwen3 = (home as NSString).appendingPathComponent("projects/type4me/Sources/qwen3-asr-server/server.py")
        if FileManager.default.fileExists(atPath: devQwen3) { return true }
        if let bundled = Bundle.main.executableURL?
            .deletingLastPathComponent()
            .appendingPathComponent("qwen3-asr-server").path,
           FileManager.default.fileExists(atPath: bundled) { return true }
        return false
    }

    private var localModelSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            settingsGroupCard(L("本地引擎设置", "Local Engine Settings"), icon: "cpu") {
                if localModelAvailable {
                    localEngineRow(
                        name: "SenseVoice",
                        subtitle: L("流式识别引擎", "Streaming Engine"),
                        description: L("录音期间实时出字。关闭后仅使用 Qwen3-ASR 最终识别，可释放约 500MB 内存。",
                                       "Real-time preview while recording. Turn it off to use only Qwen3-ASR final transcription and free ~500MB."),
                        isOn: sensevoiceEnabled,
                        isToggling: false,
                        onToggle: toggleSenseVoice
                    )
                    .disabled(isQwen3LargeActive)
                    .opacity(isQwen3LargeActive ? 0.45 : 1)

                    #if arch(arm64)
                    if hasQwen3ASR {
                        SettingsDivider()
                        localEngineRow(
                            name: "Qwen3-ASR",
                            subtitle: L("精准识别引擎", "Precision Engine"),
                            description: L("识别完成后，对语音进行更准确的校准。内存占用约 4GB。",
                                           "Post-recognition calibration for higher accuracy. ~4GB memory."),
                            isOn: qwen3FinalEnabled,
                            isToggling: qwen3Toggling,
                            errorMessage: qwen3StartError,
                            onToggle: toggleQwen3
                        )
                        .disabled(isQwen3LargeActive)
                        .opacity(isQwen3LargeActive ? 0.45 : 1)
                    }
                    if isQwen3LargeActive {
                        Text(Qwen3LargeSettingsCopy.standardEnginesInactive)
                            .font(.system(size: 10))
                            .foregroundStyle(TF.settingsTextSecondary)
                            .padding(.bottom, 8)
                    }
                    #endif
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle")
                                .foregroundStyle(TF.settingsAccentAmber)
                            Text(L("本地识别需要下载完整版", "Local ASR requires the full version"))
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(TF.settingsText)
                        }
                        Text(L("当前为云端识别版本，本地识别需要下载内嵌模型的完整版 DMG。",
                               "This is the cloud-only version. Download the full DMG with embedded model for local ASR."))
                            .font(.system(size: 11))
                            .foregroundStyle(TF.settingsTextSecondary)
                    }
                    .padding(.vertical, 8)
                }
            }

            #if arch(arm64)
            if localModelAvailable && hasQwen3ASR {
                Qwen3LargeModelCard(isLocalProviderDefault: isDefault)
            }
            #endif

            if localModelAvailable && !sensevoiceEnabled && !qwen3FinalEnabled && !isQwen3LargeActive {
                Text(L("至少需要启用一个本地引擎", "At least one local engine must be enabled"))
                    .font(.system(size: 11))
                    .foregroundStyle(TF.settingsAccentAmber)
                    .padding(.horizontal, 2)
            }

            // Integrated Action Bar for local models
            HStack(alignment: .center, spacing: 10) {
                testStatusMessage(status: asrTestStatus)

                Spacer(minLength: 8)

                testResultIndicator(status: asrTestStatus)

                #if arch(arm64)
                if hasQwen3ASR {
                    testButton(L("测试连接", "Test"), status: asrTestStatus, isProminent: isDefault) { testLocalModel() }
                }
                #endif

                if !isDefault {
                    primaryButton(L("设为默认", "Set as Default"), isEnabled: localModelAvailable) {
                        handleSetAsDefault()
                    }
                }
            }
            .padding(.top, 4)
            .animation(.spring(response: 0.28, dampingFraction: 0.86), value: asrTestStatus)
        }
    }

    private func localEngineRow(
        name: String,
        subtitle: String,
        description: String,
        isOn: Bool,
        isToggling: Bool,
        errorMessage: String? = nil,
        onToggle: @escaping (Bool) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            settingsOptionRow(
                name,
                subtitle: "\(subtitle) · \(description)",
                controlWidth: isToggling ? 110 : SettingsControlWidth.toggle
            ) {
                if isToggling {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(isOn ? L("启动中", "Starting") : L("停止中", "Stopping"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(TF.settingsTextSecondary)
                    }
                } else {
                    Toggle("", isOn: Binding(
                        get: { isOn },
                        set: onToggle
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(TF.settingsInk)
                }
            }

            if let errorMessage, !isToggling, !isOn {
                Text(errorMessage)
                    .font(.system(size: 10))
                    .foregroundStyle(TF.settingsAccentRed)
                    .lineLimit(3)
                    .textSelection(.enabled)
                    .padding(.bottom, 8)
            }
        }
    }

    // MARK: - Server Actions

    private func refreshModelStatus() {
        localModelAvailable = ModelManager.isQwen3ASRBundled
        Task {
            let mgr = SenseVoiceServerManager.shared
            serverRunning = await mgr.isRunning
            qwen3Running = await mgr.qwen3Port != nil
        }
    }

    private func toggleSenseVoice(_ enabled: Bool) {
        let selection = LocalASREngineSelection(
            senseVoiceEnabled: sensevoiceEnabled,
            qwen3Enabled: qwen3FinalEnabled
        ).settingSenseVoice(enabled, qwen3Available: hasQwen3ASR)
        guard selection.senseVoiceEnabled == enabled else { return }
        if selection.qwen3Enabled && !qwen3FinalEnabled {
            toggleQwen3(true)
        }
        sensevoiceEnabled = selection.senseVoiceEnabled
        serverRunning = enabled || qwen3Running
        if !enabled {
            #if HAS_SHERPA_ONNX
            SenseVoiceASRClient.releaseCachedModels()
            #endif
        }
    }

    private func toggleQwen3(_ enabled: Bool) {
        let selection = LocalASREngineSelection(
            senseVoiceEnabled: sensevoiceEnabled,
            qwen3Enabled: qwen3FinalEnabled
        ).settingQwen3(enabled)
        if selection.senseVoiceEnabled != sensevoiceEnabled {
            sensevoiceEnabled = selection.senseVoiceEnabled
            serverRunning = true
        }
        qwen3FinalEnabled = selection.qwen3Enabled
        qwen3Toggling = true
        qwen3StartError = nil
        Task {
            let mgr = SenseVoiceServerManager.shared
            if enabled {
                do {
                    try await mgr.startQwen3()
                    qwen3Running = await mgr.qwen3Port != nil
                } catch {
                    NSLog("[ASRSettings] Qwen3 start failed: %@", String(describing: error))
                    qwen3FinalEnabled = false
                    if !sensevoiceEnabled {
                        sensevoiceEnabled = true
                    }
                    qwen3StartError = String(describing: error)
                }
            } else {
                await mgr.stopQwen3()
                qwen3Running = false
            }
            qwen3Toggling = false
        }
    }

    private func testLocalModel() {
        testTask?.cancel()
        asrTestStatus = .testing
        testTask = Task {
            let mgr = SenseVoiceServerManager.shared
            guard !Task.isCancelled else { return }
            let start = ContinuousClock.now
            let engine = LocalASREngine.effective
            let qwen3Healthy: Bool
            var wrongModel = false
            if engine == .qwen3Large {
                // The single-model engine must be served by the installed 1.7B model.
                var health: SenseVoiceServerManager.Health?
                if let port = SenseVoiceServerManager.currentQwen3Port {
                    health = await SenseVoiceServerManager.health(port: port)
                }
                qwen3Healthy = SenseVoiceServerManager.healthMatches(
                    health, engine: engine, expectedLargeModelPath: Qwen3LargeModel.installedModelPath()
                )
                wrongModel = health != nil && !qwen3Healthy
            } else {
                qwen3Healthy = await mgr.isHealthy()
            }
            let latency = ContinuousClock.now - start
            guard !Task.isCancelled else { return }
            if qwen3Healthy {
                asrTestStatus = .success(latency)
                onTestSucceeded?(latency)
            } else if wrongModel {
                asrTestStatus = .failed(Qwen3LargeASRError.wrongModelLoaded.localizedDescription)
            } else {
                let q3Port = SenseVoiceServerManager.currentQwen3Port
                if q3Port == nil {
                    asrTestStatus = .failed(L("服务未启动", "No server running"))
                } else {
                    asrTestStatus = .failed(L("服务未就绪，请稍候重试", "Server not ready, try again"))
                }
            }
        }
    }

    // MARK: - Credential Loading & Save

    private func loadCredentials() {
        if let values = KeychainService.loadASRCredentials(for: provider) {
            asrCredentialValues = values
            savedASRValues = values
            hasStoredCredentials = true
        } else {
            var defaults: [String: String] = [:]
            let fields = ASRProviderRegistry.configType(for: provider)?.credentialFields ?? []
            for field in fields where !field.defaultValue.isEmpty {
                defaults[field.key] = field.defaultValue
            }
            asrCredentialValues = defaults
            savedASRValues = defaults
            hasStoredCredentials = false
        }
        syncCustomASRModeFields()
    }

    private func syncCustomASRModeFields() {
        var custom: Set<String> = []
        let fields = ASRProviderRegistry.configType(for: provider)?.credentialFields ?? []
        for field in fields where field.allowCustomInput && !field.options.isEmpty {
            let val = asrCredentialValues[field.key] ?? field.defaultValue
            if !val.isEmpty && !field.options.contains(where: { $0.value == val }) {
                custom.insert(field.key)
            }
        }
        customASRModeFields = custom
    }

    @discardableResult
    private func saveCredentials() -> Bool {
        let values = effectiveASRValues
        do {
            try KeychainService.saveASRCredentials(for: provider, values: values)
            savedASRValues = asrCredentialValues
            hasStoredCredentials = true
            asrTestStatus = .saved
            return true
        } catch {
            NSLog("[ASRProviderDetailView] Save failed: %@", String(describing: error))
            asrTestStatus = .failed(L("保存失败", "Save failed"))
            return false
        }
    }

    private func revertCredentials() {
        testTask?.cancel()
        asrCredentialValues = savedASRValues
        syncCustomASRModeFields()
        asrTestStatus = .idle
        didTestVolcanoModel1 = false
    }

    private func handleSetAsDefault() {
        guard !provider.isDeprecated else { return }
        guard hasASRCredentials else { return }
        if isDirty || (!isZeroCredentialProvider && !provider.isLocal && !hasStoredCredentials) {
            guard saveCredentials() else { return }
        }
        onSetAsDefault(provider)
    }

    // MARK: - Test Connection

    private func testASRConnection() {
        testTask?.cancel()
        asrTestStatus = .testing
        didTestVolcanoModel1 = false
        let testValues = effectiveASRValues
        let currentProvider = provider

        testTask = Task {
            if currentProvider == .volcano && (testValues["resourceId"] ?? "") == VolcanoASRConfig.resourceIdAuto {
                await testVolcanoWithAutoResource(baseValues: testValues)
                return
            }
            do {
                guard let configType = ASRProviderRegistry.configType(for: currentProvider),
                      let config = configType.init(credentials: testValues),
                      ASRProviderRegistry.entry(for: currentProvider)?.isAvailable == true
                else {
                    guard !Task.isCancelled else { return }
                    asrTestStatus = .failed(L("不支持", "Unsupported"))
                    return
                }
                let start = ContinuousClock.now
                try await ASRProviderRegistry.validateCredentials(
                    for: currentProvider,
                    config: config,
                    options: currentASRRequestOptions(enablePunc: false)
                )
                let latency = ContinuousClock.now - start
                guard !Task.isCancelled else { return }
                asrTestStatus = .success(latency)
                onTestSucceeded?(latency)
            } catch {
                guard !Task.isCancelled else { return }
                asrTestStatus = .failed(Self.describeConnectionError(error))
            }
        }
    }

    private func testVolcanoWithAutoResource(baseValues: [String: String]) async {
        let options = currentASRRequestOptions(enablePunc: false)
        let candidates = [
            (VolcanoASRConfig.resourceIdSeedASR, "2.0"),
            (VolcanoASRConfig.resourceIdBigASR, "1.0"),
        ]
        var failures: [String] = []

        for (resourceId, version) in candidates {
            guard !Task.isCancelled, effectiveASRValues == baseValues else { return }
            var values = baseValues
            values["resourceId"] = resourceId
            guard let config = VolcanoASRConfig(credentials: values) else {
                asrTestStatus = .failed(L("请检查鉴权凭证", "Check your credentials"))
                return
            }
            do {
                let start = ContinuousClock.now
                try await ASRProviderRegistry.validateCredentials(for: .volcano, config: config, options: options)
                guard !Task.isCancelled, effectiveASRValues == baseValues else { return }
                let latency = ContinuousClock.now - start
                asrCredentialValues["resolvedResourceId"] = resourceId
                asrTestStatus = .success(latency)
                onTestSucceeded?(latency)
                if resourceId == VolcanoASRConfig.resourceIdBigASR {
                    didTestVolcanoModel1 = true
                }
                return
            } catch {
                guard !Task.isCancelled, effectiveASRValues == baseValues else { return }
                let reason = Self.describeConnectionError(error)
                failures.append(L("模型 \(version) — \(reason)", "Model \(version) — \(reason)"))
            }
        }

        asrTestStatus = .failed(failures.joined(separator: "\n"))
    }

    private static func describeConnectionError(_ error: Error) -> String {
        if let localized = (error as? LocalizedError)?.errorDescription, !localized.isEmpty {
            return localized
        }
        if let volc = error as? VolcASRError, case .serverRejected(_, let message) = volc {
            return message ?? L("服务器拒绝连接", "Server rejected")
        }
        if let volc = error as? VolcProtocolError, case .serverError(let code, let message) = volc {
            let desc = message ?? L("服务器错误", "Server error")
            return code.map { "\(desc) (\($0))" } ?? desc
        }
        if let urlError = error as? URLError {
            if let response = (urlError as NSError).userInfo["NSErrorFailingURLResponseKey"] as? HTTPURLResponse {
                return httpStatusMessage(statusCode: response.statusCode)
            }
            switch urlError.code {
            case .notConnectedToInternet: return L("网络未连接", "No internet")
            case .timedOut: return L("连接超时", "Timed out")
            case .cannotFindHost, .cannotConnectToHost: return L("无法连接服务器", "Cannot reach server")
            case .badServerResponse:
                return L("服务器响应异常，请检查鉴权凭证是否正确", "Bad server response — check your credentials")
            default: return urlError.localizedDescription
            }
        }
        return L("连接失败", "Connection failed") + ": " + error.localizedDescription
    }

    private static func httpStatusMessage(statusCode: Int) -> String {
        switch statusCode {
        case 401:
            return L("鉴权凭证无效或已禁用", "Invalid or disabled credentials") + " (HTTP 401)"
        case 403:
            return L("鉴权凭证无权限访问该服务", "Credentials not authorized for this service") + " (HTTP 403)"
        case 429:
            return L("请求过于频繁", "Too many requests") + " (HTTP 429)"
        default:
            let reason = HTTPURLResponse.localizedString(forStatusCode: statusCode)
            return L("服务器拒绝连接", "Server rejected connection") + " (HTTP \(statusCode): \(reason))"
        }
    }

    private func currentASRRequestOptions(enablePunc: Bool) -> ASRRequestOptions {
        ASRRequestOptions(
            enablePunc: enablePunc,
            hotwords: HotwordStorage.load(),
            boostingTableID: ASRBiasSettingsStorage.boostingTableID(for: provider),
            bypassProxy: ProxyBypassMode.current.bypassASR
        )
    }
}
