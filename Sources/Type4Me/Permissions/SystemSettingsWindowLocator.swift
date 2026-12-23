import AppKit
import CoreGraphics

/// Locates the System Settings / System Preferences main window on screen so
/// the drag-to-authorize overlay can pin itself to the bottom edge of that
/// window and follow it if the user moves or resizes it.
///
/// Uses only the public `CGWindowListCopyWindowInfo` API (window bounds only,
/// no Screen Recording required) and `NSRunningApplication` for bundle-ID
/// lookup. Matching by bundle ID rather than process name is critical —
/// macOS returns the *localized* owner name here (e.g. "系统设置" in zh-CN),
/// so a hardcoded English name list matches nothing in non-English locales.
enum SystemSettingsWindowLocator {

    /// Bundle identifier for System Settings / System Preferences. This hasn't
    /// changed across the macOS 12 → 13 rename.
    private static let systemSettingsBundleID = "com.apple.systempreferences"

    /// Processes that draw password and Touch ID prompts outside System Settings.
    private static let authenticationBundleIDs: Set<String> = [
        "com.apple.SecurityAgent", "com.apple.LocalAuthenticationRemoteService",
    ]

    /// Find the primary window of System Settings, returning its bounds in
    /// the AppKit coordinate space (origin at the bottom-left of the main
    /// display, matching `NSWindow.frame`).
    static func findMainWindowFrame() -> NSRect? {
        snapshot().mainFrame
    }

    static func snapshot() -> SystemSettingsSnapshot {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID)
            as? [[String: Any]] else {
            return SystemSettingsSnapshot()
        }

        var bundleIDs: [pid_t: String] = [:]
        var windows: [(id: CGWindowID, frame: CGRect)] = []
        var prompts: Set<CGWindowID> = []
        for entry in rawList {
            guard let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  let number = entry[kCGWindowNumber as String] as? CGWindowID
            else { continue }
            let bundleID = bundleIDs[pid]
                ?? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
            bundleIDs[pid] = bundleID

            if bundleID == systemSettingsBundleID {
                // Layer 0 is a normal window; menus and popovers sit above it.
                if entry[kCGWindowLayer as String] as? Int == 0,
                   let bounds = entry[kCGWindowBounds as String] as? [String: CGFloat],
                   let rect = rectFromBoundsDict(bounds) {
                    windows.append((number, rect))
                }
            } else if authenticationBundleIDs.contains(bundleID) {
                prompts.insert(number)
            }
        }

        let (main, sheet) = classify(windows.map(\.frame))
        if let main {
            prompts.formUnion(windows.filter { isPasswordPrompt($0.frame, over: main) }.map(\.id))
        }
        return SystemSettingsSnapshot(
            mainFrame: main.map(convertCGWindowRectToAppKit),
            sheet: sheet,
            authenticationPrompts: prompts
        )
    }

    /// Tells the main window from its sheets by size. On macOS 27.4 both sheets
    /// are 540 points wide and centred on the main window; the scope choice is
    /// about 300 tall, the list of warnings fills the height available to it.
    static func classify(_ windows: [CGRect]) -> (main: CGRect?, sheet: SystemSettingsSnapshot.Sheet?) {
        // The width decides: the warnings can be taller than the main window.
        guard let main = windows
            .filter({ $0.width >= 400 && $0.height >= 300 })
            .max(by: { $0.width < $1.width })
        else { return (nil, nil) }

        let sheet = windows.first {
            $0 != main
                && abs($0.midX - main.midX) < 4
                && (480...600).contains($0.width)
                && $0.height >= 200
        }
        return (main, sheet.map { $0.height < 420 ? .scopeChoice : .warnings })
    }

    /// System Settings draws the password prompt for a grant itself: 260 by 370
    /// points on macOS 27.4, centred like the sheets but much narrower.
    static func isPasswordPrompt(_ window: CGRect, over main: CGRect) -> Bool {
        abs(window.midX - main.midX) < 4
            && (200..<400).contains(window.width)
            && (200..<480).contains(window.height)
    }

    /// `kCGWindowBounds` returns a `CFDictionary` with `X/Y/Width/Height`.
    private static func rectFromBoundsDict(_ dict: [String: CGFloat]) -> CGRect? {
        guard
            let x = dict["X"],
            let y = dict["Y"],
            let width = dict["Width"],
            let height = dict["Height"]
        else {
            return nil
        }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// Core Graphics window coordinates place (0,0) at the top-left of the
    /// primary display, with Y increasing downward. AppKit's `NSWindow.frame`
    /// places (0,0) at the bottom-left of the primary display, with Y
    /// increasing upward. Flip across the primary display height.
    private static func convertCGWindowRectToAppKit(_ cgRect: CGRect) -> NSRect {
        guard let primary = NSScreen.screens.first else {
            return cgRect
        }
        let primaryHeight = primary.frame.height
        let flippedY = primaryHeight - cgRect.origin.y - cgRect.height
        return NSRect(
            x: cgRect.origin.x,
            y: flippedY,
            width: cgRect.width,
            height: cgRect.height
        )
    }
}
