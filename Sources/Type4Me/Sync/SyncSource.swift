import Foundation

/// What a source currently holds.
struct SyncLoad: Sendable {
    /// Canonical JSON by record ID.
    var items: [String: Data] = [:]
    /// Records still being written (a streaming answer). Left alone this round.
    var busy: Set<String> = []
    /// The IDs this load looked at; nil means all of them.
    var scope: Set<String>?
    /// IDs known to have been touched since the last sync. When a source can say
    /// this, a record that is gone but was never touched is treated as lost data
    /// to restore, not as something the user deleted. Nil when it cannot.
    var touched: Set<String>?
    /// The backing file is gone altogether, so nothing can be concluded from
    /// records being absent.
    var sourceMissing = false
    /// Handed back to `didSync` so the source can drop its change log up to here.
    var token: Int64 = 0
}

/// One kind of data that syncs. A source only reads and writes its own store;
/// deciding which version wins is the engine's job.
protocol SyncSource: Sendable {
    var collection: String { get }
    /// Settings follow the Mac the user picks when joining. History does not
    /// conflict in practice and is always merged.
    var isSetting: Bool { get }
    /// Records whose content follows from the other records in the collection,
    /// such as the order of a list. Applying a change can alter them.
    var derivedIDs: Set<String> { get }
    /// Sealed before it is written, and left out when there is no key to do so.
    var isSecret: Bool { get }

    /// Whether `joining` can ever return something.
    var mergesOnJoin: Bool { get }
    /// Called once per record when a Mac joins and both sides already have it:
    /// what to keep of the version that loses. `kept` is the winning version; nil
    /// leaves it as it is.
    func joining(kept: Data, other: Data, id: String) -> Data?

    /// Whether a record only says that nothing has been chosen.
    func isUnset(_ data: Data) -> Bool

    func load(full: Bool) async throws -> SyncLoad
    func loadItems(_ ids: Set<String>) async throws -> [String: Data]
    /// Records that cannot be applied are skipped, not thrown, so that one bad
    /// record never blocks the rest.
    func apply(puts: [String: Data], deletes: Set<String>) async throws
    func didSync(_ load: SyncLoad) async
}

extension SyncSource {
    var derivedIDs: Set<String> { [] }
    var isSecret: Bool { false }
    var mergesOnJoin: Bool { false }
    func joining(kept: Data, other: Data, id: String) -> Data? { nil }
    func isUnset(_ data: Data) -> Bool { false }
    func didSync(_ load: SyncLoad) async {}
    func loadItems(_ ids: Set<String>) async throws -> [String: Data] {
        try await load(full: true).items.filter { ids.contains($0.key) }
    }
}
