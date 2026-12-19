import Foundation
import Security

enum KeychainService {

    private static let lock = NSLock()
    private static var cachedCredentials: [String: Any]?

    #if DEBUG
    private static let runningUnderXCTest: Bool = {
        let process = ProcessInfo.processInfo
        let processName = process.processName.lowercased()
        return process.environment["XCTestConfigurationFilePath"] != nil
            || processName == "xctest"
            || processName.hasSuffix("packagetests")
            || (CommandLine.arguments.first?.contains(".xctest") == true)
    }()
    private static let keychainScalarService = runningUnderXCTest
        ? "com.type4me.tests.scalar"
        : "com.type4me.scalar"
    private static let keychainGroupedService = runningUnderXCTest
        ? "com.type4me.tests.grouped"
        : "com.type4me.grouped"
    private static let credentialsDirectoryName = AppDataLocation.profileDirectoryName

    /// Exposed internally so tests can fail fast instead of ever touching the
    /// production credential namespace or Application Support file.
    static var isUsingTestStorage: Bool { runningUnderXCTest }
    #else
    private static let keychainScalarService = "com.type4me.scalar"
    private static let keychainGroupedService = "com.type4me.grouped"
    private static let credentialsDirectoryName = AppDataLocation.profileDirectoryName

    /// Release builds contain no XCTest routing and always use production storage.
    static var isUsingTestStorage: Bool { false }
    #endif

    static var credentialsFileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent(credentialsDirectoryName, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("credentials.json")
    }

    // MARK: - Core read/write (now supports nested objects)

    /// Load without acquiring lock — caller must hold `lock`.
    private static func _loadAllUnlocked() -> [String: Any] {
        if let cached = cachedCredentials { return cached }
        guard let data = try? Data(contentsOf: credentialsFileURL),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        cachedCredentials = dict
        return dict
    }

    /// Thread-safe load.
    private static func loadAll() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return _loadAllUnlocked()
    }

    #if DEBUG
    /// Test seam: makes the next credentials-file write fail.
    nonisolated(unsafe) static var failNextCredentialsFileSaveForTesting = false
    #endif

    private static func saveAll(_ dict: [String: Any]) throws {
        #if DEBUG
        if failNextCredentialsFileSaveForTesting {
            failNextCredentialsFileSaveForTesting = false
            throw CocoaError(.fileWriteUnknown)
        }
        #endif
        let data = try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys])
        try data.write(to: credentialsFileURL, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: credentialsFileURL.path
        )
    }

    // MARK: - Scalar key-value (for LLM keys and misc)

    static func save(key: String, value: String) throws {
        try saveSecureString(value, service: keychainScalarService, account: key)
    }

    static func load(key: String) -> String? {
        loadSecureString(service: keychainScalarService, account: key)
    }

    @discardableResult
    static func delete(key: String) -> Bool {
        deleteSecureValue(service: keychainScalarService, account: key)
    }

    // MARK: - Selected ASR Provider (UserDefaults)

    static let selectedProviderKey = "tf_selectedASRProvider"
    static let selectedASRProviderKey = selectedProviderKey

    static var selectedASRProvider: ASRProvider {
        get {
            guard let raw = UserDefaults.standard.string(forKey: selectedProviderKey),
                  let provider = ASRProvider(rawValue: raw)
            else { return .volcano }
            return provider
        }
        set {
            guard !newValue.isDeprecated else { return }
            let previous = selectedASRProvider
            UserDefaults.standard.set(newValue.rawValue, forKey: selectedProviderKey)
            guard previous != newValue else { return }
            NotificationCenter.default.post(name: .asrProviderDidChange, object: newValue)
            NotificationCenter.default.post(name: .credentialsDidChange, object: nil)
        }
    }

    #if HAS_CLOUD_SUBSCRIPTION
    // MARK: - Last BYOK Provider (for edition switching)

    private static let lastBYOKProviderKey = "tf_lastBYOKProvider"

    static var lastBYOKProvider: ASRProvider {
        get {
            guard let raw = UserDefaults.standard.string(forKey: lastBYOKProviderKey),
                  let provider = ASRProvider(rawValue: raw)
            else { return .volcano }
            return provider
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: lastBYOKProviderKey)
        }
    }
    #endif

    // MARK: - ASR Credentials (provider-aware)

    private static func asrStorageKey(for provider: ASRProvider) -> String {
        "tf_asr_\(provider.rawValue)"
    }

    static func saveASRCredentials(for provider: ASRProvider, values: [String: String]) throws {
        lock.lock()
        do {
            var dict = _loadAllUnlocked()
            let storageKey = asrStorageKey(for: provider)
            let split = splitCredentials(values, using: ASRProviderRegistry.configType(for: provider)?.credentialFields ?? [])
            if split.secure.isEmpty {
                _ = deleteSecureValue(service: keychainGroupedService, account: storageKey)
            } else {
                try saveSecureValues(split.secure, account: storageKey)
            }
            if split.plaintext.isEmpty {
                dict.removeValue(forKey: storageKey)
            } else {
                dict[storageKey] = split.plaintext
            }
            try saveAll(dict)
            cachedCredentials = dict
            lock.unlock()
        } catch {
            lock.unlock()
            throw error
        }
        NotificationCenter.default.post(name: .credentialsDidChange, object: nil)
    }

    static func loadASRCredentials(for provider: ASRProvider) -> [String: String]? {
        let dict = loadAll()
        let storageKey = asrStorageKey(for: provider)
        let plaintext = stringDictionary(dict[storageKey])
        let secure = loadSecureValues(account: storageKey)
        let merged = plaintext.merging(secure) { _, secure in secure }
        let legacy = provider == .volcano ? legacyVolcanoASRCredentials(in: dict) : [:]
        let compatible = compatibleASRCredentials(for: provider, stored: merged, legacy: legacy)
        return compatible.isEmpty ? nil : compatible
    }

    /// Reads one non-secure value from the cached credentials file without touching the Keychain.
    /// Safe to call while rendering lists.
    static func loadASRPlaintextValue(for provider: ASRProvider, key: String) -> String? {
        let value = stringDictionary(loadAll()[asrStorageKey(for: provider)])[key]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }

    static func loadASRConfig(for provider: ASRProvider) -> (any ASRProviderConfig)? {
        guard let configType = ASRProviderRegistry.configType(for: provider) else {
            return nil
        }

        if let values = loadASRCredentials(for: provider) {
            return configType.init(credentials: values)
        }

        // Fallback: build config from default field values (e.g. Apple ASR needs no API key)
        let defaultValues: [String: String] = Dictionary(
            uniqueKeysWithValues: configType.credentialFields.compactMap { field in
                guard !field.defaultValue.isEmpty else { return nil }
                return (field.key, field.defaultValue)
            }
        )

        if defaultValues.isEmpty && configType.credentialFields.isEmpty {
            return configType.init(credentials: [:])
        }

        return configType.init(credentials: defaultValues)
    }

    /// Load config for the currently selected provider.
    static func loadSelectedASRConfig() -> (any ASRProviderConfig)? {
        loadASRConfig(for: selectedASRProvider)
    }

    // MARK: - Legacy ASR convenience (volcano-specific, kept for migration)

    static func loadASRConfig() -> VolcanoASRConfig? {
        loadASRConfig(for: .volcano) as? VolcanoASRConfig
    }

    // MARK: - Selected LLM Provider (UserDefaults)

    static let selectedLLMProviderKey = "tf_selectedLLMProvider"

    static var selectedLLMProvider: LLMProvider {
        get {
            guard let raw = UserDefaults.standard.string(forKey: selectedLLMProviderKey),
                  let provider = LLMProvider(rawValue: raw)
            else { return .doubao }
            return provider
        }
        set {
            let previous = selectedLLMProvider
            UserDefaults.standard.set(newValue.rawValue, forKey: selectedLLMProviderKey)
            guard previous != newValue else { return }
            NotificationCenter.default.post(name: .credentialsDidChange, object: nil)
        }
    }

    // MARK: - LLM Credentials (provider-aware)

    private static func llmStorageKey(for provider: LLMProvider) -> String {
        "tf_llm_\(provider.rawValue)"
    }

    static func saveLLMCredentials(for provider: LLMProvider, values: [String: String]) throws {
        lock.lock()
        do {
            var dict = _loadAllUnlocked()
            let storageKey = llmStorageKey(for: provider)
            if provider == .magpie {
                _ = deleteSecureValue(service: keychainGroupedService, account: storageKey)
                var plaintext: [String: String] = [:]
                if let model = values["model"]?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
                    plaintext["model"] = model
                }
                if plaintext.isEmpty {
                    dict.removeValue(forKey: storageKey)
                } else {
                    dict[storageKey] = plaintext
                }
                try saveAll(dict)
                cachedCredentials = dict
                lock.unlock()
                NotificationCenter.default.post(name: .credentialsDidChange, object: nil)
                return
            }
            let split = splitCredentials(values, using: LLMProviderRegistry.configType(for: provider)?.credentialFields ?? [])
            if split.secure.isEmpty {
                _ = deleteSecureValue(service: keychainGroupedService, account: storageKey)
            } else {
                try saveSecureValues(split.secure, account: storageKey)
            }
            if split.plaintext.isEmpty {
                dict.removeValue(forKey: storageKey)
            } else {
                dict[storageKey] = split.plaintext
            }
            try saveAll(dict)
            cachedCredentials = dict
            lock.unlock()
        } catch {
            lock.unlock()
            throw error
        }
        NotificationCenter.default.post(name: .credentialsDidChange, object: nil)
    }

    static func loadLLMCredentials(for provider: LLMProvider) -> [String: String]? {
        if provider == .magpie {
            let dict = loadAll()
            let storageKey = llmStorageKey(for: provider)
            let stored = stringDictionary(dict[storageKey])
            return MagpieConnectionResolver.credentials(storedPlaintext: stored)
        }
        let dict = loadAll()
        let storageKey = llmStorageKey(for: provider)
        let plaintext = stringDictionary(dict[storageKey])
        let secure = loadSecureValues(account: storageKey)
        let merged = plaintext.merging(secure) { _, secure in secure }
        let legacy = provider == .doubao ? legacyDoubaoLLMCredentials(in: dict) : [:]
        let compatible = compatibleLLMCredentials(for: provider, stored: merged, legacy: legacy)
        return compatible.isEmpty ? nil : compatible
    }

    static func loadLLMProviderConfig(for provider: LLMProvider) -> (any LLMProviderConfig)? {
        guard let configType = LLMProviderRegistry.configType(for: provider) else { return nil }
        if let values = loadLLMCredentials(for: provider) {
            return configType.init(credentials: values)
        }
        if provider == .codexCLI {
            let defaultModel = LLMProvider.codexCLI.modelOptions.first?.value ?? "gpt-6-luna"
            return configType.init(credentials: ["model": defaultModel])
        }
        return nil
    }

    /// Load config for the currently selected LLM provider.
    static func loadSelectedLLMConfig() -> (any LLMProviderConfig)? {
        loadLLMProviderConfig(for: selectedLLMProvider)
    }

    // MARK: - LLM Config convenience (backward compat)

    static func saveLLMCredentials(apiKey: String, model: String, baseURL: String = "") throws {
        try saveLLMCredentials(for: .doubao, values: [
            "apiKey": apiKey, "model": model, "baseURL": baseURL,
        ])
    }

    /// Load LLMConfig for the currently selected provider.
    static func loadLLMConfig() -> LLMConfig? {
        guard let config = loadSelectedLLMConfig() else { return nil }
        return config.toLLMConfig()
    }

    // MARK: - ASR Usage Tracking (local)

    private static let asrUsageKey = "tf_asrUsageSeconds"

    /// Total ASR usage in seconds (local estimate).
    static var asrUsageSeconds: Double {
        get { UserDefaults.standard.double(forKey: asrUsageKey) }
        set { UserDefaults.standard.set(newValue, forKey: asrUsageKey) }
    }

    /// Add seconds from a completed ASR session.
    static func addASRUsage(seconds: Double) {
        asrUsageSeconds += seconds
    }

    // MARK: - Migration (call once at app launch)

    /// Migrate legacy flat keys to provider-grouped format,
    /// move Application Support directory, and migrate UserDefaults from old bundle ID.
    static func migrateIfNeeded() {
        migrateAppSupportDirectory()
        migrateUserDefaults()
        migrateStoredCredentials()
    }

    static func migrateStoredCredentials() {
        lock.lock()
        defer { lock.unlock() }
        let dict = _loadAllUnlocked()

        var migrated = false
        var mutableDict = dict
        var legacyExternalKeysToClean = Set<String>()

        // Migrate ASR: tf_appKey/tf_accessKey/tf_resourceId → tf_asr_volcano
        let legacyASRKeys = ["tf_appKey", "tf_accessKey", "tf_resourceId"]
        let legacyASR = legacyVolcanoASRCredentials(in: dict)
        if !legacyASR.isEmpty {
            let storageKey = asrStorageKey(for: .volcano)
            let current = stringDictionary(mutableDict[storageKey])
            let repaired = compatibleASRCredentials(for: .volcano, stored: current, legacy: legacyASR)
            if repaired != current {
                mutableDict[storageKey] = repaired
                migrated = true
                NSLog("[KeychainService] Migrated legacy ASR credentials to tf_asr_volcano")
            }
            migrated = removeLegacyFileKeys(legacyASRKeys, from: &mutableDict) || migrated
            legacyExternalKeysToClean.formUnion(legacyASRKeys)
        }

        // Migrate mistakenly stored Bailian ASR credentials from tf_asr_aliyun → tf_asr_bailian
        if let aliyunValues = dict[asrStorageKey(for: .aliyun)] as? [String: String],
           let apiKey = aliyunValues["apiKey"], !apiKey.isEmpty,
           dict[asrStorageKey(for: .bailian)] == nil {
            mutableDict[asrStorageKey(for: .bailian)] = aliyunValues
            mutableDict.removeValue(forKey: asrStorageKey(for: .aliyun))
            if selectedASRProvider == .aliyun {
                selectedASRProvider = .bailian
            }
            migrated = true
            NSLog("[KeychainService] Migrated Bailian ASR credentials from tf_asr_aliyun → tf_asr_bailian")
        }

        let finishStepFunMigration = migrateStepFunBatchProvider(in: &mutableDict)
        migrated = finishStepFunMigration != nil || migrated

        // Migrate LLM: tf_llmApiKey/tf_llmModel/tf_llmEndpointId/tf_llmBaseURL → tf_llm_doubao
        let legacyLLMKeys = ["tf_llmApiKey", "tf_llmModel", "tf_llmEndpointId", "tf_llmBaseURL"]
        let legacyLLM = legacyDoubaoLLMCredentials(in: dict)
        if !legacyLLM.isEmpty {
            let storageKey = llmStorageKey(for: .doubao)
            let current = stringDictionary(mutableDict[storageKey])
            let repaired = compatibleLLMCredentials(for: .doubao, stored: current, legacy: legacyLLM)
            if repaired != current {
                mutableDict[storageKey] = repaired
                migrated = true
                NSLog("[KeychainService] Migrated flat LLM keys to tf_llm_doubao")
            }
            migrated = removeLegacyFileKeys(legacyLLMKeys, from: &mutableDict) || migrated
            legacyExternalKeysToClean.formUnion(legacyLLMKeys)
        }

        // Migrate MiniMax CN: api.minimax.chat → api.minimaxi.com (old domain was incorrect)
        let minimaxCNKey = llmStorageKey(for: .minimaxCN)
        if var minimaxCreds = mutableDict[minimaxCNKey] as? [String: String],
           let baseURL = minimaxCreds["baseURL"],
           baseURL.contains("api.minimax.chat") {
            minimaxCreds["baseURL"] = baseURL.replacingOccurrences(
                of: "api.minimax.chat", with: "api.minimaxi.com"
            )
            mutableDict[minimaxCNKey] = minimaxCreds
            migrated = true
            NSLog("[KeychainService] Migrated MiniMax CN base URL: api.minimax.chat → api.minimaxi.com")
        }

        let defaultsRepaired = repairCredentialDefaults(in: &mutableDict)
        let secureFieldsMigrated = migrateSecureCredentialGroups(in: &mutableDict)

        if migrated || defaultsRepaired || secureFieldsMigrated {
            do {
                try saveAll(mutableDict)
                cachedCredentials = mutableDict
                cleanLegacyExternalCredentialSources(legacyExternalKeysToClean)
                finishStepFunMigration?()
            } catch {
                NSLog("[KeychainService] Failed to persist credential migration: %@", error.localizedDescription)
            }
        } else {
            cleanLegacyExternalCredentialSources(legacyExternalKeysToClean)
        }
    }

    /// StepFun used to be two providers (`stepfun` realtime, `stepfunBatch` batch). Fold the batch
    /// credentials into `stepfun` as its batch recognition mode. A Step Plan key moves to
    /// `stepPlanApiKey` so it never overwrites the standard realtime key.
    static let legacyStepFunBatchRawValue = "stepfunBatch"
    /// Backup for the standard key not chosen when realtime and batch used different keys.
    /// Nothing reads it automatically; it only prevents silently deleting a credential.
    static let stepFunUnusedStandardKeyAccount = "tf_asr_stepfun_unusedStandardKey"

    /// Prepares the merge in `dict` and returns the irreversible steps (switching the selected
    /// provider, deleting the legacy Keychain item) to run only after `dict` has been saved.
    /// Returns nil when there is nothing to migrate or a Keychain write failed, so the next
    /// launch retries with the legacy data intact.
    private static func migrateStepFunBatchProvider(in dict: inout [String: Any]) -> (() -> Void)? {
        let legacyStorageKey = "tf_asr_\(legacyStepFunBatchRawValue)"
        let defaults = UserDefaults.standard
        let wasSelected = defaults.string(forKey: selectedProviderKey) == legacyStepFunBatchRawValue
        let wasLastBYOK = defaults.string(forKey: "tf_lastBYOKProvider") == legacyStepFunBatchRawValue
        let legacyPlaintext = stringDictionary(dict[legacyStorageKey])
        let legacySecure = loadSecureValues(account: legacyStorageKey)

        // Write UserDefaults directly: posting provider-change notifications while `lock` is held
        // could re-enter KeychainService.
        let switchSelection = {
            if wasSelected { defaults.set(ASRProvider.stepfun.rawValue, forKey: selectedProviderKey) }
            if wasLastBYOK { defaults.set(ASRProvider.stepfun.rawValue, forKey: "tf_lastBYOKProvider") }
        }
        guard !legacyPlaintext.isEmpty || !legacySecure.isEmpty else {
            return wasSelected || wasLastBYOK ? switchSelection : nil
        }

        let storageKey = asrStorageKey(for: .stepfun)
        var plaintext = stringDictionary(dict[storageKey])
        var secure = loadSecureValues(account: storageKey)
        let existingAPIKey = secure["apiKey"] ?? plaintext["apiKey"] ?? ""

        // Before the merge, a missing access mode meant Step Plan.
        let accessMode = legacyPlaintext["accessMode"].flatMap(StepFunBatchAccessMode.init(rawValue:)) ?? .stepPlan
        let legacyAPIKey = (legacySecure["apiKey"] ?? legacyPlaintext["apiKey"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if (secure["apiKey"] ?? "").isEmpty, let plainKey = plaintext["apiKey"], !plainKey.isEmpty {
            secure["apiKey"] = plainKey
        }
        // Two different standard keys: the setup in use keeps its key; the other one is backed up.
        var unusedStandardKey: String?
        if !legacyAPIKey.isEmpty {
            switch accessMode {
            case .stepPlan:
                if (secure["stepPlanApiKey"] ?? "").isEmpty { secure["stepPlanApiKey"] = legacyAPIKey }
            case .standard:
                if existingAPIKey.isEmpty {
                    secure["apiKey"] = legacyAPIKey
                } else if existingAPIKey != legacyAPIKey {
                    unusedStandardKey = wasSelected ? existingAPIKey : legacyAPIKey
                    if wasSelected { secure["apiKey"] = legacyAPIKey }
                }
            }
        }
        plaintext.removeValue(forKey: "apiKey")
        plaintext["accessMode"] = accessMode.rawValue
        // Keep the batch setup active for users who chose it or had no realtime key.
        if wasSelected || existingAPIKey.isEmpty {
            plaintext[ASRRecognitionMode.credentialKey] = ASRRecognitionMode.batch.rawValue
        }

        do {
            // Back up first: if this fails nothing has been changed yet.
            if let unusedStandardKey {
                try saveSecureValues(["apiKey": unusedStandardKey], account: stepFunUnusedStandardKeyAccount)
            }
            if !secure.isEmpty {
                try saveSecureValues(secure, account: storageKey)
            }
        } catch {
            NSLog("[KeychainService] StepFun batch migration deferred; Keychain write failed: %@", error.localizedDescription)
            return nil
        }
        dict[storageKey] = plaintext
        dict.removeValue(forKey: legacyStorageKey)

        return {
            switchSelection()
            _ = deleteSecureValue(service: keychainGroupedService, account: legacyStorageKey)
            if unusedStandardKey != nil {
                NSLog("[KeychainService] StepFun standard keys differed; backed up the unused one in %@", stepFunUnusedStandardKeyAccount)
            }
            NSLog("[KeychainService] Merged tf_asr_stepfunBatch into tf_asr_stepfun")
        }
    }

    #if DEBUG
    /// Test seam: stores credentials under a storage key that no longer maps to an `ASRProvider`.
    static func seedLegacyASRCredentialsForTesting(
        storageKey: String,
        plaintext: [String: String],
        secure: [String: String]
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        var dict = _loadAllUnlocked()
        if plaintext.isEmpty {
            dict.removeValue(forKey: storageKey)
        } else {
            dict[storageKey] = plaintext
        }
        if secure.isEmpty {
            _ = deleteSecureValue(service: keychainGroupedService, account: storageKey)
        } else {
            try saveSecureValues(secure, account: storageKey)
        }
        try saveAll(dict)
        cachedCredentials = dict
    }

    static func loadSecureValuesForTesting(account: String) -> [String: String] {
        loadSecureValues(account: account)
    }

    static func deleteSecureValuesForTesting(account: String) {
        _ = deleteSecureValue(service: keychainGroupedService, account: account)
    }

    static func hasStoredCredentialsForTesting(storageKey: String) -> Bool {
        loadAll()[storageKey] != nil || !loadSecureValues(account: storageKey).isEmpty
    }
    #endif

    private static func removeLegacyFileKeys(_ keys: [String], from dict: inout [String: Any]) -> Bool {
        var changed = false
        for key in keys {
            if dict.removeValue(forKey: key) != nil {
                changed = true
            }
        }
        return changed
    }

    private static func cleanLegacyExternalCredentialSources(_ keys: Set<String>) {
        guard !keys.isEmpty else { return }
        for key in keys {
            UserDefaults.standard.removeObject(forKey: key)
            _ = deleteSecureValue(service: keychainScalarService, account: key)
        }
    }

    // MARK: - Keychain helpers

    private static func keychainQuery(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private static func saveSecureString(_ value: String, service: String, account: String) throws {
        guard let data = value.data(using: .utf8) else {
            throw KeychainError.invalidEncoding
        }
        try saveSecureData(data, service: service, account: account)
    }

    private static func loadSecureString(service: String, account: String) -> String? {
        guard let data = loadSecureData(service: service, account: account) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func saveSecureValues(_ values: [String: String], account: String) throws {
        let data = try JSONSerialization.data(withJSONObject: values, options: [.sortedKeys])
        try saveSecureData(data, service: keychainGroupedService, account: account)
    }

    private static func loadSecureValues(account: String) -> [String: String] {
        guard let data = loadSecureData(service: keychainGroupedService, account: account),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: String]
        else {
            return [:]
        }
        return object
    }

    // MARK: - Sync

    struct SyncedCredential: Equatable, Sendable {
        var plain: [String: String]
        var secure: [String: String]
    }

    struct SyncedCredentials: Sendable {
        var byStorageKey: [String: SyncedCredential]
        var isFileMissing: Bool
    }

    /// Providers that only make sense on the Mac they run on: bundled models
    /// (their credentials are local paths) and the local Magpie gateway.
    private static let syncableStorageKeys: [String] =
        ASRProvider.allCases.filter { ![.sherpa, .apple].contains($0) }.map(asrStorageKey(for:))
        + LLMProvider.allCases.filter { !["localQwen", "magpie"].contains($0.rawValue) }.map(llmStorageKey(for:))

    /// Throws when the Keychain cannot be read (a locked Mac, for example).
    /// Everywhere else that reads as "no key", but sync would pass it on and
    /// erase the key on the user's other Macs.
    static func credentialsForSync() throws -> SyncedCredentials {
        lock.lock()
        defer { lock.unlock() }
        let dict = _loadAllUnlocked()
        var result: [String: SyncedCredential] = [:]
        for key in syncableStorageKeys {
            let credential = SyncedCredential(
                plain: stringDictionary(dict[key]),
                secure: try loadSecureValuesOrThrow(account: key)
            )
            if !credential.plain.isEmpty || !credential.secure.isEmpty { result[key] = credential }
        }
        return SyncedCredentials(
            byStorageKey: result,
            isFileMissing: !FileManager.default.fileExists(atPath: credentialsFileURL.path)
        )
    }

    /// Stores both halves as sent. Going through `saveASRCredentials` would put a
    /// secret this build does not know about into the plaintext file.
    static func applySyncedCredential(_ credential: SyncedCredential, storageKey: String) throws {
        guard syncableStorageKeys.contains(storageKey) else { return }
        do {
            lock.lock()
            defer { lock.unlock() }
            var dict = _loadAllUnlocked()
            if credential.secure.isEmpty {
                _ = deleteSecureValue(service: keychainGroupedService, account: storageKey)
            } else if try loadSecureValuesOrThrow(account: storageKey) != credential.secure {
                try saveSecureValues(credential.secure, account: storageKey)
            }
            dict[storageKey] = credential.plain.isEmpty ? nil : credential.plain
            try saveAll(dict)
            cachedCredentials = dict
        }
        NotificationCenter.default.post(name: .credentialsDidChange, object: nil)
    }

    private static func loadSecureValuesOrThrow(account: String) throws -> [String: String] {
        var query = keychainQuery(service: keychainGroupedService, account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        switch SecItemCopyMatching(query as CFDictionary, &result) {
        case errSecSuccess:
            guard let data = result as? Data,
                  let values = try JSONSerialization.jsonObject(with: data) as? [String: String]
            else { throw KeychainError.invalidEncoding }
            return values
        case errSecItemNotFound:
            return [:]
        case let status:
            throw KeychainError.readFailed(status)
        }
    }

    private static func saveSecureData(_ data: Data, service: String, account: String) throws {
        let query = keychainQuery(service: service, account: account)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked,
        ]

        let status = SecItemCopyMatching(query as CFDictionary, nil)
        switch status {
        case errSecSuccess:
            let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            guard updateStatus == errSecSuccess else {
                throw KeychainError.saveFailed(updateStatus)
            }
        case errSecItemNotFound:
            var addQuery = query
            addQuery.merge(attributes) { _, new in new }
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw KeychainError.saveFailed(addStatus)
            }
        default:
            throw KeychainError.saveFailed(status)
        }
    }

    private static func loadSecureData(service: String, account: String) -> Data? {
        var query = keychainQuery(service: service, account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    @discardableResult
    private static func deleteSecureValue(service: String, account: String) -> Bool {
        let status = SecItemDelete(keychainQuery(service: service, account: account) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    // MARK: - Secure field splitting

    private static func splitCredentials(
        _ values: [String: String],
        using fields: [CredentialField]
    ) -> (plaintext: [String: String], secure: [String: String]) {
        let secureKeys = Set(fields.filter(\.isSecure).map(\.key))
        guard !secureKeys.isEmpty else {
            return (values, [:])
        }

        var plaintext: [String: String] = [:]
        var secure: [String: String] = [:]

        for (key, value) in values {
            if secureKeys.contains(key) {
                if !value.isEmpty {
                    secure[key] = value
                }
            } else if !value.isEmpty {
                plaintext[key] = value
            }
        }
        return (plaintext, secure)
    }

    static func compatibleASRCredentials(
        for provider: ASRProvider,
        stored: [String: String],
        legacy: [String: String] = [:]
    ) -> [String: String] {
        let fields = ASRProviderRegistry.configType(for: provider)?.credentialFields ?? []
        var values = compatibleCredentialValues(
            stored: stored,
            legacy: legacy,
            fields: fields
        )
        if provider == .volcano, !values.isEmpty {
            if let explicitMode = stored["authMode"] ?? legacy["authMode"],
               explicitMode == VolcanoASRConfig.authModeAPIKey
                || explicitMode == VolcanoASRConfig.authModeLegacy {
                values["authMode"] = explicitMode
            } else {
                values.removeValue(forKey: "authMode")
                values["authMode"] = VolcanoASRConfig.inferredAuthMode(in: values)
            }
        }
        if provider == .mistral, !values.isEmpty {
            let explicitMode = (stored[ASRRecognitionMode.credentialKey] ?? legacy[ASRRecognitionMode.credentialKey])?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let storedModel = stored["model"] ?? legacy["model"]
            if explicitMode.isEmpty && MistralVoxtralModel.isLegacyBatchOnlyModel(storedModel) {
                values[ASRRecognitionMode.credentialKey] = ASRRecognitionMode.batch.rawValue
            }
            values["model"] = (MistralVoxtralModel.resolve(storedModel) ?? MistralASRConfig.defaultModel).rawValue
        }
        return values
    }

    static func compatibleLLMCredentials(
        for provider: LLMProvider,
        stored: [String: String],
        legacy: [String: String] = [:]
    ) -> [String: String] {
        let fields = LLMProviderRegistry.configType(for: provider)?.credentialFields ?? []
        return compatibleCredentialValues(stored: stored, legacy: legacy, fields: fields)
    }

    private static func compatibleCredentialValues(
        stored: [String: String],
        legacy: [String: String],
        fields: [CredentialField]
    ) -> [String: String] {
        var result: [String: String] = [:]
        mergeNonEmpty(legacy, into: &result)
        mergeNonEmpty(stored, into: &result)

        guard !result.isEmpty else { return [:] }
        for field in fields where !field.defaultValue.isEmpty {
            if result[field.key]?.isEmpty != false {
                result[field.key] = field.defaultValue
            }
        }
        return result
    }

    private static func mergeNonEmpty(_ values: [String: String], into result: inout [String: String]) {
        for (key, value) in values where !value.isEmpty {
            result[key] = value
        }
    }

    private static func stringDictionary(_ value: Any?) -> [String: String] {
        guard let dict = value as? [String: Any] else {
            return value as? [String: String] ?? [:]
        }
        var result: [String: String] = [:]
        for (key, value) in dict {
            if let string = value as? String {
                result[key] = string
            }
        }
        return result
    }

    private static func legacyVolcanoASRCredentials(in dict: [String: Any]) -> [String: String] {
        var values: [String: String] = [:]
        setLegacyValue("tf_appKey", as: "appKey", in: dict, values: &values)
        setLegacyValue("tf_accessKey", as: "accessKey", in: dict, values: &values)
        setLegacyValue("tf_resourceId", as: "resourceId", in: dict, values: &values)
        return values
    }

    private static func legacyDoubaoLLMCredentials(in dict: [String: Any]) -> [String: String] {
        var values: [String: String] = [:]
        setLegacyValue("tf_llmApiKey", as: "apiKey", in: dict, values: &values)
        if let model = legacyString("tf_llmModel", in: dict)
            ?? legacyString("tf_llmEndpointId", in: dict) {
            values["model"] = model
        }
        setLegacyValue("tf_llmBaseURL", as: "baseURL", in: dict, values: &values)
        return values
    }

    private static func setLegacyValue(
        _ legacyKey: String,
        as targetKey: String,
        in dict: [String: Any],
        values: inout [String: String]
    ) {
        if let value = legacyString(legacyKey, in: dict) {
            values[targetKey] = value
        }
    }

    private static func legacyString(_ key: String, in dict: [String: Any]) -> String? {
        let candidates = [
            dict[key] as? String,
            UserDefaults.standard.string(forKey: key),
            loadSecureString(service: keychainScalarService, account: key),
        ]
        return candidates.compactMap { value in
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed?.isEmpty == false ? trimmed : nil
        }.first
    }

    @discardableResult
    private static func repairCredentialDefaults(in dict: inout [String: Any]) -> Bool {
        var changed = false
        for provider in ASRProvider.allCases {
            let storageKey = asrStorageKey(for: provider)
            let current = stringDictionary(dict[storageKey])
            guard !current.isEmpty else { continue }
            let repaired = compatibleASRCredentials(for: provider, stored: current)
            if repaired != current {
                dict[storageKey] = repaired
                changed = true
            }
        }

        for provider in LLMProvider.allCases {
            let storageKey = llmStorageKey(for: provider)
            let current = stringDictionary(dict[storageKey])
            guard !current.isEmpty else { continue }
            let repaired = compatibleLLMCredentials(for: provider, stored: current)
            if repaired != current {
                dict[storageKey] = repaired
                changed = true
            }
        }
        return changed
    }

    @discardableResult
    private static func migrateSecureCredentialGroups(in dict: inout [String: Any]) -> Bool {
        var changed = false
        for provider in ASRProvider.allCases {
            changed = migrateSecureFields(
                in: &dict,
                storageKey: asrStorageKey(for: provider),
                fields: ASRProviderRegistry.configType(for: provider)?.credentialFields ?? []
            ) || changed
        }

        for provider in LLMProvider.allCases {
            changed = migrateSecureFields(
                in: &dict,
                storageKey: llmStorageKey(for: provider),
                fields: LLMProviderRegistry.configType(for: provider)?.credentialFields ?? []
            ) || changed
        }
        return changed
    }

    @discardableResult
    private static func migrateSecureFields(
        in dict: inout [String: Any],
        storageKey: String,
        fields: [CredentialField]
    ) -> Bool {
        guard let values = dict[storageKey] as? [String: String] else { return false }
        let split = splitCredentials(values, using: fields)
        guard split.plaintext.count != values.count || !split.secure.isEmpty else { return false }
        if !split.secure.isEmpty {
            try? saveSecureValues(split.secure, account: storageKey)
        }
        if split.plaintext.isEmpty {
            dict.removeValue(forKey: storageKey)
        } else {
            dict[storageKey] = split.plaintext
        }
        return true
    }

    // MARK: - Application Support Directory Migration

    /// Merge ~/Library/Application Support/TypeFlow/ files into Type4Me/ (one-time, from old project name).
    /// Uses file-level merge instead of directory rename, because other init code may create
    /// the new directory before this migration runs.
    private static func migrateAppSupportDirectory() {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let oldDir = appSupport.appendingPathComponent("TypeFlow", isDirectory: true)
        let newDir = appSupport.appendingPathComponent(AppDataLocation.profileDirectoryName, isDirectory: true)

        // Old directory must exist and contain real data (credentials.json is the marker)
        guard fm.fileExists(atPath: oldDir.appendingPathComponent("credentials.json").path) else { return }

        try? fm.createDirectory(at: newDir, withIntermediateDirectories: true)

        // Move each file from old → new, skipping files that already exist in new
        guard let contents = try? fm.contentsOfDirectory(atPath: oldDir.path) else { return }
        var movedCount = 0
        for item in contents {
            let src = oldDir.appendingPathComponent(item)
            let dst = newDir.appendingPathComponent(item)
            if !fm.fileExists(atPath: dst.path) {
                do {
                    try fm.moveItem(at: src, to: dst)
                    movedCount += 1
                } catch {
                    NSLog("[KeychainService] Failed to migrate %@: %@", item, error.localizedDescription)
                }
            }
        }

        if movedCount > 0 {
            NSLog("[KeychainService] Migrated %d files from TypeFlow → Type4Me", movedCount)
        }

        // Clean up old directory if empty
        if let remaining = try? fm.contentsOfDirectory(atPath: oldDir.path), remaining.isEmpty {
            try? fm.removeItem(at: oldDir)
        }
    }

    // MARK: - UserDefaults Migration (old bundle ID)

    /// Copy tf_ keys from old com.typeflow.app UserDefaults to current domain.
    /// One-time: skips if already migrated (marker key present).
    private static func migrateUserDefaults() {
        let marker = "tf_migratedFromTypeFlow"
        guard !UserDefaults.standard.bool(forKey: marker) else { return }

        guard let oldDefaults = UserDefaults(suiteName: "com.typeflow.app") else { return }
        let oldDict = oldDefaults.dictionaryRepresentation()
        let tfKeys = oldDict.keys.filter { $0.hasPrefix("tf_") }

        guard !tfKeys.isEmpty else {
            UserDefaults.standard.set(true, forKey: marker)
            return
        }

        var count = 0
        for key in tfKeys {
            // Don't overwrite if the new domain already has a value
            if UserDefaults.standard.object(forKey: key) == nil {
                UserDefaults.standard.set(oldDict[key], forKey: key)
                count += 1
            }
        }

        UserDefaults.standard.set(true, forKey: marker)
        if count > 0 {
            NSLog("[KeychainService] Migrated %d UserDefaults keys from com.typeflow.app", count)
        }
    }
}

enum KeychainError: Error {
    case invalidEncoding
    case saveFailed(OSStatus)
    case readFailed(OSStatus)
}
