import Foundation
import Security
import Type4MeTransferCore

/// Everything the keyboard needs to dictate without the app: a copy of the
/// active services and the vocabulary. The app writes it, and only while
/// "Record in Keyboard" is on and the user has agreed to these services.
struct KeyboardSetup: Codable, Equatable {
    var asr: Type4MeTransferPayload.Endpoint
    var llm: Type4MeTransferPayload.Endpoint?
    var hotwords: [String] = []
    var snippets: [Type4MeTransferPayload.Snippet] = []
    var textOutput: Type4MeTransferPayload.TextOutput
    /// The per-install ID some services want, the same as in the app.
    var asrUID: String

    /// nil means the keyboard gets no copy, and loses the one it has.
    static func allowed(
        enabled: Bool, consented: Bool, asr: Type4MeTransferPayload.Endpoint?,
        build: (Type4MeTransferPayload.Endpoint) -> KeyboardSetup
    ) -> KeyboardSetup? {
        guard enabled, consented, let asr, PhoneASR.config(for: asr) != nil else { return nil }
        return build(asr)
    }

    func containsHotword(_ word: String) -> Bool {
        let key = word.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return hotwords.contains { $0.lowercased() == key }
    }
}

/// One Keychain item, so the keys never sit in a plain file. An App Group
/// also works as a Keychain access group, which is how the keyboard can read
/// it without another entitlement.
enum KeyboardSetupStore {
    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.type4me.ios.keyboard-setup",
            kSecAttrAccount as String: "setup",
            kSecAttrAccessGroup as String: SharedContainer.appGroupID,
        ]
    }

    static func load() -> KeyboardSetup? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            if status != errSecItemNotFound {
                SharedLog.add(L("读不到键盘的服务配置（\(status)）", "Couldn't read the keyboard's setup (\(status))"))
            }
            return nil
        }
        return try? JSONDecoder().decode(KeyboardSetup.self, from: data)
    }

    @discardableResult
    static func save(_ setup: KeyboardSetup) -> Bool {
        guard let data = try? JSONEncoder().encode(setup) else { return false }
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        if status != errSecSuccess {
            SharedLog.add(L("键盘的服务配置没存上（\(status)）", "Couldn't save the keyboard's setup (\(status))"))
        }
        return status == errSecSuccess
    }

    static func remove() {
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess, status != errSecItemNotFound {
            SharedLog.add(L("键盘的服务配置没删掉（\(status)）", "Couldn't delete the keyboard's setup (\(status))"))
        }
    }
}
