import TestBootstrap
import XCTest
@testable import Type4Me

/// The whole suite has to run unattended: a keychain window stops it, and every
/// other app on the Mac, until somebody clicks it away.
final class KeychainIsolationTests: XCTestCase {

    /// `TestBootstrap` turns them off when the test bundle loads. An access that
    /// slips past the in-memory store then fails instead of opening a window.
    func testSystemCannotShowKeychainWindows() {
        XCTAssertFalse(type4me_keychain_prompts_allowed())
    }

    func testCredentialsAreKeptInMemory() throws {
        XCTAssertTrue(AppDataLocation.isRunningTests)
        // Checked first, so that a wrong default fails here without saving anything.
        guard SecItemStore.current.isInMemory else {
            return XCTFail("Tests must use the in-memory store by default, not the login keychain")
        }
        let account = "isolation-\(UUID().uuidString)"
        try KeychainService.save(key: account, value: "secret")
        XCTAssertEqual(KeychainService.load(key: account), "secret")

        let original = SecItemStore.current
        defer { SecItemStore.current = original }
        SecItemStore.current = .inMemory()
        XCTAssertNil(KeychainService.load(key: account), "The value must not be anywhere else")
    }

    func testSourcesReachTheKeychainOnlyThroughTheStore() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        // Turning the system's windows off is not an access.
        let direct = #"\b(SecItem(CopyMatching|Add|Update|Delete)|SecKeychain(?!SetUserInteractionAllowed\()\w+)\("#
        var offenders: [String] = []
        var scanned = 0
        for case let file as URL in files where file.pathExtension == "swift" {
            // CloudSubscription is archived and not compiled.
            if file.lastPathComponent == "SecItemStore.swift" || file.path.contains("/CloudSubscription/") { continue }
            scanned += 1
            let source = try String(contentsOf: file, encoding: .utf8)
            if source.range(of: direct, options: .regularExpression) != nil { offenders.append(file.lastPathComponent) }
        }
        XCTAssertGreaterThan(scanned, 100)
        XCTAssertEqual(offenders, [], "Use SecItemStore.current, or tests will reach the user's keychain")
    }
}
