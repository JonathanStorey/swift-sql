#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Synchronization
import Versioning

extension Database.Connection {
    /// Runs `body` in one read transaction, so every statement in it reads the same commit of each attached
    /// database, such as a context's container, and what it writes lands when it returns.
    ///
    ///     let values: [Note] = try drafts.snapshot { (drafts: inout Database.Connection) throws -> [Note] in … }
    ///
    /// For a context's drafts only, whose journal is off, so nothing can roll back: the transaction commits even when
    /// `body` throws, as every write in it is whole on its own. Not for a database's own connection, which writes in
    /// ``Database/transaction(_:)``. The result is `sending`, as a lock's must be, so a value made in `body` can leave
    /// the drafts' lock.
    mutating func snapshot<R>(_ body: (inout Database.Connection) throws -> sending R) throws -> sending R {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        // Deferred: the container's snapshot is taken by the first statement that reads it.
        let begin: OpaquePointer = try statement("BEGIN")
        let begun: Int32 = sqlite3_step(begin)
        sqlite3_reset(begin)
        guard begun == SQLITE_DONE else { throw DatabaseError(code: begun, handle: handle) }
        let result: R
        do {
            result = try body(&self)
        } catch {
            if let commit: OpaquePointer = try? statement("COMMIT") { sqlite3_step(commit); sqlite3_reset(commit) }
            throw error
        }
        let commit: OpaquePointer = try statement("COMMIT")
        let committed: Int32 = sqlite3_step(commit)
        sqlite3_reset(commit)
        guard committed == SQLITE_DONE else { throw DatabaseError(code: committed, handle: handle) }
        return result
    }

    /// The `data_version` of `database`, `"main"` or an attached one: a number that changes whenever another
    /// connection, in this process or another, commits to it, so a context learns its container moved without
    /// reading a row.
    mutating func dataVersion(of database: String) throws -> Int64 {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let statement: OpaquePointer = try statement("PRAGMA \(database).data_version")
        defer { sqlite3_reset(statement) }
        let stepped: Int32 = sqlite3_step(statement)
        guard stepped == SQLITE_ROW else { throw DatabaseError(code: stepped, handle: handle) }
        return sqlite3_column_int64(statement, 0)
    }

    /// Settles in memory, as `type`, each of the container's rows of `table` waiting for a merge the server left,
    /// and keeps its value, or NULL for a deletion, in `temp."<table>.settled"`, where a list fetch reads it in place
    /// of the container's row. What was settled before is cleared first, as it may have merged since.
    ///
    /// None wait once `type` is registered on the container, which settles them on disk, so this is usually one
    /// look through the container's rows waiting to upload, through their index, that finds nothing and writes
    /// nothing. A missing table means none.
    mutating func settle<T: Codable & SendableMetatype>(_ table: String, as type: T.Type, using schema: Database.Schema) throws {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        // Nothing settled before has no table to clear.
        if let clear: OpaquePointer = try statement(ifTablesExist: #"DELETE FROM temp."\#(table).settled""#) {
            let cleared: Int32 = sqlite3_step(clear)
            sqlite3_reset(clear)
            guard cleared == SQLITE_DONE else { throw DatabaseError(code: cleared, handle: handle) }
            settled.remove(table)
        }

        // A merge waits on a row with a change of its own, so the index of rows waiting to upload finds them. One
        // that already failed keeps its value, as reconciling it would fail again.
        let sql: String = #"""
            SELECT schema, modified, failure, ours, theirs, base, tag, id FROM container."\#(table)"
            WHERE ours IS NOT NULL AND base IS NOT NULL AND failure IS NULL
            """#
        guard let waiting: OpaquePointer = try statement(ifTablesExist: sql) else { return }
        var rows: [Database.Row] = []
        do {
            defer { sqlite3_reset(waiting) }
            var stepped: Int32 = sqlite3_step(waiting)
            while stepped == SQLITE_ROW {
                rows.append(row(try rowID(waiting, 7), from: waiting))
                stepped = sqlite3_step(waiting)
            }
            guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
        }
        for var row in rows {
            row.reconcile(as: type, using: schema)
            try cachePreview(row.value, id: row.id, in: table)
        }
    }

    /// A NULL preview masks a deleted row. A draft preview replaces any pending server merge for its ID.
    mutating func cachePreview(_ value: Data?, id: Database.Row.ID, in table: String) throws {
        guard let handle else { throw DatabaseError.closed }
        if !settled.contains(table) {
            let sql = #"CREATE TABLE IF NOT EXISTS temp."\#(table).settled" (id ANY PRIMARY KEY NOT NULL, ours BLOB, theirs BLOB) STRICT"#
            let code = sqlite3_exec(handle, sql, nil, nil, nil)
            guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
            settled.insert(table)
        }
        let insert = try statement(#"INSERT OR REPLACE INTO temp."\#(table).settled" (id, ours) VALUES (?1, ?2)"#)
        defer { sqlite3_reset(insert); sqlite3_clear_bindings(insert) }
        var code = try bind(id, to: insert, at: 1)
        if code == SQLITE_OK { code = bind(value, to: insert, at: 2) }
        guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
        let result = sqlite3_step(insert)
        guard result == SQLITE_DONE else { throw DatabaseError(code: result, handle: handle) }
    }

    /// The drafts in `table` made from a value the container has moved on from: those whose `base` is not the
    /// container's value for their id, or whose container row waits for a merge, which only settling can tell.
    /// These drafts need a preview for lists and counts. A missing table means none.
    ///
    /// One join of the drafts with the container's rows by id, so it costs a lookup per draft, however many rows
    /// the container holds.
    mutating func fetchStale(in table: String) throws -> [Database.Row] {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        // The container's value as `Row.value` reads it: `ours`, unless a tombstone, otherwise `theirs`.
        let sql: String = #"""
            SELECT draft.schema, draft.modified, draft.failure, draft.ours, draft.theirs, draft.base, draft.tag, draft.id
            FROM main."\#(table)" AS draft LEFT JOIN container."\#(table)" AS saved ON saved.id = draft.id
            WHERE saved.base IS NOT NULL
                OR draft.base IS NOT (CASE WHEN saved.ours = x'00' THEN NULL ELSE coalesce(saved.ours, saved.theirs) END)
            """#
        guard let statement: OpaquePointer = try self.statement(ifTablesExist: sql) else { return [] }
        defer { sqlite3_reset(statement) }

        var rows: [Database.Row] = []
        var stepped: Int32 = sqlite3_step(statement)
        while stepped == SQLITE_ROW {
            rows.append(row(try rowID(statement, 7), from: statement))
            stepped = sqlite3_step(statement)
        }
        guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
        return rows
    }

    /// The expression a list fetch filters and sorts on: a row's document, its `ours`, or `theirs` while it has no
    /// change of its own, as ``Database/Row/value`` reads it but for a deletion, which the fetch tests for itself.
    ///
    ///     let query: PredicateSQL = try PredicateSQL(predicate, on: Database.Connection.document)
    ///
    /// Written out in every condition rather than named once in a subquery, because SQLite uses an index on an
    /// expression only where a query spells that same expression on the table's own columns: an index on
    /// `(coalesce(ours, theirs) ->> '$.lastName')` serves a sort by `lastName` written this way, and not one written
    /// on an alias. Not `value`, which `json_each` names a column of its own, so a list's subquery would read that.
    static let document: String = "coalesce(ours, theirs)"

    /// The kept statement, bound, that reads `selecting`, such as ``document`` or `count(*)`, over the rows a context
    /// shows in `table`, those `predicate` selects or all, sorted by `order` then by id, at most `limit`, in one query
    /// over the context's drafts, the rows ``settle(_:as:using:)`` kept, and the container's rows: each id's preview when
    /// it has one, otherwise its draft, otherwise the container's, and never a deletion. Nil when no source
    /// holds a row. The caller steps it, then resets it and clears its bindings.
    ///
    /// `predicate` and `order` read ``document``, so an index the container has on an expression they spell serves
    /// them.
    ///
    /// Each source is one arm of a `UNION ALL`, with the condition written into each arm, so SQLite tests every row
    /// where it reads it; its constants are numbered parameters, so each binds once however many arms spell it. A
    /// source with no rows has no arm, and nothing checks for its ids: with no drafts, the query reads the container
    /// alone, as a query of one table, which an index can answer outright. With drafts, the container's arm is sorted
    /// and limited on its own as well, since only its first `limit` rows can make the page: through an index, it stops
    /// there rather than reading the table.
    ///
    /// Which sources hold rows is known without reading them: the drafts' tables written since they were last
    /// cleared, ``Connection/changed``, and the tables settled, ``Connection/settled``. The container's table is read
    /// unless it is not made yet.
    private mutating func list(_ table: String, where predicate: PredicateSQL?, orderedBy order: [String], limit: Int?, selecting: String) throws -> OpaquePointer? {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let drafted: Bool = changed.contains(table)
        let settled: Bool = self.settled.contains(table)
        let arguments: [any Sendable] = predicate?.arguments ?? []

        // Every arm's test: a value, not a deletion, that the predicate selects. Each source has `ours` and `theirs`,
        // so the same text serves them all.
        let document: String = Database.Connection.document
        let test: String = "\(document) IS NOT NULL AND \(document) != x'00'" + (predicate.map { (predicate: PredicateSQL) -> String in " AND " + predicate.condition } ?? "")
        let sorted: String = order.isEmpty ? "" : " ORDER BY " + order.joined(separator: ", ") + ", id"
        // The limit's parameter follows the predicate's constants, the same one wherever it is spelled.
        let limited: String = limit == nil ? "" : " LIMIT ?\(arguments.count + 1)"
        // Each source's rows, leaving out the ids an earlier source holds: a cached preview takes priority over
        // a draft, and either masks the container even when the visible value is a deletion.
        let notDrafted: String = #"NOT EXISTS (SELECT 1 FROM main."\#(table)" AS draft WHERE draft.id = shown.id)"#
        let notSettled: String = #"NOT EXISTS (SELECT 1 FROM temp."\#(table).settled" AS settled WHERE settled.id = shown.id)"#
        var arms: [String] = []
        if settled { arms.append(#"SELECT id, ours, theirs FROM temp."\#(table).settled" AS shown WHERE "# + test) }
        if drafted { arms.append(#"SELECT id, ours, theirs FROM main."\#(table)" AS shown WHERE "# + (settled ? notSettled + " AND " : "") + test) }
        // The container's rows, from `FROM` on.
        let saving: String = #"FROM container."\#(table)" AS shown WHERE "# + (drafted ? notDrafted + " AND " : "") + (settled ? notSettled + " AND " : "") + test
        // The container alone is one table, sorted and limited as it is read. Beside other arms, only its first
        // `limit` rows can make the page, so its arm stops there, in a subquery of its own, as an arm of a compound
        // cannot sort alone.
        let sql: String = arms.isEmpty
            ? "SELECT \(selecting) " + saving + sorted + limited
            : "SELECT \(selecting) FROM (" + (arms + ["SELECT * FROM (SELECT id, ours, theirs \(saving)\(limit == nil ? "" : sorted + limited))"]).joined(separator: " UNION ALL ") + ")" + sorted + limited
        var compiled: OpaquePointer? = try self.statement(ifTablesExist: sql)
        if compiled == nil, !arms.isEmpty {
            // The container's table is not made until its type is first saved: the other arms alone.
            compiled = try self.statement("SELECT \(selecting) FROM (" + arms.joined(separator: " UNION ALL ") + ")" + sorted + limited)
        }
        guard let statement: OpaquePointer = compiled else { return nil }

        // Each constant once, in its numbered place, then the limit. Each bind runs only while the ones before it
        // succeeded, so the first error is the one thrown.
        var code: Int32 = SQLITE_OK
        for (offset, argument): (Int, any Sendable) in arguments.enumerated() where code == SQLITE_OK {
            let index: Int32 = Int32(offset + 1)
            switch argument {
            case let integer as Int64: code = sqlite3_bind_int64(statement, index, integer)
            case let number as Double: code = sqlite3_bind_double(statement, index, number)
            case let text as String: code = sqlite3_bind_text(statement, index, text, Int32(text.utf8.count), transient)
            case let jsonb as Data: code = bind(jsonb, to: statement, at: index)
            default: code = sqlite3_bind_null(statement, index)
            }
        }
        if code == SQLITE_OK, let limit { code = sqlite3_bind_int64(statement, Int32(arguments.count + 1), Int64(limit)) }
        guard code == SQLITE_OK else {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            throw DatabaseError(code: code, handle: handle)
        }
        return statement
    }

    /// The values of `type` a context shows in `table`, those `predicate` selects or all, sorted by `order` then by
    /// id, at most `limit`, as ``list(_:where:orderedBy:limit:selecting:)`` reads them. A value that does not decode as
    /// `type` is never returned.
    ///
    ///     let query: PredicateSQL = try PredicateSQL(predicate, on: Database.Connection.document)
    ///     let notes: [Note] = try drafts.fetch(Note.self, in: "Note", where: query, orderedBy: ["(coalesce(ours, theirs) ->> '$.title') COLLATE SWIFT"], limit: 50)
    ///
    /// Only the rows returned are decoded, straight from SQLite's buffer, into values that share nothing with the
    /// connection, so they can leave its lock.
    mutating func fetch<T: Decodable & SendableMetatype>(_ type: T.Type, in table: String, where predicate: PredicateSQL?, orderedBy order: [String], limit: Int?) throws -> sending [T] {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        guard let statement: OpaquePointer = try list(table, where: predicate, orderedBy: order, limit: limit, selecting: Database.Connection.document) else {
            return []
        }
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }

        var values: [T] = []
        let decoder: JSONBDecoder = JSONBDecoder()
        var stepped: Int32 = sqlite3_step(statement)
        while stepped == SQLITE_ROW {
            // Decoded in place, from SQLite's buffer, which the next step frees. A decoded value copies all it reads,
            // so none points into the buffer; the buffer's address is taken as a number for that reason, so the
            // compiler does not tie the values to the connection, whose statement owns the buffer, and lets them leave
            // its lock. Copying each document into a `Data` first would do the same at a copy per value.
            let address: Int = Int(bitPattern: sqlite3_column_blob(statement, 0))
            let count: Int = Int(sqlite3_column_bytes(statement, 0))
            if let bytes: UnsafeRawPointer = UnsafeRawPointer(bitPattern: address),
               let value: T = try? decoder.decode(type, from: UnsafeRawBufferPointer(start: bytes, count: count)) {
                values.append(value)
            }
            stepped = sqlite3_step(statement)
        }
        guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
        return values
    }

    /// How many values a context shows in `table`, those `predicate` selects or all, as
    /// ``list(_:where:orderedBy:limit:selecting:)`` counts them: SQLite counts, through an index where one serves, and
    /// nothing is decoded. A value that would not decode counts, as SQLite cannot tell.
    ///
    ///     let open: Int = try drafts.count(in: "Note", where: query)
    mutating func count(in table: String, where predicate: PredicateSQL?) throws -> Int {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        guard let statement: OpaquePointer = try list(table, where: predicate, orderedBy: [], limit: nil, selecting: "count(*)") else { return 0 }
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        let stepped: Int32 = sqlite3_step(statement)
        guard stepped == SQLITE_ROW else { throw DatabaseError(code: stepped, handle: handle) }
        return Int(sqlite3_column_int64(statement, 0))
    }
}

extension Database.Context {
    // MARK: Reading for a server

    /// The rows waiting to upload, oldest change first, with the table each belongs to, read from the container's
    /// last commit.
    ///
    ///     let pending: [(type: String, row: Database.Row)] = try context.fetchPending(limit: 400)
    ///     for (type, row) in pending {
    ///         // Upload `try row.json`, or a deletion when it is nil, with `row.tag` as the precondition.
    ///     }
    ///
    /// A row whose `theirs` is nil has no version on the server: it was created here, or restored here after the
    /// server deleted it. Upload it as a new record. Its `tag`, if any, describes the server's deletion, not a
    /// version to update.
    ///
    /// `type` is a table name, as ``Database/tableName(for:)`` writes it, to fetch from one type; nil fetches from
    /// every type. `limit` caps the rows read from each table, and the whole result; nil, or a negative limit, reads
    /// them all.
    ///
    /// It only reads. A row waiting to merge, ``Database/Row/needsMerge``, is skipped: its type is not registered
    /// yet, as a registered type's rows merge as they download, and it uploads once the type is registered. A row
    /// with a failure is skipped too, until the app resolves it.
    /// - Throws: A ``DatabaseError`` for a table name that is empty, holds a double quote, or begins with `sqlite_` or `_`,
    ///   or a database error.
    func fetchPending(type: String? = nil, limit: Int? = nil) throws -> [(type: String, row: Database.Row)] {
        if let type { try validate(type) }
        // Read through the container's file attached to the drafts, in one snapshot, as a list fetch reads: never
        // waiting on the container's writer, so a sync's download on another thread goes on while it uploads.
        return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> [(type: String, row: Database.Row)] in
            try drafts.snapshot { (drafts: inout Database.Connection) throws -> [(type: String, row: Database.Row)] in
                guard let handle: OpaquePointer = drafts.handle else { throw DatabaseError.closed }
                // One table, or every table the container has created.
                let tables: [String] = try type.map { (type: String) -> [String] in [type] } ?? drafts.tables(of: "container")

                // The partial index on `modified` holds exactly the rows with `ours`, already in order.
                var found: [(type: String, row: Database.Row)] = []
                for table: String in tables {
                    let sql: String = #"SELECT schema, modified, failure, ours, theirs, base, tag, id FROM container."\#(table)" WHERE ours IS NOT NULL AND failure IS NULL AND base IS NULL ORDER BY modified LIMIT ?1"#
                    guard let statement: OpaquePointer = try drafts.statement(ifTablesExist: sql) else { continue }
                    defer { sqlite3_reset(statement) }
                    // A negative limit is no limit.
                    let bound: Int32 = sqlite3_bind_int64(statement, 1, Int64(limit ?? -1))
                    guard bound == SQLITE_OK else { throw DatabaseError(code: bound, handle: handle) }
                    var stepped: Int32 = sqlite3_step(statement)
                    while stepped == SQLITE_ROW {
                        found.append((type: table, row: row(try rowID(statement, 7), from: statement)))
                        stepped = sqlite3_step(statement)
                    }
                    guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
                }
                if tables.count > 1 { found.sort { $0.row.modified < $1.row.modified } }
                if let limit, limit >= 0, found.count > limit { found.removeLast(found.count - limit) }
                return found
            }
        }
    }

    /// The token last saved for `zone`, or nil when there is none, so a fetch of changes starts from the beginning.
    /// Read from the container's last commit, as ``fetchPending(type:limit:)`` reads; a token waiting in this context
    /// is not saved yet.
    ///
    ///     let token: Data? = try context.fetchToken(zone: "Notes")
    ///
    /// A server hands back one token per batch rather than one per record: a `CKServerChangeToken` per CloudKit zone,
    /// or a REST server's "changes since" cursor. `zone` names whose feed it is; nil is a feed of the whole database,
    /// and is the same as `""`.
    /// - Throws: A database error.
    func fetchToken(zone: String? = nil) throws -> Data? {
        try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Data? in
            guard let handle: OpaquePointer = drafts.handle else { throw DatabaseError.closed }
            guard let statement: OpaquePointer = try drafts.statement(ifTablesExist: #"SELECT token FROM container."_tokens" WHERE zone = ?1"#) else { return nil }
            defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
            let name = zone ?? ""
            let bound: Int32 = sqlite3_bind_text(statement, 1, name, Int32(name.utf8.count), transient)
            guard bound == SQLITE_OK else { throw DatabaseError(code: bound, handle: handle) }
            let stepped: Int32 = sqlite3_step(statement)
            if stepped == SQLITE_DONE { return nil }
            guard stepped == SQLITE_ROW else { throw DatabaseError(code: stepped, handle: handle) }
            return blob(statement, 0)
        }
    }
}
