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
    /// It writes only the rows ``settle(_:)`` keeps in `temp`. The drafts in `main` keep no journal to roll back, so
    /// no draft is written inside it.
    mutating func snapshot<R>(_ body: (inout Database.Connection) throws -> sending R) throws -> sending R {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        // Deferred: the container's snapshot is taken by the first statement that reads it.
        let begin: OpaquePointer = try statement("BEGIN")
        let begun: Int32 = sqlite3_step(begin)
        sqlite3_reset(begin)
        guard begun == SQLITE_DONE else { throw DatabaseError(code: begun, handle: handle) }
        do {
            let result: R = try body(&self)
            let commit: OpaquePointer = try statement("COMMIT")
            let committed: Int32 = sqlite3_step(commit)
            sqlite3_reset(commit)
            guard committed == SQLITE_DONE else { throw DatabaseError(code: committed, handle: handle) }
            return result
        } catch {
            // What was settled may have rolled back with it, so the next list fetch settles again.
            checked.removeAll()
            settled.removeAll()
            // Some errors end the transaction themselves. Otherwise it rolls back here, and the first error is thrown.
            if sqlite3_get_autocommit(handle) == 0 {
                sqlite3_exec(handle, "ROLLBACK", nil, nil, nil)
            }
            throw error
        }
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

    /// Settles in memory each row of the container's table for `schema` that waits for a merge the server left, and
    /// keeps its value, or NULL for a deletion, in `temp."<table>.settled"`, where a list fetch reads it in place of
    /// the container's row. What was settled before is cleared first, as it may have merged since.
    ///
    /// Another connection, such as an extension's that downloads with no type registered, can leave such rows at any
    /// time. Usually this is one look through the rows waiting to merge, through their index, that finds none and
    /// writes nothing. A missing table means none.
    mutating func settle(_ schema: Database.Schema) throws {
        let table: String = schema.table
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        // Nothing settled before has no table to clear.
        if let clear: OpaquePointer = try statement(ifTablesExist: #"DELETE FROM temp."\#(table).settled""#) {
            let cleared: Int32 = sqlite3_step(clear)
            sqlite3_reset(clear)
            guard cleared == SQLITE_DONE else { throw DatabaseError(code: cleared, handle: handle) }
            settled.remove(table)
        }

        // Through the `waiting` index: failed rows wait for the app, and rows with no base merge nothing.
        let sql: String = #"""
            SELECT schema, modified, failure, ours, theirs, base, tag, upload, id FROM container."\#(table)"
            WHERE ours IS NOT NULL AND base IS NOT NULL AND failure IS NULL
            """#
        guard let waiting: OpaquePointer = try statement(ifTablesExist: sql) else { return }
        var rows: [Database.Row] = []
        do {
            defer { sqlite3_reset(waiting) }
            var stepped: Int32 = sqlite3_step(waiting)
            while stepped == SQLITE_ROW {
                rows.append(Self.row(try Self.rowID(waiting, 8), from: waiting))
                stepped = sqlite3_step(waiting)
            }
            guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
        }
        guard !rows.isEmpty else { return }

        // Shaped as a row, `ours` holding the settled value, so a list fetch's test reads it as it reads the others.
        let create: String = #"CREATE TABLE IF NOT EXISTS temp."\#(table).settled" (id ANY PRIMARY KEY NOT NULL, ours BLOB, theirs BLOB) STRICT"#
        let created: Int32 = sqlite3_exec(handle, create, nil, nil, nil)
        guard created == SQLITE_OK else { throw DatabaseError(code: created, handle: handle) }
        let insert: OpaquePointer = try statement(#"INSERT INTO temp."\#(table).settled" (id, ours) VALUES (?1, ?2)"#)
        for row: Database.Row in rows {
            let settled: Database.Row = row.resolved(using: schema)
            defer { sqlite3_reset(insert); sqlite3_clear_bindings(insert) }
            var code: Int32 = try Self.bind(settled.id, to: insert, at: 1)
            if code == SQLITE_OK { code = Self.bind(settled.value, to: insert, at: 2) }
            guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
            let stepped: Int32 = sqlite3_step(insert)
            guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
        }
        self.settled.insert(table)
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
    /// over the context's drafts, the rows ``settle(_:)`` kept, and the container's rows: each id's draft when
    /// it has one, otherwise its settled value, otherwise the container's, and never a deletion. Nil when no source
    /// holds a row. The caller steps it, then resets it.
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
        let prefix: String = try relationshipTables(predicate?.related ?? [])
        let test: String = "\(document) IS NOT NULL AND \(document) != x'00'" + (predicate.map { (predicate: PredicateSQL) -> String in " AND " + predicate.condition } ?? "")
        let sorted: String = order.isEmpty ? "" : " ORDER BY " + order.joined(separator: ", ") + ", id"
        // The limit's parameter follows the predicate's constants, the same one wherever it is spelled.
        let limited: String = limit == nil ? "" : " LIMIT ?\(arguments.count + 1)"
        // Each source's rows, leaving out the ids an earlier source holds: a draft replaces its row, and a draft or
        // settled row that is a deletion hides it, as the test drops it.
        let notDrafted: String = #"NOT EXISTS (SELECT 1 FROM main."\#(table)" AS draft WHERE draft.id = shown.id)"#
        let notSettled: String = #"NOT EXISTS (SELECT 1 FROM temp."\#(table).settled" AS settled WHERE settled.id = shown.id)"#
        var arms: [String] = []
        if drafted { arms.append(#"SELECT id, ours, theirs FROM main."\#(table)" AS shown WHERE "# + test) }
        if settled { arms.append(#"SELECT id, ours, theirs FROM temp."\#(table).settled" AS shown WHERE "# + (drafted ? notDrafted + " AND " : "") + test) }
        // The container's rows, from `FROM` on.
        let saving: String = #"FROM container."\#(table)" AS shown WHERE "# + (drafted ? notDrafted + " AND " : "") + (settled ? notSettled + " AND " : "") + test
        // The container alone is one table, sorted and limited as it is read. Beside other arms, only its first
        // `limit` rows can make the page, so its arm stops there, in a subquery of its own, as an arm of a compound
        // cannot sort alone.
        let sql: String = arms.isEmpty
            ? "SELECT \(selecting) " + saving + sorted + limited
            : "SELECT \(selecting) FROM (" + (arms + ["SELECT * FROM (SELECT id, ours, theirs \(saving)\(limit == nil ? "" : sorted + limited))"]).joined(separator: " UNION ALL ") + ")" + sorted + limited
        let statement: OpaquePointer
        do { statement = try self.statement(listing: prefix + sql) }
        catch let error as DatabaseError where error.message.hasPrefix("no such table") {
            // The container's table is not made yet: the other sources alone.
            guard !arms.isEmpty else { return nil }
            statement = try self.statement(listing: prefix + "SELECT \(selecting) FROM (" + arms.joined(separator: " UNION ALL ") + ")" + sorted + limited)
        }

        // Each constant once, in its numbered place, then the limit. Each bind runs only while the ones before it
        // succeeded, so the first error is the one thrown.
        var code: Int32 = SQLITE_OK
        for (offset, argument): (Int, any Sendable) in arguments.enumerated() where code == SQLITE_OK {
            let index: Int32 = Int32(offset + 1)
            switch argument {
            case let integer as Int64: code = sqlite3_bind_int64(statement, index, integer)
            case let number as Double: code = sqlite3_bind_double(statement, index, number)
            case let text as String: code = sqlite3_bind_text(statement, index, text, Int32(text.utf8.count), Database.Connection.transient)
            case let jsonb as Data: code = Self.bind(jsonb, to: statement, at: index)
            default: code = sqlite3_bind_null(statement, index)
            }
        }
        if code == SQLITE_OK, let limit { code = sqlite3_bind_int64(statement, Int32(arguments.count + 1), Int64(limit)) }
        guard code == SQLITE_OK else {
            let error: DatabaseError = DatabaseError(code: code, handle: handle)
            sqlite3_clear_bindings(statement)
            throw error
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
    /// Each value is decoded in place, from SQLite's own buffer. A value that does not decode, or decodes with another
    /// id, takes no place in the limit: when a sorted page meets one, the query runs once more in the same snapshot,
    /// without a limit, skipping the rows already read, as the id breaks every tie in its order.
    mutating func fetch<T: Decodable & SendableMetatype>(_ type: T.Type, in table: String, where predicate: PredicateSQL?, orderedBy order: [String], limit: Int?) throws -> sending [T] {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        if limit == 0 { return [] }
        // A sorted page lets SQLite keep only the first `limit` rows as it sorts. Unsorted, one pass reads rows until
        // enough decode, so it needs no limit.
        var bound: Int? = order.isEmpty ? nil : limit
        var skipped: Int = 0
        var values: [T] = []
        let decoder: JSONBDecoder = JSONBDecoder(assetsDirectory: assetsDirectory)
        while let statement: OpaquePointer = try list(table, where: predicate, orderedBy: order, limit: bound, selecting: Database.Connection.document + ", id") {
            defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
            var read: Int = 0
            var stepped: Int32 = sqlite3_step(statement)
            while stepped == SQLITE_ROW {
                read += 1
                // Its address passes through an `Int`, so the value decoded from it does not share the statement's
                // isolation region and can be sent to the caller.
                let address: Int = Int(bitPattern: sqlite3_column_blob(statement, 0))
                if read > skipped, let bytes: UnsafeRawPointer = UnsafeRawPointer(bitPattern: address) {
                    let count: Int = Int(sqlite3_column_bytes(statement, 0))
                    if let value: T = try? decoder.decode(type, from: UnsafeRawBufferPointer(start: bytes, count: count)),
                       Database.Row.matches(value, id: try Self.rowID(statement, 1)) {
                        values.append(value)
                        if values.count == limit { return values }
                    }
                }
                stepped = sqlite3_step(statement)
            }
            guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
            // A full page short of values hid unreadable rows: read on past them, once.
            guard let page: Int = bound, read == page else { break }
            skipped = read
            bound = nil
        }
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

    /// The rows to upload, oldest change first, with the table each belongs to, each with its ``Database/Row/upload``:
    /// what to send, the key to send it under, and the tag the save must name.
    ///
    ///     let pending: [(type: String, row: Database.Row)] = try context.fetchPending(limit: 400)
    ///     for (type, row) in pending {
    ///         guard let upload: Database.Row.Upload = row.upload else { continue }
    ///         // Send `try upload.json`, or a deletion when it is nil, under `upload.key`, naming `upload.expected`.
    ///     }
    ///
    /// An upload whose answer never came, as when the connection dropped or the app quit, is handed out again exactly
    /// as it was, before any new one: the server answers a key it already saved with the tag it saved it as, so a
    /// lost answer never saves a change twice, and a change made since waits for that answer to upload from it. Every
    /// other row with a change of its own gets a new upload of its value now, kept in the container until its answer
    /// is received with ``insert(uploaded:tag:type:)``, ``insert(failure:uploaded:type:)`` or
    /// ``insert(conflicted:type:)``. Until then, a server version that arrives for that row waits beside it, unmerged,
    /// since only the answer says whether that version already holds what was sent.
    ///
    /// `type` is a table name, as ``Database/tableName(for:)`` writes it, to fetch from one type; nil fetches from
    /// every type. `limit` caps the rows read from each table, and the whole result; nil, or a negative limit, reads
    /// them all.
    ///
    /// This skips failures and pending merges. If another connection downloads unregistered records, register their
    /// types again before collecting uploads to settle that work. Making new uploads writes the container, so this
    /// waits on its writer.
    /// - Throws: A ``DatabaseError`` for a table name that is empty, holds a double quote, or begins with `sqlite_` or `_`,
    ///   or a database error.
    func fetchPending(type: String? = nil, limit: Int? = nil) throws -> [(type: String, row: Database.Row)] {
        try requireOpen()
        if let type { try validate(type) }
        return try container.transaction { (connection: inout Database.Connection) throws -> [(type: String, row: Database.Row)] in
            guard let handle: OpaquePointer = connection.handle else { throw DatabaseError.closed }
            // One table, or every table the container has created.
            let tables: [String] = try type.map { (type: String) -> [String] in [type] } ?? connection.tables()

            // Unanswered uploads, then rows with a change and none in flight, each through its partial index on
            // `modified`.
            var found: [(type: String, row: Database.Row)] = []
            for table: String in tables {
                let sending: String = #"SELECT schema, modified, failure, ours, theirs, base, tag, upload, id FROM main."\#(table)" WHERE upload IS NOT NULL ORDER BY modified LIMIT ?1"#
                let ready: String = #"SELECT schema, modified, failure, ours, theirs, base, tag, upload, id FROM main."\#(table)" WHERE ours IS NOT NULL AND failure IS NULL AND base IS NULL AND upload IS NULL ORDER BY modified LIMIT ?1"#
                for sql: String in [sending, ready] {
                    guard let statement: OpaquePointer = try connection.statement(ifTablesExist: sql) else { break }
                    defer { sqlite3_reset(statement) }
                    // A negative limit is no limit.
                    let bound: Int32 = sqlite3_bind_int64(statement, 1, Int64(limit ?? -1))
                    guard bound == SQLITE_OK else { throw DatabaseError(code: bound, handle: handle) }
                    var stepped: Int32 = sqlite3_step(statement)
                    while stepped == SQLITE_ROW {
                        found.append((type: table, row: Database.Connection.row(try Database.Connection.rowID(statement, 8), from: statement)))
                        stepped = sqlite3_step(statement)
                    }
                    guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
                }
            }
            // Unanswered uploads first, then by change; only those handed out get a new upload.
            found.sort { ($0.row.upload == nil ? 1 : 0, $0.row.modified) < ($1.row.upload == nil ? 1 : 0, $1.row.modified) }
            if let limit, limit >= 0, found.count > limit { found.removeLast(found.count - limit) }
            for index: Int in found.indices where found[index].row.upload == nil {
                let row: Database.Row = found[index].row
                guard let ours: Data = row.ours else { continue }
                let upload: Database.Row.Upload = Database.Row.Upload(key: UUID(), tag: row.tag, creates: row.theirs == nil, sent: ours)
                try connection.update(upload: upload, id: row.id, in: found[index].type)
                found[index].row.upload = upload
            }
            return found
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
        try requireOpen()
        return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Data? in
            guard let handle: OpaquePointer = drafts.handle else { throw DatabaseError.closed }
            guard let statement: OpaquePointer = try drafts.statement(ifTablesExist: #"SELECT token FROM container."_tokens" WHERE zone = ?1"#) else { return nil }
            defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
            let name: String = zone ?? ""
            let bound: Int32 = sqlite3_bind_text(statement, 1, name, Int32(name.utf8.count), Database.Connection.transient)
            guard bound == SQLITE_OK else { throw DatabaseError(code: bound, handle: handle) }
            let stepped: Int32 = sqlite3_step(statement)
            if stepped == SQLITE_DONE { return nil }
            guard stepped == SQLITE_ROW else { throw DatabaseError(code: stepped, handle: handle) }
            return Database.Connection.blob(statement, 0)
        }
    }
}
