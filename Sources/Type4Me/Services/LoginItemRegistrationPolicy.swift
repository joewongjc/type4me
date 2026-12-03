import Foundation
import ServiceManagement

enum LoginItemRegistrationPolicy {
    static var supportsCurrentProcess: Bool {
        #if TYPE4ME_DEV_BUILD
        return false
        #else
        supportsRegistration(
            bundleURL: Bundle.main.bundleURL,
            bundleIdentifier: Bundle.main.bundleIdentifier,
            executableURL: Bundle.main.executableURL
        )
        #endif
    }

    static func prepareForLaunch() {
        #if TYPE4ME_DEV_BUILD
        let status = SMAppService.mainApp.status
        if status == .enabled || status == .requiresApproval {
            do {
                try SMAppService.mainApp.unregister()
            } catch {
                NSLog("[LoginItem] Failed to remove developer login item: %@", String(describing: error))
            }
        }
        UserDefaults.standard.set(true, forKey: "tf_didInitialLoginItemSetup")
        UserDefaults.standard.set(false, forKey: "tf_launchAtLogin")
        #endif
    }

    static func supportsRegistration(
        bundleURL: URL,
        bundleIdentifier: String?,
        executableURL: URL?
    ) -> Bool {
        guard bundleURL.pathExtension.caseInsensitiveCompare("app") == .orderedSame,
              let bundleIdentifier = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bundleIdentifier.isEmpty,
              let executableURL
        else {
            return false
        }

        let executableDirectory = bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("MacOS", isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let executable = executableURL.standardizedFileURL.resolvingSymlinksInPath()
        return executable.deletingLastPathComponent() == executableDirectory
    }
}
