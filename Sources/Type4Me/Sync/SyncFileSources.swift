import Foundation

/// A JSON array file whose elements sync one by one, so adding a hotword on one
/// Mac and another on a second Mac keeps both. The order is its own record.
struct SyncListFileSource: SyncSource {
    static let orderID = "#order"

    let collection: String
    let fileURL: URL
    /// The field that identifies an element; nil for arrays of plain strings.
    let idField: String?
    /// How an element is written to the folder and compared, when that differs
    /// from what the file holds.
    var represent: @Sendable (Any) -> Any = { $0 }
    /// Runs on the merged list before it is saved.
    var normalize: @Sendable ([Any]) -> [Any] = { $0 }
    /// What an element keeps of the other Mac's version when this Mac joins.
    var join: (@Sendable (_ kept: Any, _ other: Any) -> Any?)?
    var onApplied: @Sendable @MainActor () -> Void = {}

    var isSetting: Bool { true }
    var derivedIDs: Set<String> { [Self.orderID] }
    var mergesOnJoin: Bool { join != nil }

    func joining(kept: Data, other: Data, id: String) -> Data? {
        guard let join, id != Self.orderID,
              let kept = try? SyncJSON.object(kept), let other = try? SyncJSON.object(other),
              let joined = join(kept, other)
        else { return nil }
        return try? SyncJSON.canonical(joined)
    }

    func load(full: Bool) async throws -> SyncLoad {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return SyncLoad(sourceMissing: true)
        }
        let elements = try read()
        var items: [String: Data] = [:]
        for (id, element) in elements { items[id] = try SyncJSON.canonical(represent(element)) }
        if !elements.isEmpty { items[Self.orderID] = try SyncJSON.canonical(elements.map(\.id)) }
        return SyncLoad(items: items)
    }

    /// Read, merged and written in one step on the main actor, where the settings
    /// UI does its own writes, so neither can overwrite the other's change.
    @MainActor
    func apply(puts: [String: Data], deletes: Set<String>) async throws {
        let current = FileManager.default.fileExists(atPath: fileURL.path) ? try read() : []
        var byID = Dictionary(current.map { ($0.id, $0.element) }, uniquingKeysWith: { first, _ in first })
        for (id, data) in puts where id != Self.orderID { byID[id] = try? SyncJSON.object(data) }
        for id in deletes { byID[id] = nil }

        var order = current.map(\.id)
        if let data = puts[Self.orderID], let wanted = (try? SyncJSON.object(data)) as? [String] {
            let listed = Set(wanted)
            order = wanted + order.filter { !listed.contains($0) }
        }
        let placed = Set(order)
        order += byID.keys.filter { !placed.contains($0) }.sorted()

        var seen = Set<String>()
        let merged = order.compactMap { id in seen.insert(id).inserted ? byID[id] : nil }
        let data = try JSONSerialization.data(
            withJSONObject: normalize(merged),
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try data.write(to: fileURL, options: .atomic)
        onApplied()
    }

    private func read() throws -> [(id: String, element: Any)] {
        guard let array = try SyncJSON.object(try Data(contentsOf: fileURL)) as? [Any] else {
            throw SyncError.corruptData(collection)
        }
        var counts: [String: Int] = [:]
        return array.compactMap { element in
            let key = idField.map { (element as? [String: Any])?[$0] as? String } ?? element as? String
            guard let key else { return nil }
            // Two rules may share a trigger; number the repeats so both survive.
            let repeats = counts[key, default: 0]
            counts[key] = repeats + 1
            return (repeats == 0 ? key : "\(key)\u{1F}\(repeats + 1)", element)
        }
    }
}

/// Small documents that sync as a whole: the latest saved version wins.
struct SyncDocumentSource: SyncSource {
    let collection = "document"
    let directory: URL
    let fileNames: [String]
    /// A subfolder whose `.json` files all sync.
    let subfolder: String
    /// Files in the subfolder that another source handles.
    var excluded: Set<String> = []
    var onApplied: @Sendable @MainActor (Set<String>) -> Void = { _ in }

    var isSetting: Bool { true }

    func load(full: Bool) async throws -> SyncLoad {
        guard FileManager.default.fileExists(atPath: directory.path) else {
            return SyncLoad(sourceMissing: true)
        }
        let perApp = ((try? FileManager.default.contentsOfDirectory(
            atPath: directory.appendingPathComponent(subfolder).path
        )) ?? []).map { "\(subfolder)/\($0)" }
        var items: [String: Data] = [:]
        for name in fileNames + perApp where isAllowed(name) {
            let url = directory.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            guard let text = String(data: try Data(contentsOf: url), encoding: .utf8) else { continue }
            items[name] = try SyncJSON.canonical(["text": text])
        }
        return SyncLoad(items: items)
    }

    @MainActor
    func apply(puts: [String: Data], deletes: Set<String>) async throws {
        var changed = Set<String>()
        for (name, data) in puts where isAllowed(name) {
            guard let text = (try? SyncJSON.object(data) as? [String: Any])?["text"] as? String else { continue }
            let url = directory.appendingPathComponent(name)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try Data(text.utf8).write(to: url, options: .atomic)
            changed.insert(name)
        }
        for name in deletes where isAllowed(name) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            changed.insert(name)
        }
        if !changed.isEmpty { onApplied(changed) }
    }

    /// Names come from another Mac, so they must never reach outside the folder.
    func isAllowed(_ name: String) -> Bool {
        if fileNames.contains(name) { return true }
        if excluded.contains(name) { return false }
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 2 && parts[0] == subfolder
            && parts[1].hasSuffix(".json") && !parts[1].hasPrefix(".")
    }
}
