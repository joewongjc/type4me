import Foundation
import Observation

/// "Remove it for me" asks before it removes anything.
@MainActor
@Observable
final class AccessibilityGrantRemoval {
    enum Phase { case idle, asking, removing, failed }

    private(set) var phase = Phase.idle
    var isAsking: Bool { phase == .asking || phase == .removing }

    func ask() {
        if phase != .removing { phase = .asking }
    }

    func cancel() {
        if phase == .asking { phase = .idle }
    }

    func confirm(_ remove: () async -> Bool) async {
        guard phase == .asking else { return }
        phase = .removing
        phase = await remove() ? .idle : .failed
    }

    static func warning(affectsAnotherCopy: Bool) -> String {
        affectsAnotherCopy
            ? L("另一份也会失去授权，不能撤回", "The other copy loses access too. This can't be undone")
            : L("删掉后不能撤回", "This can't be undone")
    }
}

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
