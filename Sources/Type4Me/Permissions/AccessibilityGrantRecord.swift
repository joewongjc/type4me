import Foundation
import Security

/// Remembers which code signature Accessibility was granted to.
///
/// macOS ties a grant to the app's designated requirement. When a build is
/// signed differently, System Settings keeps showing the old entry as allowed
/// while the app is refused, and nothing on screen explains why. Comparing the
/// signature that last had access with the current one tells that case apart
/// from access that was never given.
struct AccessibilityGrantRecord {
    static let key = "tf_accessibilityGrantRequirement"

    var defaults: UserDefaults = .standard
    var currentRequirement: String? = Self.designatedRequirement()

    func noteGranted() {
        guard let currentRequirement, defaults.string(forKey: Self.key) != currentRequirement else { return }
        defaults.set(currentRequirement, forKey: Self.key)
    }

    /// True when access was granted to a differently signed copy of this app.
    /// Meaningful only while access is missing.
    var isStale: Bool {
        guard let granted = defaults.string(forKey: Self.key), let currentRequirement else { return false }
        return granted != currentRequirement
    }

    func clear() {
        defaults.removeObject(forKey: Self.key)
    }

    private static func designatedRequirement() -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var requirement: SecRequirement?
        var text: CFString?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess, let requirement,
              SecRequirementCopyString(requirement, [], &text) == errSecSuccess
        else { return nil }
        return text as String?
    }
}
