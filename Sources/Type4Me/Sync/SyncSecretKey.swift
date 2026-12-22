import CryptoKit
import Foundation
import Security

/// The key that API keys are sealed with before they are written to the sync
/// folder. It travels through iCloud Keychain, which is end-to-end encrypted, and
/// never touches the folder, so a copy of the folder does not reveal them.
enum SyncSecretKey {
    enum Lookup: Equatable {
        case found(SymmetricKey)
        /// iCloud Keychain has not delivered it, or is turned off on one of the Macs.
        case missing
        /// This copy of the app is not signed for iCloud Keychain.
        case unsupported

        var key: SymmetricKey? {
            if case .found(let key) = self { key } else { nil }
        }
    }

    private static let service = "com.type4me.sync"

    private static func query(_ vaultID: String) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: vaultID,
            kSecAttrSynchronizable: true,
            kSecUseDataProtectionKeychain: true,
        ]
    }

    static func load(vaultID: String) -> Lookup {
        var query = query(vaultID)
        query[kSecReturnData] = true
        var result: CFTypeRef?
        let status = SecItemStore.current.copyMatching(query as CFDictionary, &result)
        if status == errSecMissingEntitlement { return .unsupported }
        guard status == errSecSuccess, let data = result as? Data, data.count == 32 else { return .missing }
        return .found(SymmetricKey(data: data))
    }

    /// Only the Mac that sets up the vault does this. The others wait for the key
    /// to arrive: a second one would lock them out of what the first has sealed.
    static func create(vaultID: String) throws -> Lookup {
        let key = SymmetricKey(size: .bits256)
        var item = query(vaultID)
        item[kSecValueData] = key.withUnsafeBytes { Data($0) }
        item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
        item[kSecAttrLabel] = "Type4Me Sync"
        switch SecItemStore.current.add(item as CFDictionary) {
        case errSecSuccess: return .found(key)
        case errSecMissingEntitlement: return .unsupported
        case let status:
            DebugFileLogger.log("sync: storing the secret key failed: \(status)")
            throw SyncError.keychainUnavailable
        }
    }

    static func delete(vaultID: String) {
        _ = SecItemStore.current.delete(query(vaultID) as CFDictionary)
    }

    // MARK: - Sealing

    /// `context` is authenticated, so a sealed value only opens as the record it
    /// was written for.
    static func seal(_ plaintext: Data, key: SymmetricKey, context: String) throws -> String {
        let box = try AES.GCM.seal(plaintext, using: key, authenticating: Data(context.utf8))
        guard let combined = box.combined else { throw SyncError.corruptData("seal") }
        return combined.base64EncodedString()
    }

    static func open(_ sealed: String, key: SymmetricKey, context: String) throws -> Data {
        guard let combined = Data(base64Encoded: sealed) else { throw SyncError.corruptData("seal") }
        return try AES.GCM.open(
            AES.GCM.SealedBox(combined: combined), using: key, authenticating: Data(context.utf8)
        )
    }
}
