import CryptoKit
import Foundation

/// Merges this Mac's data with the changes other Macs have written to the sync
/// folder, record by record: the most recent change to each record wins.
///
/// One round:
/// 1. Read the files this Mac has not read yet.
/// 2. Compare the live data with the last known state to find local changes, and
///    stamp them.
/// 3. Apply every remote record that is newer than what this Mac has.
/// 4. Write the local changes as a new file in this Mac's own folder.
///
/// Every step can be repeated safely, so a crash or an iCloud hiccup in between
/// only means the next round does some of it again.
actor SyncEngine {
    /// How this Mac came to the vault, which decides whose version of a record to
    /// keep when both sides already have one before the first sync.
    enum Role: String, Sendable {
        /// Set the vault up, so there is nobody to defer to.
        case creator
        /// Joined and takes over the settings in the vault.
        case adoptsVaultSettings
        /// Joined and brings its own settings along.
        case keepsOwnSettings
    }

    struct Report: Equatable, Sendable {
        var applied = 0
        var exported = 0
        var pendingDownloads = 0
        /// Collections that could not be read or written this round and will be retried.
        var failedCollections: Set<String> = []
        /// Files that could not be read in full.
        var unreadableFiles: Set<String> = []
    }

    struct Device: Identifiable, Equatable, Sendable {
        let id: String
        let name: String
        let lastChange: Date?
        let isThisMac: Bool
    }

    private struct DeviceInfo: Codable, Equatable {
        var name: String
        var appVersion: String
    }

    private enum MetaKey {
        static let clock = "clock"
        static let vault = "vault"
        static let device = "device"
        static let role = "role"
        static let appVersion = "app-version"
        static func seeded(_ collection: String) -> String { "seeded:\(collection)" }
        static func joining(_ collection: String) -> String { "joining:\(collection)" }
    }

    /// Own files are merged into one once there are this many.
    static let compactionThreshold = 60
    private static let maximumSegmentBytes = 4_000_000

    let folder: SyncFolder
    let vaultID: String
    let device: String
    private let secretKey: SymmetricKey?
    private let state: SyncStateStore
    private let sources: [any SyncSource]
    private let deviceName: String
    private let appVersion: String
    private let compactionThreshold: Int
    private let now: @Sendable () -> Date
    private var clock: SyncClock
    private var isRunning = false

    /// `role` is only read the first time this Mac syncs with the vault. Without a
    /// `secretKey`, sources that hold secrets are left out.
    init(
        folder: SyncFolder,
        vaultID: String,
        secretKey: SymmetricKey?,
        device: String,
        deviceName: String,
        appVersion: String,
        stateURL: URL,
        sources: [any SyncSource],
        role: Role? = nil,
        compactionThreshold: Int = SyncEngine.compactionThreshold,
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        self.folder = folder
        self.vaultID = vaultID
        self.secretKey = secretKey
        self.device = device
        self.deviceName = deviceName
        self.appVersion = appVersion
        self.sources = sources.filter { !$0.isSecret || secretKey != nil }
        self.compactionThreshold = compactionThreshold
        self.now = now

        var state = try SyncStateStore(url: stateURL)
        // State copied from another Mac (Migration Assistant) or left from another
        // vault describes neither this Mac nor this folder. Start over.
        if let known = state.meta(MetaKey.vault),
           known != vaultID || state.meta(MetaKey.device) != device {
            SyncStateStore.removeFiles(at: stateURL)
            state = try SyncStateStore(url: stateURL)
        }
        if state.meta(MetaKey.vault) == nil {
            // Without a choice (the state file was lost), the vault is the safer
            // side to keep: it already includes this Mac's earlier edits.
            try state.setMeta(MetaKey.role, (role ?? .adoptsVaultSettings).rawValue)
            try state.setMeta(MetaKey.vault, vaultID)
            try state.setMeta(MetaKey.device, device)
        }
        if state.meta(MetaKey.appVersion) != appVersion {
            // This version may understand records the previous one had to skip.
            try state.forgetAllFiles()
            try state.setMeta(MetaKey.appVersion, appVersion)
        }
        self.state = state
        clock = SyncClock(device: device, last: state.meta(MetaKey.clock).flatMap(SyncStamp.init(encoded:)))
    }

    // MARK: - Queries

    /// Cheap enough to poll: lists the folder without reading anything.
    func unreadFiles() throws -> Set<String> {
        let known = try state.processedFiles()
        return Set(try folder.list(known: known).segments.map(\.key)).subtracting(known)
    }

    /// Reads the whole folder again, for records that were skipped before.
    func rereadEverything() throws { try state.forgetAllFiles() }

    func devices() throws -> [Device] {
        let listing = try folder.list(known: try state.processedFiles())
        return listing.devices.map { id in
            let file = SyncFolder.isDownloaded(folder.infoURL(id)) ? try? folder.read(folder.infoURL(id)) : nil
            let info = file
                .flatMap { try? SyncFile.unpack($0, vaultID: vaultID) }
                .flatMap { try? JSONDecoder().decode(DeviceInfo.self, from: $0) }
            let last = listing.segments.last { $0.device == id }
            return Device(
                id: id,
                name: info?.name ?? String(id.prefix(8)),
                lastChange: last.flatMap { SyncFolder.date(fromSegmentName: $0.fileName) },
                isThisMac: id == device
            )
        }
        .sorted { ($0.isThisMac ? 0 : 1, $0.name) < ($1.isThisMac ? 0 : 1, $1.name) }
    }

    // MARK: - Sync

    /// `full` compares everything; otherwise only `changed` collections and those
    /// with incoming changes are looked at.
    func sync(full: Bool, changed: Set<String> = []) async throws -> Report {
        guard !isRunning else { return Report(failedCollections: changed) }
        isRunning = true
        defer { isRunning = false }

        let vault = try folder.loadVault()
        guard vault.vaultID == vaultID else { throw SyncError.vaultChanged }

        var report = Report()
        let processed = try state.processedFiles()
        let listing = try folder.list(known: processed)
        report.pendingDownloads = listing.pendingDownloads

        // 1. Incoming files, reduced to the newest version of each record.
        var incoming: [String: [String: (stamp: SyncStamp, payload: Data?)]] = [:]
        var collectionsByFile: [String: Set<String>] = [:]
        for segment in listing.segments where !processed.contains(segment.key) {
            guard let content = try readSegment(segment) else {
                report.unreadableFiles.insert(segment.key)
                continue
            }
            var isComplete = true
            for record in content.records {
                guard let stamp = SyncStamp(encoded: record.stamp) else { continue }
                if let existing = incoming[record.collection]?[record.id], existing.stamp >= stamp { continue }
                do {
                    incoming[record.collection, default: [:]][record.id] = (stamp, try payload(of: record))
                } catch { isComplete = false }
            }
            if isComplete {
                collectionsByFile[segment.key] = Set(content.records.map(\.collection))
            } else {
                report.unreadableFiles.insert(segment.key)
            }
        }

        // 2 and 3, one collection at a time, so one broken store cannot hold up the rest.
        let unexported = try state.collectionsWithUnexportedRecords()
        var loads: [String: SyncLoad] = [:]
        var needsReread = false
        for source in sources {
            let name = source.collection
            let remote = incoming[name] ?? [:]
            let isUnseeded = state.meta(MetaKey.seeded(name)) == nil
            guard full || isUnseeded || changed.contains(name) || !remote.isEmpty || unexported.contains(name)
            else { continue }
            do {
                let load = try await source.load(full: full || isUnseeded)
                needsReread = try recordLocalChanges(load, from: source) || needsReread
                let outcome = try await applyRemote(remote, load: load, to: source)
                report.applied += outcome.applied
                if outcome.isIncomplete { report.failedCollections.insert(name) }
                var current = load
                current.items.merge(outcome.reloaded) { $1 }
                loads[name] = current
                await source.didSync(load)
            } catch {
                report.failedCollections.insert(name)
                DebugFileLogger.log("sync: \(name) failed this round: \(error)")
            }
        }

        // A file counts as read only once everything in it has been dealt with.
        try state.markProcessed(collectionsByFile.compactMap { file, collections in
            collections.isDisjoint(with: report.failedCollections) ? file : nil
        })

        // 4. Outgoing changes.
        report.exported = try await exportChanges(loads)
        try writeDeviceInfoIfNeeded()
        if needsReread {
            // Something is missing here that the folder may still have. Read it
            // again next round to bring it back.
            try state.forgetAllFiles()
        } else if full, report.failedCollections.isEmpty, report.pendingDownloads == 0,
                  report.unreadableFiles.isEmpty {
            try await compactIfNeeded(loads)
        }
        return report
    }

    // MARK: - Local changes

    /// Returns true when the folder has to be read again: records disappeared without
    /// having been deleted, or a value that had to be skipped earlier can be used now.
    private func recordLocalChanges(_ load: SyncLoad, from source: any SyncSource) throws -> Bool {
        let name = source.collection
        let known = try state.records(in: name)
        let isFirst = state.meta(MetaKey.seeded(name)) == nil
        let usesFloor = isFirst && defersToVault(source)
        var needsReread = false

        try state.transaction {
            for (id, data) in load.items {
                let hash = SyncJSON.hash(data)
                if let entry = known[id], entry.status != .deleted, entry.hash == hash { continue }
                // A setting added by an update shows up here without a value. That is
                // not a choice, and must not undo one made on a Mac updated earlier.
                let isNew = !isFirst && (known[id]?.hash.isEmpty ?? true)
                // Another Mac's choice came in before this one could store it. Only for
                // those: after a deletion the folder would be read again every round.
                if isNew, source.isUnset(data), known[id]?.status == .diverged { needsReread = true }
                let stamp = if usesFloor {
                    SyncStamp.floor(device: device)
                } else if isNew, source.isUnset(data) {
                    SyncStamp.neverChosen(device: device)
                } else {
                    clock.next(now: now())
                }
                try state.set(
                    .init(hash: hash, stamp: stamp, status: .live, exported: false), id: id, in: name
                )
            }

            let candidates = load.scope.map { scope in known.filter { scope.contains($0.key) } } ?? known
            for (id, entry) in candidates
            where load.items[id] == nil && !load.busy.contains(id) && entry.status != .deleted && !entry.hash.isEmpty {
                let wasDeleted = load.touched.map { $0.contains(id) } ?? !load.sourceMissing
                if wasDeleted {
                    try state.set(
                        .init(hash: "", stamp: clock.next(now: now()), status: .deleted, exported: false),
                        id: id, in: name
                    )
                } else {
                    try state.remove(id: id, in: name)
                    needsReread = true
                }
            }
            if isFirst, source.mergesOnJoin, role != .creator {
                try saveJoining(
                    .init(ids: Set(load.items.keys), before: Int64(now().timeIntervalSince1970 * 1000)), for: name
                )
            }
            try state.setMeta(MetaKey.seeded(name), "1")
            try state.setMeta(MetaKey.clock, clock.last?.encoded)
        }
        return needsReread
    }

    private var role: Role {
        state.meta(MetaKey.role).flatMap(Role.init(rawValue:)) ?? .adoptsVaultSettings
    }

    /// The records this Mac had when it joined and that have not met the other
    /// side's version yet. Files can arrive long after the first round, so this
    /// outlives it.
    private struct Joining: Codable {
        /// Clocks of two Macs differ a little.
        static let clockTolerance: Int64 = 120_000

        var ids: Set<String>
        /// When this Mac joined. Anything stamped later was written by a Mac
        /// that may already have seen this one's records, so it is a real edit.
        var before: Int64
    }

    private func joining(for collection: String) -> Joining? {
        state.meta(MetaKey.joining(collection))
            .flatMap { try? JSONDecoder().decode(Joining.self, from: Data($0.utf8)) }
    }

    private func saveJoining(_ joining: Joining?, for collection: String) throws {
        let text = try joining.flatMap { $0.ids.isEmpty ? nil : $0 }
            .map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        try state.setMeta(MetaKey.joining(collection), text)
    }

    private func defersToVault(_ source: any SyncSource) -> Bool {
        switch role {
        case .creator: false
        case .adoptsVaultSettings: true
        case .keepsOwnSettings: !source.isSetting
        }
    }

    // MARK: - Remote changes

    private struct ApplyOutcome {
        var applied = 0
        var reloaded: [String: Data] = [:]
        var isIncomplete = false
    }

    private func applyRemote(
        _ remote: [String: (stamp: SyncStamp, payload: Data?)],
        load: SyncLoad,
        to source: any SyncSource
    ) async throws -> ApplyOutcome {
        var outcome = ApplyOutcome()
        guard !remote.isEmpty else { return outcome }
        let name = source.collection
        let known = try state.records(in: name)
        var puts: [String: Data] = [:]
        var deletes = Set<String>()
        var settled: [String: SyncStateStore.Entry] = [:]
        var pending = joining(for: name)
        var joined: [String: Data] = [:]

        for (id, record) in remote {
            clock.observe(record.stamp)
            let local = known[id]
            if pending?.ids.contains(id) == true, !load.busy.contains(id) {
                pending?.ids.remove(id)
                // Both Macs had this record before they met. One version wins as
                // a whole, but the source may keep parts of the other.
                if let pending, record.stamp.millis <= pending.before + Joining.clockTolerance,
                   let theirs = record.payload, let mine = load.items[id], mine != theirs {
                    let keepsTheirs = defersToVault(source)
                    let merged = source.joining(
                        kept: keepsTheirs ? theirs : mine, other: keepsTheirs ? mine : theirs, id: id
                    ) ?? (keepsTheirs ? theirs : mine)
                    let isNewer = local.map { record.stamp > $0.stamp } ?? true
                    if merged != theirs, merged != mine || isNewer {
                        joined[id] = merged
                        continue
                    }
                }
            }
            if let local, record.stamp <= local.stamp { continue }
            if load.busy.contains(id) {
                outcome.isIncomplete = true
                continue
            }
            guard let payload = record.payload else {
                settled[id] = .init(hash: "", stamp: record.stamp, status: .deleted, exported: true)
                if let local, local.status != .deleted { deletes.insert(id) }
                continue
            }
            let hash = SyncJSON.hash(payload)
            settled[id] = .init(hash: hash, stamp: record.stamp, status: .live, exported: true)
            if local?.status == .deleted || local?.hash != hash { puts[id] = payload }
        }

        // Stamped after everything that came in, so the merged version is the one
        // every Mac ends up with.
        for (id, merged) in joined {
            settled[id] = .init(
                hash: SyncJSON.hash(merged), stamp: clock.next(now: now()), status: .live, exported: false
            )
            if load.items[id] != merged { puts[id] = merged }
        }

        if !puts.isEmpty || !deletes.isEmpty {
            try await source.apply(puts: puts, deletes: deletes)
            // Remember what was actually stored. If it differs from what was sent,
            // the next round must not mistake that for an edit made here.
            let derived = source.derivedIDs
            let reloaded = try await source.loadItems(Set(puts.keys).union(derived))
            outcome.reloaded = reloaded
            for id in puts.keys {
                let hash = reloaded[id].map(SyncJSON.hash) ?? ""
                if settled[id]?.hash != hash {
                    settled[id]?.hash = hash
                    settled[id]?.status = .diverged
                }
            }
            for id in derived where settled[id] == nil {
                guard var entry = known[id], entry.status != .deleted, let data = reloaded[id] else { continue }
                let hash = SyncJSON.hash(data)
                guard entry.hash != hash else { continue }
                entry.hash = hash
                entry.status = .diverged
                settled[id] = entry
            }
        }
        try state.transaction {
            for (id, entry) in settled { try state.set(entry, id: id, in: name) }
            try saveJoining(pending, for: name)
            try state.setMeta(MetaKey.clock, clock.last?.encoded)
        }
        outcome.applied = puts.count + deletes.count
        return outcome
    }

    // MARK: - Writing

    private func exportChanges(_ loads: [String: SyncLoad]) async throws -> Int {
        var records: [SyncRecord] = []
        var exported: [(String, String, SyncStateStore.Entry)] = []
        for source in sources {
            let name = source.collection
            guard let load = loads[name] else { continue }
            let pending = try state.records(in: name).filter { !$0.value.exported }
            let missing = Set(pending.filter { $0.value.status != .deleted && load.items[$0.key] == nil }.keys)
            let extra = missing.isEmpty ? [:] : try await source.loadItems(missing)
            for (id, entry) in pending.sorted(by: { $0.key < $1.key }) {
                var payload: Data?
                if entry.status != .deleted {
                    // Changed again since it was stamped: the next round sends it.
                    guard let data = load.items[id] ?? extra[id], SyncJSON.hash(data) == entry.hash else { continue }
                    payload = data
                }
                records.append(try record(payload, id: id, stamp: entry.stamp, source: source))
                exported.append((name, id, entry))
            }
        }
        guard !records.isEmpty else { return 0 }
        let files = try writeSegments(records)
        try state.transaction {
            for (name, id, entry) in exported {
                var entry = entry
                entry.exported = true
                try state.set(entry, id: id, in: name)
            }
            try state.markProcessed(files)
        }
        return records.count
    }

    private static func context(_ vaultID: String, _ collection: String, _ id: String) -> String {
        "\(vaultID)|\(collection)|\(id)"
    }

    private func record(
        _ payload: Data?, id: String, stamp: SyncStamp, source: any SyncSource
    ) throws -> SyncRecord {
        let name = source.collection
        let text: String? = try payload.map { data in
            guard source.isSecret else { return String(decoding: data, as: UTF8.self) }
            guard let secretKey else { throw SyncError.keychainUnavailable }
            return try SyncSecretKey.seal(data, key: secretKey, context: Self.context(vaultID, name, id))
        }
        return SyncRecord(collection: name, id: id, stamp: stamp.encoded, payload: text)
    }

    private func payload(of record: SyncRecord) throws -> Data? {
        guard let text = record.payload else { return nil }
        guard let secretKey, sources.contains(where: { $0.isSecret && $0.collection == record.collection })
        else { return Data(text.utf8) }
        return try SyncSecretKey.open(
            text, key: secretKey, context: Self.context(vaultID, record.collection, record.id)
        )
    }

    private func writeSegments(_ records: [SyncRecord]) throws -> [String] {
        var files: [String] = []
        var batch: [SyncRecord] = []
        var size = 0
        func flush() throws {
            guard !batch.isEmpty else { return }
            let data = try JSONEncoder().encode(SyncSegment(device: device, records: batch))
            let name = SyncFolder.makeSegmentName(now: now())
            try folder.write(
                try SyncFile.pack(data, vaultID: vaultID),
                to: folder.deviceURL(device).appendingPathComponent(name)
            )
            files.append("\(device)/\(name)")
            batch.removeAll()
            size = 0
        }
        for record in records {
            batch.append(record)
            size += record.payload?.utf8.count ?? 0
            if size >= Self.maximumSegmentBytes { try flush() }
        }
        try flush()
        return files
    }

    /// Nil when the file cannot be decoded. iCloud may still be replacing it, so
    /// it stays unread and is tried again.
    private func readSegment(_ segment: SyncFolder.Segment) throws -> SyncSegment? {
        let file: Data
        do {
            file = try folder.read(segment.url)
        } catch SyncError.accessDenied {
            throw SyncError.accessDenied
        } catch {
            return nil // Merged away by its owner between listing and reading.
        }
        guard let data = try? SyncFile.unpack(file, vaultID: vaultID),
              let content = try? JSONDecoder().decode(SyncSegment.self, from: data)
        else { return nil }
        guard content.version <= SyncSegment.currentVersion else { throw SyncError.unsupportedVersion }
        return content
    }

    private func writeDeviceInfoIfNeeded() throws {
        let info = DeviceInfo(name: deviceName, appVersion: appVersion)
        let url = folder.infoURL(device)
        if let file = try? folder.read(url),
           let data = try? SyncFile.unpack(file, vaultID: vaultID),
           (try? JSONDecoder().decode(DeviceInfo.self, from: data)) == info { return }
        try folder.write(
            try SyncFile.pack(try JSONEncoder().encode(info), vaultID: vaultID), to: url
        )
    }

    // MARK: - Compaction

    /// Replaces this Mac's many small files with one that holds everything it
    /// knows. The new file is complete before any old one goes, and a Mac that
    /// missed the old ones gets the same records from the new one.
    private func compactIfNeeded(_ loads: [String: SyncLoad]) async throws {
        let old = try folder.list(known: try state.processedFiles()).segments.filter { $0.device == device }
        guard old.count > compactionThreshold, loads.count == sources.count else { return }

        // A file of ours that cannot be read may hold some of these. Keep them all.
        guard var records = try recordsWithoutSource(in: old) else { return }
        var restamped: [(String, String, SyncStateStore.Entry)] = []
        for source in sources {
            let name = source.collection
            let items = try await source.load(full: true).items
            for (id, entry) in try state.records(in: name) {
                var entry = entry
                if entry.status == .diverged {
                    // Another Mac's record is in that Mac's own files. One of ours
                    // would be lost with the old files, so it gets a new stamp.
                    guard entry.stamp.device == device, !entry.hash.isEmpty else { continue }
                    entry.stamp = clock.next(now: now())
                    entry.status = .live
                    restamped.append((name, id, entry))
                }
                if entry.status == .deleted {
                    records.append(try record(nil, id: id, stamp: entry.stamp, source: source))
                } else if let data = items[id], SyncJSON.hash(data) == entry.hash {
                    records.append(try record(data, id: id, stamp: entry.stamp, source: source))
                } else {
                    return // Edited meanwhile. Compact another time.
                }
            }
        }
        let files = try writeSegments(records.sorted { ($0.collection, $0.id) < ($1.collection, $1.id) })
        try state.transaction {
            for (name, id, entry) in restamped { try state.set(entry, id: id, in: name) }
            try state.setMeta(MetaKey.clock, clock.last?.encoded)
            try state.markProcessed(files)
            try state.forgetFiles(old.map(\.key))
        }
        for segment in old { try? FileManager.default.removeItem(at: segment.url) }
    }

    /// What this Mac wrote for data it does not sync at the moment, such as API
    /// keys after that was turned off. Carried over as it is, still sealed, or
    /// merging the files would take it away from the other Macs.
    private func recordsWithoutSource(in segments: [SyncFolder.Segment]) throws -> [SyncRecord]? {
        let covered = Set(sources.map(\.collection))
        var newest: [String: (stamp: SyncStamp, record: SyncRecord)] = [:]
        for segment in segments {
            guard SyncFolder.isDownloaded(segment.url), let content = try readSegment(segment)
            else { return nil }
            for record in content.records where !covered.contains(record.collection) {
                guard let stamp = SyncStamp(encoded: record.stamp) else { continue }
                let key = "\(record.collection)/\(record.id)"
                if let existing = newest[key], existing.stamp >= stamp { continue }
                newest[key] = (stamp, record)
            }
        }
        return newest.values.map(\.record)
    }
}
