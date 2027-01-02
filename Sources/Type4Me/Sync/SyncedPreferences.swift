import Foundation

/// Which preferences follow the user to every Mac.
///
/// Every `tf_` key has to be listed on one side or the other (a test scans the
/// sources), so adding a preference is a visible decision about whether it syncs.
enum SyncedPreferences {
    static let synced: Set<String> = [
        // Recording and shortcuts
        "tf_startSound", "tf_volumeReduction", "tf_micKeepAlive", "tf_allowCrossModeFinish",
        "tf_escapeCancelsRecording", "tf_spaceChordToleranceEnabled", "tf_defaultHotkeyStyle", "tf_doubleTapInterval",
        "tf_modifierPrefixTriggerDelay", "tf_manualInputHotkeyV2", "tf_pasteLastResultHotkey",
        "tf_quickModeAutoReturn", "tf_reviseRuntimeEnabled", "tf_askAnythingHistoryEnabled",
        "tf_autoCorrectionLearningEnabled", "tf_cppJiebaExperimentEnabled", "tf_saveASRSamples",
        // Text output
        "tf_clipboardOutputPolicy", "tf_cjkSpacingMode", "tf_stripTrailingPunctuation", "tf_useCornerQuotes",
        // Models
        "tf_selectedASRProvider", "tf_selectedLLMProvider", "tf_disableThinking",
        "tf_disableThinking_openrouter", "tf_llmPostProcessTimeout", "tf_asrBiasSettings", "tf_volcRecognitionProfile",
        "tf_volcTuning", "tf_bypassProxy", "tf_pricingAutoSync",
        // Appearance
        "tf_language", "tf_settingsTheme", "tf_showDockIcon", "tf_visualStyle", "tf_recordingTheme",
        "tf_recordingIndicatorStyle", "tf_recordingGlassEdgeFade", "tf_recordingGlassFloorOpacity",
        "tf_recordingGlassKeepsActive", "tf_recordingGlassRimStrength", "tf_recordingGlassShadowStrength",
        "tf_recordingGlassStyle", "tf_recordingGlassTint", "tf_recordingGlassUsesClear",
        "tf_floatingBarPlacement", "tf_showLiveTranscript", "tf_showRecordingModeName",
        "tf_showRecordingModelName", "tf_showRecordingProviderName", "tf_showCancelButton",
        "tf_showFinishButton", "tf_showTooltips", "tf_hoverTranscriptPreview", "tf_homeHideContent",
        "tf_homeGrowthRange",
        "tf_homeModesExpanded",
    ]

    /// Shortcuts that hold a single key. A Mac that has one keeps it when it joins
    /// a vault where it is not set.
    static let shortcuts: Set<String> = ["tf_manualInputHotkeyV2", "tf_pasteLastResultHotkey"]

    static let localOnly: Set<String> = [
        // Hardware and system registration of this Mac
        "tf_selectedMicrophoneUID", "tf_backupMicrophoneUID", "tf_microphonePreferenceMode",
        "tf_microphonePriorityEntries", "tf_microphonePriorityOrder", "tf_microphoneSelectionMode",
        "tf_selectedSpeakerUID", "tf_audioPreparedCaptureSession", "tf_savedSystemVolume",
        "tf_savedSystemVolumeTransaction", "tf_launchAtLogin", "tf_didInitialLoginItemSetup",
        "tf_accessibilityGrantRequirement",
        // Local models installed on this Mac
        "tf_sensevoiceEnabled", "tf_qwen3FinalEnabled", "tf_qwen3SpeculativeEnabled", "tf_selectedStreamingModel",
        "tf_localASREngine",
        // State, counters and one-time migrations
        "tf_hasCompletedSetup", "tf_lastSelectedModeID", "tf_lastDataBackupAt", "tf_lastPricingSync",
        "tf_lastSeenVersion", "tf_lastUpdateCheck", "tf_availableUpdates", "tf_asrUsageSeconds", "tf_asrUID",
        "tf_appearancePreviewBackdrop", "tf_recordingVisualStyleSchemaVersion", "tf_agentModeSeeded",
        "tf_snippetExampleSeeded", "tf_hotwords_migrated_to_file_v2", "tf_snippets_migrated_to_file_v2",
        "tf_intelliSenseSettingsMigratedV1", "tf_reviseSettingsMigratedV1", "tf_shortTextExemptionMigrated",
        "tf_migratedFromTypeFlow", "tf_llm_usage_backfill_completed", "tf_volcBoostingTableID",
        "tf_volcBuiltinVersion", "tf_volcHotwordsDirty", "tf_credentialsDidChange",
        // Superseded keys, read only to migrate them
        "tf_hotwords", "tf_snippets", "tf_preserveClipboard", "tf_preserveCJKLatinSpacing",
        "tf_shortTextExemption", "tf_enableSpeculativeLLM", "tf_appKey", "tf_accessKey", "tf_resourceId",
        "tf_llmApiKey", "tf_llmBaseURL", "tf_llmEndpointId", "tf_llmModel", "tf_asr_stepfun_unusedStandardKey",
        // Archived subscription edition
        "tf_app_edition", "tf_use_cloud", "tf_lastBYOKProvider", "tf_cloud_email",
        "tf_cloud_free_chars_remaining", "tf_cloud_jwt", "tf_cloud_login_method", "tf_cloud_quota_fetched",
        "tf_cloud_region", "tf_cloud_region_override", "tf_cloud_user_id", "tf_cloud_username",
        // Sync itself
        "tf_syncEnabled", "tf_syncCredentials", "tf_syncVaultID",
    ]
}

/// A preference that was never set is synced as "unset", so joining a vault
/// really reproduces the other Mac instead of mixing in leftovers from this one.
struct SyncPreferencesSource: SyncSource, @unchecked Sendable {
    let collection = "preference"
    var defaults: UserDefaults = .standard
    var keys: Set<String> = SyncedPreferences.synced
    /// Return false to refuse a value this Mac cannot use.
    var accepts: @Sendable (String, Any?) -> Bool = { _, _ in true }
    var onApplied: @Sendable @MainActor (Set<String>) -> Void = { _ in }

    var isSetting: Bool { true }
    var mergesOnJoin: Bool { true }

    func joining(kept: Data, other: Data, id: String) -> Data? {
        guard SyncedPreferences.shortcuts.contains(id), let kept = Self.decode(kept), kept.value == nil
        else { return nil }
        return other
    }

    func isUnset(_ data: Data) -> Bool {
        guard let decoded = Self.decode(data) else { return false }
        return decoded.value == nil
    }

    func load(full: Bool) async throws -> SyncLoad {
        var items: [String: Data] = [:]
        for key in keys { items[key] = try Self.encode(defaults.object(forKey: key)) }
        return SyncLoad(items: items)
    }

    @MainActor
    func apply(puts: [String: Data], deletes: Set<String>) async throws {
        var changed = Set<String>()
        for (key, data) in puts where keys.contains(key) {
            guard let decoded = Self.decode(data), accepts(key, decoded.value) else { continue }
            if let value = decoded.value {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
            changed.insert(key)
        }
        if !changed.isEmpty { onApplied(changed) }
    }

    /// Property list XML keeps Bool, Int, Double and Data apart, which JSON does not.
    static func encode(_ value: Any?) throws -> Data {
        guard let value else { return try SyncJSON.canonical(["unset": true]) }
        let plist = try PropertyListSerialization.data(fromPropertyList: [value], format: .xml, options: 0)
        return try SyncJSON.canonical(["plist": String(decoding: plist, as: UTF8.self)])
    }

    static func decode(_ data: Data) -> (value: Any?, Void)? {
        guard let object = try? SyncJSON.object(data) as? [String: Any] else { return nil }
        if object["unset"] as? Bool == true { return (nil, ()) }
        guard let text = object["plist"] as? String,
              let array = try? PropertyListSerialization.propertyList(
                  from: Data(text.utf8), format: nil
              ) as? [Any], let value = array.first
        else { return nil }
        return (value, ())
    }
}

/// Provider credentials, API keys included. They only leave the Keychain to be
/// sealed with a key that is itself only in iCloud Keychain.
struct SyncCredentialsSource: SyncSource {
    let collection = "credential"
    var read: @Sendable () throws -> KeychainService.SyncedCredentials = {
        try KeychainService.credentialsForSync()
    }
    var write: @Sendable (KeychainService.SyncedCredential, String) throws -> Void = {
        try KeychainService.applySyncedCredential($0, storageKey: $1)
    }

    var isSetting: Bool { true }
    var isSecret: Bool { true }

    func load(full: Bool) async throws -> SyncLoad {
        let current = try read()
        var load = SyncLoad(items: try current.byStorageKey.mapValues {
            try SyncJSON.canonical(["plain": $0.plain, "secure": $0.secure])
        })
        load.sourceMissing = current.isFileMissing
        return load
    }

    func apply(puts: [String: Data], deletes: Set<String>) async throws {
        for (key, data) in puts {
            guard let object = try? SyncJSON.object(data) as? [String: [String: String]] else { continue }
            try write(.init(plain: object["plain"] ?? [:], secure: object["secure"] ?? [:]), key)
        }
        for key in deletes { try write(.init(plain: [:], secure: [:]), key) }
    }
}
