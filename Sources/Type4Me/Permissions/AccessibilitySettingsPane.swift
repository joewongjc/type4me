import Foundation

/// What the Accessibility page of System Settings looks like on this macOS, in
/// the words System Settings itself uses.
///
/// Apple renamed the page twice during macOS 27 ("Accessibility" → "Device
/// Control and Data Access" → "System & App Protection Override" in 27.3) and
/// 27.3 also replaced the drag-and-switch list with a "+" menu and a
/// confirmation sheet. Instructions that quote the wrong button are worse than
/// none, so the labels are read from System Settings and only fall back to the
/// ones known at the time of writing.
struct AccessibilitySettingsPane: Equatable, Sendable {

    enum Layout: Equatable, Sendable {
        /// Up to macOS 27.2: apps can be dragged into the list and have a switch.
        case switchList
        /// macOS 27.3 and later: apps are added with "+" and confirmed one
        /// warning at a time. Drops are refused and requesting access shows no
        /// alert; it only lists the app under "Recently Requested".
        case protectionOverride
    }

    let layout: Layout
    /// Title of the page inside Privacy & Security.
    let title: String
    /// The choice Type4Me needs: control of the whole Mac.
    let overrideButton: String
    /// The choice beside it, which looks recommended but only covers hand-picked apps.
    let chooseAppsButton: String
    let confirmButton: String

    /// Constant while the app runs: macOS cannot be updated underneath it.
    static let current = load()

    // MARK: - Loading

    private static let tableURL = URL(
        fileURLWithPath: "/System/Library/ExtensionKit/Extensions/SecurityPrivacyExtension.appex"
            + "/Contents/Resources/Localizable.loctable"
    )

    private static func load() -> AccessibilitySettingsPane {
        let table = (try? Data(contentsOf: tableURL)).flatMap {
            try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
        }
        // System Settings follows its own language setting, then the Mac's.
        // Type4Me's interface language is a separate choice.
        let languages = CFPreferencesCopyAppValue(
            "AppleLanguages" as CFString,
            "com.apple.systempreferences" as CFString
        ) as? [String]
        return make(
            table: table,
            languages: languages ?? Locale.preferredLanguages,
            osVersion: ProcessInfo.processInfo.operatingSystemVersion
        )
    }

    static func make(
        table: [String: Any]?,
        languages: [String],
        osVersion: OperatingSystemVersion
    ) -> AccessibilitySettingsPane {
        let localizations = table.map { Array($0.keys) } ?? []
        let localization = Bundle.preferredLocalizations(from: localizations, forPreferences: languages).first
        let strings = localization.flatMap { table?[$0] as? [String: Any] } ?? [:]
        let english = table?["en"] as? [String: Any] ?? [:]
        let isChinese = languages.first?.hasPrefix("zh") == true

        func label(_ key: String, _ chinese: String, _ fallback: String) -> String {
            (strings[key] ?? english[key]) as? String ?? (isChinese ? chinese : fallback)
        }

        let hasOverrideFlow = strings["ACCESSIBILITY_ADD_BYPASS"] != nil || english["ACCESSIBILITY_ADD_BYPASS"] != nil
        let isOverrideVersion = (osVersion.majorVersion, osVersion.minorVersion) >= (27, 3)
        // Either sign is enough. Guessing the old layout on a new system would
        // ask for a drop that is refused and cover the + button.
        let layout: Layout = hasOverrideFlow || isOverrideVersion ? .protectionOverride : .switchList

        let title = layout == .protectionOverride
            ? label("ACCESSIBILITY", "系统与App保护覆盖", "System & App Protection Override")
            : label("ACCESSIBILITY", "辅助功能", "Accessibility")
        return AccessibilitySettingsPane(
            layout: layout,
            title: title,
            overrideButton: label("ACCESSIBILITY_ADD_BYPASS", "覆盖系统保护", "Override System Protections"),
            chooseAppsButton: label("ACCESSIBILITY_ADD_CHOOSE_APPS", "选取App", "Choose Apps"),
            confirmButton: label("BYPASS_APPROVAL_OK", "好", "OK")
        )
    }
}
