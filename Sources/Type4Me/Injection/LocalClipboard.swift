import AppKit

/// The only way dictated text, and anything written around a paste, gets onto
/// the system clipboard.
///
/// Contents written here stay on this Mac: Universal Clipboard does not offer
/// them to the user's other devices. The option lasts until the clipboard is
/// cleared, and `clearContents()` clears it without the option, so no other
/// code may start a write of dictated text (`LocalClipboardTests` checks this).
enum LocalClipboard {
    /// - Parameter transient: The text is there only for a paste, so
    ///   clipboard-history apps should ignore it.
    static func write(_ text: String, transient: Bool = false, to pasteboard: NSPasteboard = .general) {
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        pasteboard.setString(text, forType: .string)
        if transient {
            pasteboard.setData(Data(), forType: PasteboardHistoryPolicy.transientType)
        }
    }

    /// Puts back what was on the clipboard before a temporary write. Each item
    /// is a list of its types, in order, with their data.
    static func restore(
        _ items: [[(type: NSPasteboard.PasteboardType, data: Data)]],
        to pasteboard: NSPasteboard
    ) {
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        guard !items.isEmpty else { return }
        pasteboard.writeObjects(items.map { contents in
            let item = NSPasteboardItem()
            for (type, data) in contents { item.setData(data, forType: type) }
            item.setData(Data(), forType: PasteboardHistoryPolicy.transientType)
            return item
        })
    }
}
