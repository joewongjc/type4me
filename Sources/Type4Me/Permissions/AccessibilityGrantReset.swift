import Foundation

/// Removes this app's own entry from the Accessibility list with Apple's
/// `tccutil`, the same as selecting it in System Settings and clicking −.
enum AccessibilityGrantReset {

    /// The second service holds the "Choose Apps" selections of macOS 27.3 and
    /// later; older versions do not know it.
    private static let services = ["Accessibility", "AccessibilityPerTarget"]

    /// Returns whether the entry is gone. Does nothing while this copy has
    /// access. macOS keeps one entry per bundle ID, so a differently signed copy
    /// can still depend on it; the guide says so before asking to confirm.
    static func removeOwnEntry() async -> Bool {
        guard !PermissionManager.hasAccessibilityPermission,
              let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty
        else { return false }
        return await Task.detached(priority: .userInitiated) {
            // `tccutil reset <service>` without a bundle ID would clear every
            // app, hence the check above.
            let results = services.map { reset(service: $0, bundleID: bundleID) }
            return results[0]
        }.value
    }

    private static func reset(service: String, bundleID: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        process.arguments = ["reset", service, bundleID]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}
