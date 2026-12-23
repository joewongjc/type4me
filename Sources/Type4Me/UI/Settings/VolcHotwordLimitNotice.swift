import SwiftUI

/// One line on the Vocabulary page when Volcano is the recognition service and
/// some hotwords are over its limit. Takes no space otherwise.
struct VolcHotwordLimitNotice: View {

    let hotwords: [String]

    // Observed so the line follows a change made elsewhere while it is on screen,
    // including one that arrives from another Mac.
    @AppStorage("tf_language") private var language = AppLanguage.systemDefault
    @AppStorage(KeychainService.selectedASRProviderKey) private var storedProvider: String?
    @AppStorage(VolcRecognitionProfileStore.key) private var storedProfile: Data?
    @AppStorage("tf_asrBiasSettings") private var storedBias: Data?

    var body: some View {
        let _ = (language, storedProvider, storedProfile, storedBias)
        if let message = Self.message(
            hotwords: hotwords,
            provider: KeychainService.selectedASRProvider,
            boostingTableID: ASRBiasSettingsStorage.load().boostingTableID,
            twoPass: VolcTuningStorage.load().enableNonstream
        ) {
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(TF.settingsTextSecondary)
                .padding(.horizontal, 12)
        }
    }

    /// `nil` when every hotword is used, or when Volcano's direct limit does not apply.
    static func message(
        hotwords: [String],
        provider: ASRProvider,
        boostingTableID: String?,
        twoPass: Bool
    ) -> String? {
        guard provider == .volcano, !VolcProtocol.usesBoostingTable(boostingTableID) else { return nil }
        let inline = VolcProtocol.inlineHotwords(hotwords, twoPass: twoPass)
        guard inline.dropped > 0 else { return nil }
        switch inline.limit {
        case .words(let limit):
            let grouped = limit.formatted(.number.locale(Locale(identifier: "en_US")))
            return L(
                "火山最多用前 \(limit) 条，\(inline.dropped) 条未生效",
                "Volcengine uses the first \(grouped); \(inline.dropped) not used"
            )
        case .tokens:
            return L(
                "二遍识别已关闭，仅 \(inline.words.count) 条生效",
                "Two-pass is off; only \(inline.words.count) in use"
            )
        }
    }
}
