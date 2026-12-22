import TestBootstrap
import XCTest

/// The whole suite has to run unattended: a keychain window stops it, and every
/// other app on the Mac, until somebody clicks it away.
final class KeychainIsolationTests: XCTestCase {

    /// `TestBootstrap` turns them off when the test bundle loads. An access that
    /// would need one fails instead.
    func testSystemCannotShowKeychainWindows() {
        XCTAssertFalse(type4me_keychain_prompts_allowed())
    }
}
