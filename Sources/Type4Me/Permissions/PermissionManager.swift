import AVFoundation
import Cocoa
import Speech

// The actual value of kAXTrustedCheckOptionPrompt.
// Accessed as a literal to avoid Swift 6 concurrency errors
// (kAXTrustedCheckOptionPrompt is an unmanaged global var).
private let axTrustedCheckOptionPrompt = "AXTrustedCheckOptionPrompt"

/// How far Accessibility access reaches. Type4Me needs all apps.
enum AccessibilityAccess: Equatable, Sendable {
    /// Also reported when "Choose Apps" was picked without choosing any app.
    case none
    /// macOS 27.3 and later: the user picked "Choose Apps" and chose some.
    case someApps
    case allApps
}

enum PermissionManager {

    // MARK: - Microphone

    static var hasMicrophonePermission: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    static func requestMicrophonePermission() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        default:
            return false
        }
    }

    // MARK: - Speech Recognition

    static var hasSpeechRecognitionPermission: Bool {
        SFSpeechRecognizer.authorizationStatus() == .authorized
    }

    static func requestSpeechRecognitionPermission() async -> Bool {
        let status = SFSpeechRecognizer.authorizationStatus()
        switch status {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { newStatus in
                    continuation.resume(returning: newStatus == .authorized)
                }
            }
        default:
            return false
        }
    }

    // MARK: - Accessibility

    /// Whether the app may control all apps.
    static var hasAccessibilityPermission: Bool {
        accessibilityAccess() == .allApps
    }

    /// Since macOS 27.3 the plain check may also be true for an app that was
    /// allowed to control only some apps, so all apps are asked about separately.
    static func accessibilityAccess(
        allAppsOption: [String: String]? = allAppsOption,
        isTrusted: ([String: Any]) -> Bool = { AXIsProcessTrustedWithOptions($0 as CFDictionary) }
    ) -> AccessibilityAccess {
        let options: [String: Any] = [axTrustedCheckOptionPrompt: false]
        guard isTrusted(options) else { return .none }
        // Before 27.3 access always covers all apps.
        guard let allAppsOption else { return .allApps }
        return isTrusted(options.merging(allAppsOption) { $1 }) ? .allApps : .someApps
    }

    /// Asks about all apps; nil before macOS 27.3. The constants are looked up
    /// while running because older SDKs, which can still build Type4Me, lack them.
    static let allAppsOption: [String: String]? = {
        guard let key = constant("kAXTrustedCheckOptionTargetBundleIdentifier"),
              let allApps = constant("kAXTrustedCheckTargetAllApplications")
        else { return nil }
        return [key: allApps]
    }()

    static func constant(_ symbol: String) -> String? {
        guard let handle = dlopen(nil, RTLD_NOW), let address = dlsym(handle, symbol) else { return nil }
        return address.assumingMemoryBound(to: CFString?.self).pointee as String?
    }

    static func promptAccessibilityPermission() {
        AXIsProcessTrustedWithOptions(
            [axTrustedCheckOptionPrompt: true] as CFDictionary
        )
    }

    static func openAccessibilitySettings() {
        if let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        ) {
            NSWorkspace.shared.open(url)
        }
    }

    static func printPermissionStatus() {
        print("[Permissions] Microphone: \(hasMicrophonePermission ? "granted" : "NOT granted")")
        print("[Permissions] Speech Recognition: \(hasSpeechRecognitionPermission ? "granted" : "NOT granted")")
        print("[Permissions] Accessibility: \(hasAccessibilityPermission ? "granted" : "NOT granted")")
    }
}
