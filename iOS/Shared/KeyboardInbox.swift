import Foundation

/// What the keyboard did while the app wasn't running: dictations for the
/// history and words to remember. The app takes them in when it next runs.
enum KeyboardInbox {
    struct Item: Codable, Equatable {
        var entry: HistoryEntry?
        var hotword: String?
    }

    /// The same as the history keeps.
    static let limit = 300

    static var directory: URL? {
        SharedContainer.ipcDirectory?.appendingPathComponent("inbox", isDirectory: true)
    }

    @discardableResult
    static func add(_ item: Item, in directory: URL? = directory, at date: Date = Date()) -> Bool {
        guard let directory, let data = try? JSONEncoder().encode(item) else { return false }
        // The time keeps them in order.
        let name = String(format: "%013.0f", date.timeIntervalSince1970 * 1000) + "-\(UUID().uuidString).json"
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: directory.appendingPathComponent(name), options: .atomic)
        } catch {
            return false
        }
        files(in: directory).dropLast(limit).forEach { try? FileManager.default.removeItem(at: $0) }
        return true
    }

    /// Reads and removes everything, oldest first.
    static func drain(in directory: URL? = directory) -> [Item] {
        guard let directory else { return [] }
        return files(in: directory).compactMap { file in
            guard let data = try? Data(contentsOf: file) else { return nil }
            try? FileManager.default.removeItem(at: file)
            return try? JSONDecoder().decode(Item.self, from: data)
        }
    }

    private static func files(in directory: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}
