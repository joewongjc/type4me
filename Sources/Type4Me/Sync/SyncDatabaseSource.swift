import Foundation
import SQLite3

/// A store whose connection sync may borrow. Sync never opens a second
/// connection to a live database: a write lock held by one would make the app's
/// own insert wait, and with it the end of a dictation.
protocol SyncDatabaseHost: Actor {
    func withSyncDatabase<T: Sendable>(_ body: @Sendable (OpaquePointer) throws -> T) throws -> T
}

/// A root table plus the child rows that belong to each root row. The whole group
/// travels as one record, so a child can never arrive before its parent.
struct SyncDatabaseSchema: Sendable {
    struct Child: Sendable {
        let table: String
        let foreignKey: String
    }

    let collection: String
    let table: String
    var children: [Child] = []
    /// SQL that selects the IDs of root rows still being written.
    var busyQuery: String?

    static let history = SyncDatabaseSchema(
        collection: "history",
        table: "recognition_history",
        children: [
            Child(table: "recognition_feedback", foreignKey: "record_id"),
            Child(table: "recognition_revisions", foreignKey: "source_record_id"),
        ]
    )
    static let llmUsage = SyncDatabaseSchema(collection: "llm-usage", table: "llm_usage_history")
    static let askAnything = SyncDatabaseSchema(
        collection: "ask",
        table: "ask_sessions",
        children: [Child(table: "ask_turns", foreignKey: "session_id")],
        busyQuery: """
        SELECT id FROM ask_sessions WHERE status = 'answering'
        UNION SELECT session_id FROM ask_turns WHERE status IN ('pending', 'streaming')
        """
    )
}

struct SyncDatabaseSource: SyncSource {
    let schema: SyncDatabaseSchema
    let host: any SyncDatabaseHost
    var onApplied: @Sendable @MainActor () -> Void = {}

    var collection: String { schema.collection }
    var isSetting: Bool { false }

    /// Installs the triggers that log changed rows. Returns true when they were
    /// not all there yet, which means earlier changes went unlogged.
    @discardableResult
    func installTracking() async throws -> Bool {
        try await host.withSyncDatabase { [schema] in try SyncSQLite.installTracking(schema, $0) }
    }

    func removeTracking() async throws {
        try await host.withSyncDatabase { [schema] in try SyncSQLite.removeTracking(schema, $0) }
    }

    func load(full: Bool) async throws -> SyncLoad {
        try await host.withSyncDatabase { [schema] in try SyncSQLite.load(schema, full: full, $0) }
    }

    func loadItems(_ ids: Set<String>) async throws -> [String: Data] {
        guard !ids.isEmpty else { return [:] }
        return try await host.withSyncDatabase { [schema] in try SyncSQLite.items(schema, ids: ids, $0) }
    }

    func apply(puts: [String: Data], deletes: Set<String>) async throws {
        // In slices, so a first sync of thousands of rows never keeps the store
        // from saving a dictation for long.
        let ids = puts.keys.sorted()
        for start in stride(from: 0, to: ids.count, by: 300) {
            let slice = ids[start..<min(start + 300, ids.count)]
            let batch = puts.filter { slice.contains($0.key) }
            try await host.withSyncDatabase { [schema] in
                try SyncSQLite.apply(schema, puts: batch, deletes: [], $0)
            }
        }
        if !deletes.isEmpty {
            try await host.withSyncDatabase { [schema] in
                try SyncSQLite.apply(schema, puts: [:], deletes: deletes, $0)
            }
        }
        await onApplied()
    }

    func didSync(_ load: SyncLoad) async {
        guard load.token > 0 else { return }
        try? await host.withSyncDatabase { [schema] db in
            // A row still being written is logged again by its next write.
            try SyncSQLite.run(
                db, "DELETE FROM sync_changes WHERE collection = ? AND seq <= ?;",
                [schema.collection, load.token]
            )
        }
    }
}

/// Moves rows between SQLite and JSON by column name. Columns a build does not
/// know are left untouched rather than erased, so two Macs on different versions
/// can share a vault.
enum SyncSQLite {

    // MARK: - Change log

    private static func triggers(_ schema: SyncDatabaseSchema) -> [(name: String, sql: String)] {
        let tables = [(schema.table, "id")] + schema.children.map { ($0.table, $0.foreignKey) }
        return tables.flatMap { table, key in
            [("INSERT", "NEW"), ("UPDATE", "NEW"), ("DELETE", "OLD")].map { event, row in
                let name = "t4m_sync_\(table)_\(event.lowercased())"
                return (name, """
                CREATE TRIGGER IF NOT EXISTS \(name) AFTER \(event) ON \(table)
                BEGIN INSERT INTO sync_changes (collection, id) VALUES ('\(schema.collection)', \(row).\(key)); END;
                """)
            }
        }
    }

    static func installTracking(_ schema: SyncDatabaseSchema, _ db: OpaquePointer) throws -> Bool {
        let wanted = triggers(schema)
        let existing = Set(try rows(db, "SELECT name FROM sqlite_master WHERE type = 'trigger';")
            .compactMap { $0["name"] as? String })
        let isNew = !wanted.allSatisfy { existing.contains($0.name) }
        try transaction(db) {
            try execute(db, """
            CREATE TABLE IF NOT EXISTS sync_changes (
                seq INTEGER PRIMARY KEY AUTOINCREMENT, collection TEXT NOT NULL, id TEXT NOT NULL
            );
            """)
            for trigger in wanted { try execute(db, trigger.sql) }
        }
        return isNew
    }

    static func removeTracking(_ schema: SyncDatabaseSchema, _ db: OpaquePointer) throws {
        try transaction(db) {
            for trigger in triggers(schema) { try execute(db, "DROP TRIGGER IF EXISTS \(trigger.name);") }
            if try !rows(db, "SELECT 1 FROM sqlite_master WHERE name = 'sync_changes';").isEmpty {
                try run(db, "DELETE FROM sync_changes WHERE collection = ?;", [schema.collection])
            }
        }
    }

    // MARK: - Reading

    static func load(_ schema: SyncDatabaseSchema, full: Bool, _ db: OpaquePointer) throws -> SyncLoad {
        var load = SyncLoad()
        let log = try rows(
            db, "SELECT DISTINCT id FROM sync_changes WHERE collection = ?;", [schema.collection]
        )
        let touched = Set(log.compactMap { $0["id"] as? String })
        load.touched = touched
        load.token = (try rows(
            db, "SELECT MAX(seq) AS seq FROM sync_changes WHERE collection = ?;", [schema.collection]
        ).first?["seq"] as? Int64) ?? 0
        if let busyQuery = schema.busyQuery {
            load.busy = Set(try rows(db, busyQuery).compactMap { $0.values.first as? String })
        }
        if full {
            load.items = try items(schema, ids: nil, db)
        } else {
            load.scope = touched
            load.items = try items(schema, ids: touched, db)
        }
        for id in load.busy { load.items[id] = nil }
        return load
    }

    static func items(
        _ schema: SyncDatabaseSchema, ids: Set<String>?, _ db: OpaquePointer
    ) throws -> [String: Data] {
        guard let ids else { return try fetch(schema, ids: nil, db) }
        var result: [String: Data] = [:]
        let sorted = ids.sorted()
        for start in stride(from: 0, to: sorted.count, by: 400) {
            let slice = Array(sorted[start..<min(start + 400, sorted.count)])
            result.merge(try fetch(schema, ids: slice, db)) { $1 }
        }
        return result
    }

    private static func fetch(
        _ schema: SyncDatabaseSchema, ids: [String]?, _ db: OpaquePointer
    ) throws -> [String: Data] {
        func select(_ table: String, _ key: String) throws -> [[String: Any]] {
            guard let ids else { return try rows(db, "SELECT * FROM \(table);") }
            let marks = ids.map { _ in "?" }.joined(separator: ",")
            return try rows(db, "SELECT * FROM \(table) WHERE \(key) IN (\(marks));", ids)
        }
        var children: [String: [String: [[String: Any]]]] = [:]
        for child in schema.children {
            for row in try select(child.table, child.foreignKey) {
                guard let parent = row[child.foreignKey] as? String else { continue }
                children[parent, default: [:]][child.table, default: []].append(row)
            }
        }
        var result: [String: Data] = [:]
        for row in try select(schema.table, "id") {
            guard let id = row["id"] as? String else { continue }
            var payload: [String: Any] = ["row": row]
            if let own = children[id] {
                // Row order is not guaranteed, and the hash must not depend on it.
                payload["children"] = try own.mapValues { rows in
                    try rows
                        .map { (try SyncJSON.canonical($0), $0) }
                        .sorted { $0.0.lexicographicallyPrecedes($1.0) }
                        .map(\.1)
                }
            }
            result[id] = try SyncJSON.canonical(payload)
        }
        return result
    }

    // MARK: - Writing

    static func apply(
        _ schema: SyncDatabaseSchema, puts: [String: Data], deletes: Set<String>, _ db: OpaquePointer
    ) throws {
        var columns: [String: Set<String>] = [:]
        for table in [schema.table] + schema.children.map(\.table) {
            columns[table] = Set(try rows(db, "PRAGMA table_info(\(table));").compactMap { $0["name"] as? String })
        }
        try transaction(db) {
            let before = (try rows(db, "SELECT MAX(seq) AS seq FROM sync_changes;").first?["seq"] as? Int64) ?? 0
            for (id, payload) in puts.sorted(by: { $0.key < $1.key }) {
                try execute(db, "SAVEPOINT record;")
                do {
                    try put(schema, id: id, payload: payload, columns: columns, db)
                } catch {
                    try execute(db, "ROLLBACK TO record;")
                    DebugFileLogger.log("sync: skipped a \(schema.collection) record that did not fit this version")
                }
                try execute(db, "RELEASE record;")
            }
            for id in deletes { try run(db, "DELETE FROM \(schema.table) WHERE id = ?;", [id]) }
            // Writes made here came from another Mac and are not local changes.
            try run(db, "DELETE FROM sync_changes WHERE seq > ?;", [before])
        }
    }

    private static func put(
        _ schema: SyncDatabaseSchema, id: String, payload: Data,
        columns: [String: Set<String>], _ db: OpaquePointer
    ) throws {
        guard let object = try SyncJSON.object(payload) as? [String: Any],
              let row = object["row"] as? [String: Any], row["id"] as? String == id
        else { throw SyncError.corruptData(schema.collection) }
        try upsert(db, table: schema.table, row: row, known: columns[schema.table] ?? [], conflictKey: "id")

        let children = object["children"] as? [String: [[String: Any]]] ?? [:]
        for child in schema.children {
            try run(db, "DELETE FROM \(child.table) WHERE \(child.foreignKey) = ?;", [id])
            for row in children[child.table] ?? [] {
                guard row[child.foreignKey] as? String == id else {
                    throw SyncError.corruptData(schema.collection)
                }
                try upsert(db, table: child.table, row: row, known: columns[child.table] ?? [], conflictKey: nil)
            }
        }
    }

    /// Column names are only ever taken from this database's own schema; the
    /// incoming row just decides which of them are written.
    private static func upsert(
        _ db: OpaquePointer, table: String, row: [String: Any], known: Set<String>, conflictKey: String?
    ) throws {
        let columns = row.keys.filter(known.contains).sorted()
        guard !columns.isEmpty else { throw SyncError.corruptData(table) }
        var sql = "INSERT INTO \(table) (\(columns.joined(separator: ","))) "
            + "VALUES (\(columns.map { _ in "?" }.joined(separator: ",")))"
        if let conflictKey {
            let updates = columns.filter { $0 != conflictKey }.map { "\($0) = excluded.\($0)" }
            sql += updates.isEmpty
                ? " ON CONFLICT(\(conflictKey)) DO NOTHING"
                : " ON CONFLICT(\(conflictKey)) DO UPDATE SET \(updates.joined(separator: ","))"
        }
        try run(db, sql + ";", columns.map { row[$0] ?? NSNull() })
    }

    // MARK: - Primitives

    static func transaction(_ db: OpaquePointer, _ body: () throws -> Void) throws {
        try execute(db, "BEGIN IMMEDIATE;")
        do {
            try body()
            try execute(db, "COMMIT;")
        } catch {
            try? execute(db, "ROLLBACK;")
            throw error
        }
    }

    static func execute(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw SyncError.corruptData(String(cString: sqlite3_errmsg(db)))
        }
    }

    static func run(_ db: OpaquePointer, _ sql: String, _ values: [Any]) throws {
        _ = try rows(db, sql, values)
    }

    static func rows(_ db: OpaquePointer, _ sql: String, _ values: [Any] = []) throws -> [[String: Any]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw SyncError.corruptData(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        for (index, value) in values.enumerated() { bind(statement, Int32(index + 1), value) }

        let names = (0..<sqlite3_column_count(statement)).map { String(cString: sqlite3_column_name(statement, $0)) }
        var result: [[String: Any]] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                var row: [String: Any] = [:]
                for (index, name) in names.enumerated() { row[name] = value(statement, Int32(index)) }
                result.append(row)
            case SQLITE_DONE:
                return result
            default:
                throw SyncError.corruptData(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    private static let realKey = "real"

    static func bind(_ statement: OpaquePointer, _ index: Int32, _ value: Any) {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        switch value {
        case let value as String:
            sqlite3_bind_text(statement, index, value, -1, transient)
        case let value as NSNumber:
            sqlite3_bind_int64(statement, index, value.int64Value)
        case let value as [String: String]:
            if let number = value[realKey].flatMap(Double.init) {
                sqlite3_bind_double(statement, index, number)
            } else {
                sqlite3_bind_null(statement, index)
            }
        default:
            sqlite3_bind_null(statement, index)
        }
    }

    private static func value(_ statement: OpaquePointer, _ index: Int32) -> Any {
        switch sqlite3_column_type(statement, index) {
        case SQLITE_INTEGER: return sqlite3_column_int64(statement, index)
        case SQLITE_FLOAT:
            let number = sqlite3_column_double(statement, index)
            // JSON numbers come back with the last digit off, which would make an
            // untouched record look edited. Swift's text form round-trips exactly.
            return number.isFinite ? [realKey: "\(number)"] : NSNull()
        case SQLITE_TEXT: return sqlite3_column_text(statement, index).map { String(cString: $0) } ?? ""
        default: return NSNull()
        }
    }
}
