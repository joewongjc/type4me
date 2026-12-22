import CoreGraphics
import Foundation

/// What can be told about System Settings from the outside: which windows are on
/// screen and how large they are. Without Accessibility access nothing inside
/// them is readable.
struct SystemSettingsSnapshot: Equatable, Sendable {
    enum Sheet: Equatable, Sendable {
        /// "Choose Apps" or "Override System Protections".
        case scopeChoice
        /// The list of warnings that each need an OK.
        case warnings
    }

    var mainFrame: CGRect?
    var sheet: Sheet?
    /// Password and Touch ID prompts on screen. Some may belong to other apps.
    var authenticationPrompts: Set<CGWindowID> = []
}

/// Follows the user through granting access on macOS 27.3 and later, so the
/// guide can highlight the step they are on.
struct AccessibilityGrantProgress: Equatable, Sendable {

    enum Step: Int, Comparable, Sendable {
        case removeOldEntry, addApp, chooseOverride, confirmWarnings, authenticate

        static func < (lhs: Step, rhs: Step) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// How long the sheet may take to close after the password prompt did.
    static let sheetCloseTime: TimeInterval = 2
    /// How long macOS gets to report the new grant once the sheet is closed.
    static let settleTime: TimeInterval = 3

    private(set) var step: Step
    /// The list holds an entry for this app that does not work and has to go first.
    let removesOldEntry: Bool

    /// Prompts that were open before the current step could have caused them.
    private var unrelatedPrompts: Set<CGWindowID>?
    private var lastPromptAt: Date?
    private var finishedAt: Date?

    init(removesOldEntry: Bool = false) {
        self.removesOldEntry = removesOldEntry
        step = removesOldEntry ? .removeOldEntry : .addApp
    }

    mutating func finishRemoval() {
        guard step == .removeOldEntry else { return }
        restartAdding()
    }

    /// Call only while access is still missing.
    mutating func update(with snapshot: SystemSettingsSnapshot, now: Date = Date()) {
        // Minimizing System Settings hides its sheets too; keep the place.
        guard snapshot.mainFrame != nil else { return }

        let prompts = snapshot.authenticationPrompts
        let isAuthenticating = !prompts.subtracting(unrelatedPrompts ?? prompts).isEmpty
        if isAuthenticating { lastPromptAt = now }
        if unrelatedPrompts == nil { unrelatedPrompts = prompts }

        switch snapshot.sheet {
        case .scopeChoice:
            step = .chooseOverride
            unrelatedPrompts = prompts
            lastPromptAt = nil
            finishedAt = nil
        case .warnings:
            step = isAuthenticating ? .authenticate : .confirmWarnings
            finishedAt = nil
        case nil:
            updateWithoutSheet(isAuthenticating: isAuthenticating, prompts: prompts, now: now)
        }
    }

    private mutating func updateWithoutSheet(
        isAuthenticating: Bool, prompts: Set<CGWindowID>, now: Date
    ) {
        switch step {
        case .removeOldEntry:
            // Removing an entry asks for the password. Once that prompt has
            // come and gone, so has the entry.
            if !isAuthenticating, lastPromptAt != nil { restartAdding() }
        case .addApp:
            unrelatedPrompts = prompts
        case .chooseOverride:
            restartAdding()
        case .confirmWarnings, .authenticate:
            if isAuthenticating { return }
            if let finishedAt {
                if now.timeIntervalSince(finishedAt) >= Self.settleTime {
                    // Every step is done and macOS still refuses: an old entry is in the way.
                    self = AccessibilityGrantProgress(removesOldEntry: true)
                }
            } else if let lastPromptAt, now.timeIntervalSince(lastPromptAt) <= Self.sheetCloseTime {
                step = .authenticate
                finishedAt = now
            } else {
                // Closed without a password: the user cancelled.
                restartAdding()
            }
        }
    }

    private mutating func restartAdding() {
        step = .addApp
        unrelatedPrompts = nil
        lastPromptAt = nil
        finishedAt = nil
    }
}
