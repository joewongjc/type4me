import Foundation
import Security

/// The keychain calls Type4Me makes. All of them go through `current`, so the
/// tests never touch the user's keychain.
struct SecItemStore: Sendable {
    var copyMatching: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
    var add: @Sendable (CFDictionary) -> OSStatus
    var update: @Sendable (CFDictionary, CFDictionary) -> OSStatus
    var delete: @Sendable (CFDictionary) -> OSStatus
    #if DEBUG
    /// Lets the tests check that they are not using the system keychain.
    var isInMemory = false
    #endif

    static let system = SecItemStore(
        copyMatching: { SecItemCopyMatching($0, $1) },
        add: { SecItemAdd($0, nil) },
        update: { SecItemUpdate($0, $1) },
        delete: { SecItemDelete($0) }
    )

    #if DEBUG
    /// Only tests replace this, to run against the system keychain.
    nonisolated(unsafe) static var current = AppDataLocation.isRunningTests ? inMemory() : system
    #else
    static let current = system
    #endif
}

#if DEBUG
extension SecItemStore {
    /// Behaves like the system for the queries Type4Me makes: generic passwords
    /// found by service and account. `SystemKeychainTests` checks that it does.
    static func inMemory() -> SecItemStore {
        let items = InMemoryItems()
        return SecItemStore(
            copyMatching: { query, result in
                items.access(query, closedStatus: errSecItemNotFound) { data, query in
                    guard let found = data else { return errSecItemNotFound }
                    if query[kSecReturnData as String] as? Bool == true { result?.pointee = found as CFData }
                    return errSecSuccess
                }
            },
            add: { query in
                items.access(query) { data, query in
                    guard data == nil else { return errSecDuplicateItem }
                    data = query[kSecValueData as String] as? Data ?? Data()
                    return errSecSuccess
                }
            },
            update: { query, changes in
                items.access(query) { data, _ in
                    guard data != nil else { return errSecItemNotFound }
                    if let new = (changes as? [String: Any])?[kSecValueData as String] as? Data { data = new }
                    return errSecSuccess
                }
            },
            delete: { query in
                items.access(query) { data, _ in
                    guard data != nil else { return errSecItemNotFound }
                    data = nil
                    return errSecSuccess
                }
            },
            isInMemory: true
        )
    }

    private final class InMemoryItems: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [[String]: Data] = [:]

        /// `closedStatus` is what the system answers without an entitlement.
        func access(_ query: CFDictionary, closedStatus: OSStatus = errSecMissingEntitlement, _ body: (inout Data?, [String: Any]) -> OSStatus) -> OSStatus {
            guard let query = query as? [String: Any],
                  query[kSecClass as String] as? String == kSecClassGenericPassword as String,
                  let service = query[kSecAttrService as String] as? String,
                  let account = query[kSecAttrAccount as String] as? String
            else { return errSecParam }
            // iCloud Keychain is closed to a test process, which has no entitlement.
            if query[kSecUseDataProtectionKeychain as String] as? Bool == true { return closedStatus }
            return lock.withLock { body(&items[[service, account]], query) }
        }
    }
}
#endif
