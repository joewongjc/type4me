import Foundation

struct HistoryEntry: Codable, Identifiable, Equatable {
    var id = UUID()
    var date = Date()
    var mode: DictationMode
    var rawText: String
    var finalText: String
    /// Inserted into the text field, or only copied because the field changed.
    var delivered: Delivery
    var note: String?

    enum Delivery: String, Codable {
        case inserted
        case copied
        case failed
    }
}
