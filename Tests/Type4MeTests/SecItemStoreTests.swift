import Security
import XCTest
@testable import Type4Me

/// What Type4Me relies on the keychain for. Runs against the in-memory store here
/// and against the system in `SystemKeychainTests`, so the two cannot drift apart.
class SecItemStoreTests: XCTestCase {
    /// Items of its own, which this process may read without asking anyone.
    private let service = "com.type4me.tests.contract.\(UUID().uuidString)"
    private let key = "contract-\(UUID().uuidString)"
    private var original: SecItemStore!

    func makeStore() throws -> SecItemStore { .inMemory() }

    override func setUpWithError() throws {
        let store = try makeStore()
        original = SecItemStore.current
        SecItemStore.current = store
    }

    override func tearDown() {
        guard original != nil else { return }
        for account in ["a", "b"] { _ = SecItemStore.current.delete(query(account)) }
        KeychainService.delete(key: key)
        SecItemStore.current = original
        original = nil
    }

    func testItemLifecycle() {
        let store = SecItemStore.current
        XCTAssertEqual(read("a").status, errSecItemNotFound)
        XCTAssertEqual(store.update(query("a"), value("1")), errSecItemNotFound)
        XCTAssertEqual(store.delete(query("a")), errSecItemNotFound)

        XCTAssertEqual(store.add(query("a", adding: "1")), errSecSuccess)
        XCTAssertEqual(store.add(query("a", adding: "2")), errSecDuplicateItem)
        XCTAssertEqual(read("a").value, "1")

        XCTAssertEqual(store.update(query("a"), value("3")), errSecSuccess)
        XCTAssertEqual(read("a").value, "3")
        XCTAssertEqual(store.copyMatching(query("a"), nil), errSecSuccess)

        XCTAssertEqual(store.delete(query("a")), errSecSuccess)
        XCTAssertEqual(read("a").status, errSecItemNotFound)
    }

    func testAccountsAreSeparate() {
        XCTAssertEqual(SecItemStore.current.add(query("a", adding: "1")), errSecSuccess)
        XCTAssertEqual(read("b").status, errSecItemNotFound)
        XCTAssertEqual(SecItemStore.current.add(query("b", adding: "2")), errSecSuccess)
        XCTAssertEqual(SecItemStore.current.delete(query("a")), errSecSuccess)
        XCTAssertEqual(read("b").value, "2")
    }

    func testKeychainServiceSavesOverwritesAndDeletes() throws {
        XCTAssertNil(KeychainService.load(key: key))
        try KeychainService.save(key: key, value: "old")
        try KeychainService.save(key: key, value: "新 🔑")
        XCTAssertEqual(KeychainService.load(key: key), "新 🔑")
        XCTAssertTrue(KeychainService.delete(key: key))
        XCTAssertNil(KeychainService.load(key: key))
        XCTAssertTrue(KeychainService.delete(key: key), "Deleting nothing is fine")
    }

    /// Test processes have no iCloud Keychain entitlement. The system says so
    /// when they write; a lookup just finds nothing.
    func testICloudKeychainIsClosed() throws {
        let vaultID = UUID().uuidString
        XCTAssertEqual(SyncSecretKey.load(vaultID: vaultID), .missing)
        XCTAssertEqual(try SyncSecretKey.create(vaultID: vaultID), .unsupported)
    }

    private func query(_ account: String, adding value: String? = nil) -> CFDictionary {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if let value { query[kSecValueData as String] = Data(value.utf8) }
        return query as CFDictionary
    }

    private func value(_ value: String) -> CFDictionary {
        [kSecValueData as String: Data(value.utf8)] as CFDictionary
    }

    private func read(_ account: String) -> (status: OSStatus, value: String?) {
        var query = query(account) as! [String: Any]
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemStore.current.copyMatching(query as CFDictionary, &result)
        return (status, (result as? Data).map { String(decoding: $0, as: UTF8.self) })
    }
}

/// The same expectations against the login keychain. Off by default: they leave
/// the test process, and need the keychain to be unlocked.
///
///     TYPE4ME_SYSTEM_KEYCHAIN_TESTS=1 swift test --filter SystemKeychainTests
final class SystemKeychainTests: SecItemStoreTests {
    override func makeStore() throws -> SecItemStore {
        guard ProcessInfo.processInfo.environment["TYPE4ME_SYSTEM_KEYCHAIN_TESTS"] == "1" else {
            throw XCTSkip("Set TYPE4ME_SYSTEM_KEYCHAIN_TESTS=1 to use the login keychain")
        }
        return .system
    }
}
