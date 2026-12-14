import AppKit
import ApplicationServices

enum LastResultPasteOutcome {
    case inserted, noResult, unavailable, unconfirmed
}

/// The shortcut writes only to the external field focused when it was pressed.
struct LastResultPasteTarget: @unchecked Sendable {
    private let pid: pid_t
    private let field: AXUIElement

    @MainActor
    static func capture() -> Self? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              pid != ProcessInfo.processInfo.processIdentifier,
              let field = focusedField(in: pid)
        else { return nil }
        return Self(pid: pid, field: field)
    }

    /// Check field identity and editability without reading field contents.
    static func returnFocusCheck(in pid: pid_t) -> (() -> Bool)? {
        guard pid != ProcessInfo.processInfo.processIdentifier else { return nil }
        var target = returnTarget(focusedField(in: pid), in: pid)
        if case .unavailable = target {
            // Chromium may expose only a container until enhanced accessibility is enabled.
            guard AXIsProcessTrusted(),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
            else { return nil }
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.05)
            AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, true as CFTypeRef)
            target = returnTarget(focusedField(in: pid), in: pid)
        }
        guard case .editable(let field) = target else { return nil }
        return {
            guard case .editable = returnTarget(field, in: pid) else { return false }
            return matchesFocusedField(field, in: pid)
        }
    }

    private enum ReturnTarget {
        case editable(AXUIElement), unavailable, blocked
    }

    private static func returnTarget(_ field: AXUIElement?, in pid: pid_t) -> ReturnTarget {
        guard let field else { return .unavailable }
        var owner: pid_t = 0
        var role: CFTypeRef?
        var subrole: CFTypeRef?
        guard AXUIElementGetPid(field, &owner) == .success, owner == pid,
              AXUIElementCopyAttributeValue(field, kAXRoleAttribute as CFString, &role) == .success,
              let role = role as? String
        else { return .blocked }
        let status = AXUIElementCopyAttributeValue(field, kAXSubroleAttribute as CFString, &subrole)
        guard [.success, .attributeUnsupported, .noValue].contains(status),
              !TextInjectionEngine.isSecureTextRole(role: role, subrole: subrole as? String)
        else { return .blocked }
        let nativeTextRole = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXSearchField"].contains(role)
        guard nativeTextRole || SystemReviseAccessibilityClient.shared.isAttributeSettable(
            kAXSelectedTextAttribute as CFString, on: field
        )
        else { return .unavailable }
        return .editable(field)
    }

    func insert(_ text: String) -> LastResultPasteOutcome {
        let client = SystemReviseAccessibilityClient.shared
        guard Self.matchesFocusedField(field, in: pid),
              client.isAttributeSettable(kAXSelectedTextAttribute as CFString, on: field)
        else { return .unavailable }

        var subrole: CFTypeRef?
        let subroleStatus = AXUIElementCopyAttributeValue(field, kAXSubroleAttribute as CFString, &subrole)
        guard [.success, .attributeUnsupported, .noValue].contains(subroleStatus),
              subrole as? String != kAXSecureTextFieldSubrole
        else { return .unavailable }

        guard let value = try? client.value(of: field),
              let range = try? client.selectedRange(of: field)
        else { return .unavailable }
        let original = value as NSString
        guard range.location <= original.length, range.length <= original.length - range.location,
              Self.matchesFocusedField(field, in: pid)
        else { return .unavailable }

        let expected = original.replacingCharacters(in: range, with: text)
        do {
            try client.setSelectedText(text, on: field)
        } catch {
            return .unconfirmed
        }
        guard (try? client.value(of: field)) == expected else { return .unconfirmed }
        if value == expected {
            let caret = NSRange(location: range.location + (text as NSString).length, length: 0)
            guard (try? client.selectedRange(of: field)) == caret else { return .unconfirmed }
        }
        return .inserted
    }

    private static func matchesFocusedField(_ field: AXUIElement, in pid: pid_t) -> Bool {
        guard let current = focusedField(in: pid) else { return false }
        return CFEqual(current, field) && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    private static func focusedField(in pid: pid_t) -> AXUIElement? {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.05)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        let field = unsafeDowncast(value, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(field, 0.05)
        return field
    }
}
