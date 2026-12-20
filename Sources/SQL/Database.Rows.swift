#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Synchronization
import Versioning

extension Database {
    /// The most indexes list fetches build on one table. Each index costs every save that writes a row of the table
    /// about a tenth more, so a table keeps the ones its fetches ask for, and one no longer asked for gives way.
    static let indexesPerTable: Int = 6

    /// Builds the index on `columns` of `table` that a list fetch of this shape reads through, the second time a fetch
    /// asks for it in this launch: so a search run once never costs every later save an index, and the fetches an app
    /// repeats are fast from their second run. The index stays in the file, so later launches start with it.
    ///
    ///     database.index(["(coalesce(ours, theirs) ->> '$.lastName') COLLATE SWIFT ASC", "id"], on: "Person")
    ///     // CREATE INDEX "Person((coalesce(ours, theirs) ->> '$.lastName') COLLATE SWIFT ASC, id)" ON "Person" (…)
    ///
    /// The index is named by its columns, so a fetch finds one an earlier launch built, and one whose columns start
    /// with these, which serves the same shape, as a page's index serves a lookup by its sort. A table keeps at most
    /// ``indexesPerTable`` such indexes: when it has that many, one that no fetch has asked for in this launch is
    /// dropped to make room, and with none, nothing is built. None is built with a locale's collation, whose order
    /// changes with the locale, while the index keeps the old one. A table not written yet is asked about again at
    /// the next fetch.
    ///
    /// The one write outside a save: an index changes no row, so no context's value moves. Built on the writer only
    /// when it is free, as a fetch must not wait on a save or a sync, and asked about again at the next fetch when it is
    /// not. A failure to build, such as on a read-only file, is not the fetch's: the fetch reads without it.
    func index(_ columns: [String], on table: String) {
        guard !columns.isEmpty, !columns.contains(where: { (column: String) -> Bool in column.contains("COLLATE LOCALIZED") }) else { return }
        let name: String = "\(table)(\(columns.joined(separator: ", ")))"
        let asked: Bool? = indexes.withLock { (indexes: inout [String: Bool]) -> Bool? in
            let asked: Bool? = indexes[name]
            if asked == nil { indexes[name] = false }
            return asked
        }
        // Built on the second ask only: the first only counts, and a built one needs nothing.
        guard asked == false else { return }
        let settled: Bool? = connection.withLockIfAvailable { (connection: inout Connection) -> Bool in
            guard let handle: OpaquePointer = connection.handle else { return true }
            // The table's own row and its indexes' names.
            let statement: OpaquePointer
            do { statement = try connection.statement("SELECT name FROM main.sqlite_schema WHERE tbl_name = ?1") }
            catch { return true }
            defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
            guard sqlite3_bind_text(statement, 1, table, -1, transient) == SQLITE_OK else { return true }
            var names: [String] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                names.append(String(cString: sqlite3_column_text(statement, 0)))
            }
            // No table yet: asked about again once one is written.
            guard names.contains(table) else { return false }
            /// Whether the index named `built` serves the shape whose index is named `asked`: it is that index, or
            /// starts with its columns, as a page's index serves a lookup of the value it sorts by.
            func serves(_ built: String, _ asked: String) -> Bool {
                built == asked || built.hasPrefix(asked.dropLast() + ", ")
            }
            guard !names.contains(where: { (built: String) -> Bool in serves(built, name) }) else { return true }
            let built: [String] = names.filter { (name: String) -> Bool in name.hasPrefix(table + "(") }
            if built.count >= Database.indexesPerTable {
                // Full: one no fetch has asked for in this launch makes room, as an index an app still reads is asked
                // for every launch, and one it no longer reads, such as after an update changed its fetches, is not.
                let asked: [String] = indexes.withLock { (indexes: inout [String: Bool]) -> [String] in Array(indexes.keys) }
                guard let unused: String = built.first(where: { (built: String) -> Bool in
                    !asked.contains { (asked: String) -> Bool in serves(built, asked) }
                }) else { return true }
                let dropped: Int32 = sqlite3_exec(handle, #"DROP INDEX main."\#(unused.replacingOccurrences(of: "\"", with: "\"\""))""#, nil, nil, nil)
                guard dropped == SQLITE_OK else { return true }
            }
            let quoted: String = name.replacingOccurrences(of: "\"", with: "\"\"")
            sqlite3_exec(handle, #"CREATE INDEX IF NOT EXISTS main."\#(quoted)" ON "\#(table)" (\#(columns.joined(separator: ", ")))"#, nil, nil, nil)
            return true
        }
        if settled == true { indexes.withLock { (indexes: inout [String: Bool]) -> Void in indexes[name] = true } }
    }

    /// The table that holds values of `type`: its name as Swift writes it, without the module, so nested types
    /// keep their parent (`Order.Line`) and cannot collide.
    ///
    /// This is the one place table names come from.
    static func tableName<T>(for type: T.Type) -> String {
        let name: String = String(reflecting: type)
        guard let dot: String.Index = name.firstIndex(of: ".") else { return name }
        return String(name[name.index(after: dot)...])
    }

    /// Runs `body` inside one SQLite transaction, in one hold of the lock: BEGIN before it and COMMIT
    /// after it. If `body` throws, or the commit fails, the transaction rolls back and the error is rethrown.
    ///
    /// Every operation on a ``Connection`` plays by the same rules, so registering, a context's save, and a
    /// server's batch of changes are all transactions alike:
    /// - An operation finishes, or throws having written nothing. Letting the error escape `body` rolls the whole
    ///   transaction back; catching it, as a sync might for one bad record, keeps the rest.
    /// - An operation throws only when it cannot do what it was asked: a database error, invalid input such as a
    ///   table name or text that is not JSON, or a write made here that would lose data, a ``Database/Failure``.
    /// - A fact from the server never throws for one row's sake. Downloads, confirmations and registering store what they
    ///   were given and stamp any ``Database/Failure`` on its row, so one record cannot block the rest.
    ///
    /// A stamp written in a transaction that then rolls back is rolled back with it; the operation that wrote it writes
    /// it again.
    ///
    /// After the commit, the ``changeCounts`` of every table the transaction wrote move by one, still inside the lock,
    /// so counts move in the order transactions commit.
    ///
    /// The transaction is deferred, SQLite's default: it takes no lock until it first reads, and SQLite's write lock
    /// only when it first writes, so a transaction that only reads never blocks another connection's writer. One
    /// connection per database means nothing in this process can take the write lock first. Another process on the
    /// same file, such as an app extension, can: then the first write throws SQLITE_BUSY and the transaction rolls
    /// back, like any other error. `R` is `Sendable` because `Mutex.withLock(_:)` sends its result out of the lock.
    func transaction<R: Sendable>(_ body: (inout Connection) throws -> R) throws -> R {
        try connection.withLock { connection in
            guard let handle: OpaquePointer = connection.handle else { throw DatabaseError.closed }
            // Prepared once and kept, as every other statement is, so neither is parsed again per transaction.
            let begin: OpaquePointer = try connection.statement("BEGIN")
            let began: Int32 = sqlite3_step(begin)
            let beginError: DatabaseError? = began == SQLITE_DONE ? nil : DatabaseError(code: began, handle: handle)
            sqlite3_reset(begin)
            if let beginError { throw beginError }
            do {
                let result: R = try body(&connection)
                let commit: OpaquePointer = try connection.statement("COMMIT")
                let committed: Int32 = sqlite3_step(commit)
                let commitError: DatabaseError? = committed == SQLITE_DONE ? nil : DatabaseError(code: committed, handle: handle)
                sqlite3_reset(commit)
                if let commitError { throw commitError }
                if !connection.changed.isEmpty {
                    let changed: Set<String> = connection.changed
                    connection.changed.removeAll(keepingCapacity: true)
                    changeCounts.withLock { (counts: inout [String: Int]) -> Void in
                        for table: String in changed { counts[table, default: 0] += 1 }
                    }
                }
                return result
            } catch {
                // A failed COMMIT leaves the transaction open, so it rolls back too.
                sqlite3_exec(handle, "ROLLBACK", nil, nil, nil)
                // A table created inside the transaction is gone again, but a statement compiled against it would be
                // kept and fail on its next step instead of creating the table. Rolling back is rare, so every kept
                // statement is dropped and compiled again on next use.
                for statement: OpaquePointer in connection.statements.values { sqlite3_finalize(statement) }
                connection.statements = [:]
                // A type registered inside the transaction had its rows settled, and they are not anymore.
                connection.schemas = [:]
                // Nothing was written after all.
                connection.changed.removeAll(keepingCapacity: true)
                throw error
            }
        }
    }

    /// Merges `context`'s drafts and tokens into the database in one transaction, then clears them: the writer
    /// behind ``Context/save()``. Saving nothing does nothing.
    ///
    /// An app's draft, `ours` with no `tag`, is the app's edit, made from `base`: its type is registered first, then
    /// it is merged over the stored row by ``Connection/merge(_:over:into:using:)``, as every app write is. A
    /// ``Failure`` rolls the whole save back, is stamped on that draft, and is thrown.
    ///
    /// Every other draft is the server's latest word on one record: its version in `theirs`, nil for a deletion,
    /// with its `tag`, and any refusal in `failure`; or, for an upload's confirmation, what was sent in `ours`, with
    /// the new `tag`. Its `base` stays nil. A draft of a
    /// type registered on the database merges here, by the type's own rules, through ``Row/reconcile(as:using:)``. A
    /// draft of any other type is stored as the server sent it, with an edit made here waiting in `ours` and the
    /// version it was made from in `base`, and the same reconcile merges it when its type is registered. Server data
    /// never needs a registered type.
    ///
    /// | Stored row | Outcome |
    /// |---|---|
    /// | None | The server's version, validated and stamped once its type is registered; nothing for a deletion. |
    /// | In sync, or edited here to this same value | The server's version, in sync. |
    /// | Edited here | Merged with the server's version from the version the edit was made from, now or once the type is registered; a merge that fails is stamped and waits for the app. |
    ///
    /// A confirmation makes what was sent the server's version: in sync, unless the app changed the row again while
    /// the upload ran, and then that change, made from what was sent, waits to upload. A confirmed deletion removes
    /// the row, and a confirmation of a row removed since does nothing. A new server version clears
    /// any failure; a refusal is stamped after. A row left with neither `ours` nor `theirs` is removed.
    ///
    /// Each token is kept in this database's own `_tokens` table, which no type's table can be named, in the same
    /// transaction as the changes it ends; a nil token forgets its zone's.
    ///
    /// All or nothing: on any error nothing is written, the drafts stay, and the error is thrown.
    func save(_ context: Context) throws {
        // The context's lock first, then the database's, as every save takes them.
        try context.drafts.connection.withLock { (drafts: inout Connection) throws -> Void in
            var received: [(table: String, drafts: [Row])] = []
            for table: String in try drafts.tables() {
                let waiting: [Row] = try drafts.fetch(in: table)
                if !waiting.isEmpty { received.append((table: table, drafts: waiting)) }
            }
            let tokens: [String: Data?] = context.tokens.withLock { (tokens: inout [String: Data?]) -> [String: Data?] in tokens }
            guard !received.isEmpty || !tokens.isEmpty else { return }

            // The app's draft that failed to merge, to stamp once the save has rolled back.
            var failed: (table: String, id: Row.ID)? = nil
            do {
                try transaction { (connection: inout Connection) throws -> Void in
                    for (table, waiting) in received {
                        // The app's drafts register their type here first, as the app encoded them from it: the type the
                        // drafts met on insert. A draft of the app has `ours` and no `tag`; every server draft has a tag
                        // but a refusal, which has no `ours`.
                        if waiting.contains(where: { (draft: Row) -> Bool in draft.tag == nil && draft.ours != nil }),
                           let type: any (Codable & SendableMetatype).Type = drafts.schemas.values.first(where: { (schema: Schema) -> Bool in schema.table == table })?.type {
                            _ = try connection.schema(for: type)
                        }
                        // A type registered on this connection merges now. Any other is stored as the server sent it, and
                        // merges when its type is registered.
                        let schema: Schema? = connection.schemas.values.first { (schema: Schema) -> Bool in schema.table == table }
                        for draft: Row in waiting {
                            let stored: Row? = try connection.fetch(id: draft.id, in: table)
                            if draft.tag == nil, draft.ours != nil {
                                // The app's edit, merged over the stored row from the version it was made from, `base`.
                                guard let schema else { preconditionFailure("The app's drafts register their type before saving.") }
                                var edit: Row = draft
                                edit.schema = schema.id
                                failed = (table: table, id: draft.id)
                                try connection.merge(edit, over: stored, into: table, using: schema)
                                failed = nil
                                continue
                            }
                            var written: Row? = stored
                            if let tag: Data = draft.tag, draft.ours != nil {
                                // A confirmation: what was sent, `ours`, is the server's version now. A change the app
                                // made while the upload ran was made from it, so it stays, waiting to upload, with
                                // nothing to merge.
                                if var row: Row = stored {
                                    let sent: Data? = draft.value
                                    if row.value == sent { row.ours = nil }
                                    row.theirs = sent
                                    row.base = nil
                                    row.tag = tag
                                    row.failure = nil
                                    written = row
                                }
                            } else if let tag: Data = draft.tag {
                                let theirs: Data? = draft.theirs
                                if var row: Row = stored {
                                    if theirs != row.theirs { row.failure = nil }
                                    if row.ours == nil || row.value == theirs {
                                        // Nothing waiting here, or this device made the same change: the server's
                                        // version is the value.
                                        row.ours = nil
                                        row.base = nil
                                    } else if let base: Data = row.base {
                                        // Already waiting to merge from `base`: only the server's side moves, unless it
                                        // went back to `base`.
                                        if theirs == (base == Row.tombstone ? nil : base) { row.base = nil }
                                    } else if theirs != row.theirs {
                                        // An edit waits here, made from the server version before this one, or from
                                        // nothing: the merge's ancestor.
                                        row.base = row.theirs ?? Row.tombstone
                                    }
                                    row.theirs = theirs
                                    row.tag = tag
                                    if row.value != stored?.value { row.schema = nil }
                                    // A row still settled, such as the same version again under a new tag, needs no
                                    // decoding.
                                    if let schema, row.schema != schema.id || row.failure != nil || row.base != nil {
                                        row.reconcile(as: schema.type, using: schema)
                                    }
                                    written = row
                                } else if let theirs {
                                    var new: Row = Row(id: draft.id, schema: nil, modified: Date(), theirs: theirs, tag: tag)
                                    if let schema { new.reconcile(as: schema.type, using: schema) }
                                    written = new
                                }
                            }
                            // A refusal, stamped on whatever the draft left, so the row stops uploading until the app
                            // resolves it.
                            if let failure: Failure = draft.failure { written?.failure = failure }

                            guard let row: Row = written, row != stored else { continue }
                            if row.ours == nil && row.theirs == nil {
                                if stored != nil { _ = try connection.remove(id: row.id, from: table) }
                            } else {
                                try connection.insert(row, into: table)
                            }
                        }
                    }

                    // The tokens, with the changes they end. A nil zone is stored as "", as SQLite would let many NULLs
                    // share a primary key.
                    guard let handle: OpaquePointer = connection.handle else { throw DatabaseError.closed }
                    for (zone, token) in tokens {
                        let sql: String = token == nil
                            ? #"DELETE FROM "_tokens" WHERE zone = ?1"#
                            : #"INSERT INTO "_tokens" (zone, token) VALUES (?1, ?2) ON CONFLICT (zone) DO UPDATE SET token = excluded.token"#
                        let statement: OpaquePointer
                        do { statement = try connection.statement(sql) }
                        catch let error as DatabaseError where error.message.hasPrefix("no such table") {
                            // Nothing to forget yet.
                            guard token != nil else { continue }
                            let create: String = #"CREATE TABLE "_tokens" (zone TEXT PRIMARY KEY NOT NULL, token BLOB NOT NULL) STRICT"#
                            let created: Int32 = sqlite3_exec(handle, create, nil, nil, nil)
                            guard created == SQLITE_OK else { throw DatabaseError(code: created, handle: handle) }
                            statement = try connection.statement(sql)
                        }
                        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
                        var code: Int32 = sqlite3_bind_text(statement, 1, zone, -1, transient)
                        if code == SQLITE_OK, let token { code = bind(token, to: statement, at: 2) }
                        guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
                        let stepped: Int32 = sqlite3_step(statement)
                        guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
                    }
                }
            } catch let failure as Failure {
                // Rolled back, every draft kept; the app's draft that failed says why.
                if let failed, var draft: Row = try drafts.fetch(id: failed.id, in: failed.table) {
                    draft.failure = failure
                    try drafts.insert(draft, into: failed.table)
                }
                throw failure
            }

            // Saved: the drafts are done with.
            try drafts.removeAll()
            context.tokens.withLock { (tokens: inout [String: Data?]) -> Void in tokens = [:] }
        }
    }

    /// The row with `id` in `table`, or nil when there is none.
    ///
    /// A table is created by the first write of its type, so a missing table means no rows rather than an error.
    func fetch(id: Row.ID, in table: String) throws -> Row? {
        try connection.withLock { connection in try connection.fetch(id: id, in: table) }
    }
}

extension Database.Connection {
    /// The row with `id` in `table`, or nil when there is none, on a connection whose lock the caller holds, as
    /// inside ``Database/transaction(_:)``. A missing table means no rows rather than an error.
    ///
    /// `database` names where `table` is: `"main"`, this connection's own database, or one attached to it, as a
    /// context reads its container through `"container"`.
    mutating func fetch(id: Database.Row.ID, in table: String, of database: String = "main") throws -> Database.Row? {
        try withRow(id: id, in: table, of: database) { (statement: OpaquePointer) -> Database.Row in row(id, from: statement) }
    }

    /// Runs `body` on the row with `id` in `table` while SQLite still holds it, so its columns can be read in place,
    /// or returns nil when there is none. A missing table means no rows rather than an error.
    ///
    /// `body` gets the statement on its one result row, columns in order: schema, modified, failure, ours, theirs,
    /// base, tag. The statement is reset when `body` returns, so nothing read in place may outlive it, and nothing
    /// may be written until then.
    mutating func withRow<R>(id: Database.Row.ID, in table: String, of database: String = "main", _ body: (OpaquePointer) throws -> R) throws -> R? {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let sql: String = #"SELECT schema, modified, failure, ours, theirs, base, tag FROM \#(database)."\#(table)" WHERE id = ?1"#
        let statement: OpaquePointer
        do { statement = try self.statement(sql) }
        catch let error as DatabaseError where error.message.hasPrefix("no such table") { return nil }
        // Reset, not finalize: the statement is kept for the next call. Clearing frees the copied id.
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        let bound: Int32 = try bind(id, to: statement, at: 1)
        guard bound == SQLITE_OK else { throw DatabaseError(code: bound, handle: handle) }

        let stepped: Int32 = sqlite3_step(statement)
        if stepped == SQLITE_DONE { return nil }
        guard stepped == SQLITE_ROW else { throw DatabaseError(code: stepped, handle: handle) }
        return try body(statement)
    }

    /// Writes every field of `row` to `table`, replacing the row with the same id: an upsert, as a context's drafts
    /// are written. Creates the table the first time a type is written.
    mutating func insert(_ row: Database.Row, into table: String) throws {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let sql: String = #"""
            INSERT INTO main."\#(table)" (id, schema, modified, failure, ours, theirs, base, tag)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
            ON CONFLICT (id) DO UPDATE SET schema = excluded.schema, modified = excluded.modified,
                failure = excluded.failure, ours = excluded.ours, theirs = excluded.theirs, base = excluded.base,
                tag = excluded.tag
            """#
        let statement: OpaquePointer
        do { statement = try self.statement(sql) }
        catch let error as DatabaseError where error.message.hasPrefix("no such table") {
            // One STRICT table per type. `id` is ANY so it keeps the JSON scalar's own type: an integer id stays
            // an integer. The partial index finds the rows waiting to upload without scanning the others.
            let create: String = #"""
                CREATE TABLE main."\#(table)" (
                    id ANY PRIMARY KEY NOT NULL, schema BLOB, modified INTEGER NOT NULL,
                    failure TEXT, ours BLOB, theirs BLOB, base BLOB, tag BLOB
                ) STRICT;
                CREATE INDEX main."\#(table).pending" ON "\#(table)" (modified) WHERE ours IS NOT NULL;
                """#
            let created: Int32 = sqlite3_exec(handle, create, nil, nil, nil)
            guard created == SQLITE_OK else { throw DatabaseError(code: created, handle: handle) }
            statement = try self.statement(sql)
        }
        // Reset, not finalize: the statement is kept for the next call. Clearing frees the copied blobs.
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }

        // Each bind runs only while the ones before it succeeded, so the first error is the one thrown.
        let milliseconds: Int64 = Int64((row.modified.timeIntervalSince1970 * 1000).rounded())
        var code: Int32 = try bind(row.id, to: statement, at: 1)
        if code == SQLITE_OK {
            code = row.schema.map { (schema: UUID) -> Int32 in
                withUnsafeBytes(of: schema.uuid) { (bytes: UnsafeRawBufferPointer) -> Int32 in
                    sqlite3_bind_blob(statement, 2, bytes.baseAddress, 16, transient)
                }
            } ?? sqlite3_bind_null(statement, 2)
        }
        if code == SQLITE_OK { code = sqlite3_bind_int64(statement, 3, milliseconds) }
        if code == SQLITE_OK {
            code = row.failure.map { (failure: Database.Failure) -> Int32 in
                sqlite3_bind_text(statement, 4, failure.rawValue, -1, transient)
            } ?? sqlite3_bind_null(statement, 4)
        }
        if code == SQLITE_OK { code = bind(row.ours, to: statement, at: 5) }
        if code == SQLITE_OK { code = bind(row.theirs, to: statement, at: 6) }
        if code == SQLITE_OK { code = bind(row.base, to: statement, at: 7) }
        if code == SQLITE_OK { code = bind(row.tag, to: statement, at: 8) }
        guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
        let stepped: Int32 = sqlite3_step(statement)
        guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
        changed.insert(table)
    }

    /// Writes `ours` and `modified` over the row with `id` in `table`, in one statement that reads nothing back,
    /// and returns whether there was such a row to write: what a context does to a draft it already keeps.
    ///
    ///     if try !drafts.update(ours: ours, modified: Date(), id: id, in: table) { /* the first touch */ }
    ///
    /// A row stamped with a failure is left alone and reported as missing, so the caller makes it afresh. A missing
    /// table means no rows rather than an error.
    mutating func update(ours: Data, modified: Date, id: Database.Row.ID, in table: String) throws -> Bool {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let sql: String = #"UPDATE main."\#(table)" SET modified = ?2, ours = ?3 WHERE id = ?1 AND failure IS NULL"#
        let statement: OpaquePointer
        do { statement = try self.statement(sql) }
        catch let error as DatabaseError where error.message.hasPrefix("no such table") { return false }
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        var code: Int32 = try bind(id, to: statement, at: 1)
        if code == SQLITE_OK { code = sqlite3_bind_int64(statement, 2, Int64((modified.timeIntervalSince1970 * 1000).rounded())) }
        if code == SQLITE_OK { code = bind(ours, to: statement, at: 3) }
        guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
        let stepped: Int32 = sqlite3_step(statement)
        guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
        guard sqlite3_changes(handle) > 0 else { return false }
        changed.insert(table)
        return true
    }

    /// Removes the row with `id` from `table` and returns it, or returns nil when there is none, as
    /// `Dictionary.removeValue(forKey:)` does. A missing table means no rows rather than an error.
    ///
    /// This deletes the row itself. Deleting a value leaves a tombstone instead, a row whose `value` is nil, so the
    /// deletion can sync; removing is for rows that are finished with, such as saved drafts.
    mutating func remove(id: Database.Row.ID, from table: String) throws -> Database.Row? {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let sql: String = #"DELETE FROM main."\#(table)" WHERE id = ?1 RETURNING schema, modified, failure, ours, theirs, base, tag"#
        let statement: OpaquePointer
        do { statement = try self.statement(sql) }
        catch let error as DatabaseError where error.message.hasPrefix("no such table") { return nil }
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        let bound: Int32 = try bind(id, to: statement, at: 1)
        guard bound == SQLITE_OK else { throw DatabaseError(code: bound, handle: handle) }

        let stepped: Int32 = sqlite3_step(statement)
        if stepped == SQLITE_DONE { return nil }
        guard stepped == SQLITE_ROW else { throw DatabaseError(code: stepped, handle: handle) }
        let removed: Database.Row = row(id, from: statement)
        // Stepped to the end, so the statement is finished before it is reset.
        let finished: Int32 = sqlite3_step(statement)
        guard finished == SQLITE_DONE else { throw DatabaseError(code: finished, handle: handle) }
        changed.insert(table)
        return removed
    }

    /// Every row in `table`, tombstones included, in no particular order. A missing table means none.
    ///
    /// Saving reads a context's drafts table by table with it.
    mutating func fetch(in table: String) throws -> [Database.Row] {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let sql: String = #"SELECT schema, modified, failure, ours, theirs, base, tag, id FROM main."\#(table)""#
        let statement: OpaquePointer
        do { statement = try self.statement(sql) }
        catch let error as DatabaseError where error.message.hasPrefix("no such table") { return [] }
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

    // MARK: Listing for a context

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
        do {
            let clear: OpaquePointer = try statement(#"DELETE FROM temp."\#(table).settled""#)
            let cleared: Int32 = sqlite3_step(clear)
            sqlite3_reset(clear)
            guard cleared == SQLITE_DONE else { throw DatabaseError(code: cleared, handle: handle) }
        } catch let error as DatabaseError where error.message.hasPrefix("no such table") {
            // Nothing was settled before.
        }

        // A merge waits on a row with a change of its own, so the index of rows waiting to upload finds them. One
        // that already failed keeps its value, as reconciling it would fail again.
        let sql: String = #"""
            SELECT schema, modified, failure, ours, theirs, base, tag, id FROM container."\#(table)"
            WHERE ours IS NOT NULL AND base IS NOT NULL AND failure IS NULL
            """#
        let waiting: OpaquePointer
        do { waiting = try statement(sql) }
        catch let error as DatabaseError where error.message.hasPrefix("no such table") { return }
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
        guard !rows.isEmpty else { return }

        // Shaped as a row, `ours` holding the settled value, so a list fetch's test reads it as it reads the others.
        let create: String = #"CREATE TABLE IF NOT EXISTS temp."\#(table).settled" (id ANY PRIMARY KEY NOT NULL, ours BLOB, theirs BLOB) STRICT"#
        let created: Int32 = sqlite3_exec(handle, create, nil, nil, nil)
        guard created == SQLITE_OK else { throw DatabaseError(code: created, handle: handle) }
        let insert: OpaquePointer = try statement(#"INSERT INTO temp."\#(table).settled" (id, ours) VALUES (?1, ?2)"#)
        for var settled: Database.Row in rows {
            settled.reconcile(as: type, using: schema)
            defer { sqlite3_reset(insert); sqlite3_clear_bindings(insert) }
            var code: Int32 = try bind(settled.id, to: insert, at: 1)
            if code == SQLITE_OK { code = bind(settled.value, to: insert, at: 2) }
            guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
            let stepped: Int32 = sqlite3_step(insert)
            guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
        }
    }

    /// The drafts in `table` made from a value the container has moved on from: those whose `base` is not the
    /// container's value for their id, or whose container row waits for a merge, which only settling can tell.
    /// They are the drafts ``Database/Context/fetch(_:id:)`` would rebase. A missing table means none.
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
        let statement: OpaquePointer
        do { statement = try self.statement(sql) }
        catch let error as DatabaseError where error.message.hasPrefix("no such table") { return [] }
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
    /// over the context's drafts, the rows ``settle(_:as:using:)`` kept, and the container's rows: each id's draft when
    /// it has one, otherwise its settled value, otherwise the container's, and never a deletion. Nil when no source
    /// holds a row. The caller steps it, then resets it and clears its bindings.
    ///
    /// `predicate` and `order` read ``document``, so an index the container has on an expression they spell serves
    /// them.
    ///
    /// Each source is one arm of a `UNION ALL`, with the condition written into each arm, so SQLite tests every row
    /// where it reads it. A source with no rows, or no table, has no arm, and nothing checks for its ids: with no
    /// drafts, the query reads the container alone, as a query of one table, which an index can answer outright. With
    /// drafts, the container's arm is sorted and limited on its own as well, since only its first `limit` rows can
    /// make the page: through an index, it stops there rather than reading the table.
    private mutating func list(_ table: String, where predicate: PredicateSQL?, orderedBy order: [String], limit: Int?, selecting: String) throws -> OpaquePointer? {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        // Whether each source holds a row: one step of a kept statement each, and false for a table not made yet.
        var holds: [Bool] = []
        for source: String in [#"main."\#(table)""#, #"temp."\#(table).settled""#, #"container."\#(table)""#] {
            let check: OpaquePointer
            do { check = try statement("SELECT 1 FROM \(source) LIMIT 1") }
            catch let error as DatabaseError where error.message.hasPrefix("no such table") { holds.append(false); continue }
            let stepped: Int32 = sqlite3_step(check)
            sqlite3_reset(check)
            guard stepped == SQLITE_ROW || stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
            holds.append(stepped == SQLITE_ROW)
        }
        let drafted: Bool = holds[0], settled: Bool = holds[1], saved: Bool = holds[2]

        // Every arm's test: a value, not a deletion, that the predicate selects. Each source has `ours` and `theirs`,
        // so the same text serves them all.
        let document: String = Database.Connection.document
        let test: String = "\(document) IS NOT NULL AND \(document) != x'00'" + (predicate.map { (predicate: PredicateSQL) -> String in " AND " + predicate.condition } ?? "")
        let sorted: String = order.isEmpty ? "" : " ORDER BY " + order.joined(separator: ", ") + ", id"
        let limited: String = limit == nil ? "" : " LIMIT ?"
        // Each source's rows, leaving out the ids an earlier source holds: a draft replaces its row, and a draft or
        // settled row that is a deletion hides it, as the test drops it.
        let notDrafted: String = #"NOT EXISTS (SELECT 1 FROM main."\#(table)" AS draft WHERE draft.id = shown.id)"#
        let notSettled: String = #"NOT EXISTS (SELECT 1 FROM temp."\#(table).settled" AS settled WHERE settled.id = shown.id)"#
        var arms: [String] = []
        if drafted { arms.append(#"SELECT id, ours, theirs FROM main."\#(table)" AS shown WHERE "#  + test) }
        if settled { arms.append(#"SELECT id, ours, theirs FROM temp."\#(table).settled" AS shown WHERE "# + (drafted ? notDrafted + " AND " : "") + test) }
        // The container's rows, from `FROM` on.
        let saving: String? = saved
            ? #"FROM container."\#(table)" AS shown WHERE "# + (drafted ? notDrafted + " AND " : "") + (settled ? notSettled + " AND " : "") + test
            : nil
        let sql: String
        // Whether the container's arm sorts and limits itself, ahead of the page.
        var ownLimit: Bool = false
        switch (arms.isEmpty, saving) {
        case (true, nil):
            return nil
        case (true, let saving?):
            // The container alone: one table, sorted and limited as it is read.
            sql = "SELECT \(selecting) " + saving + sorted + limited
        default:
            // Only the container's first `limit` rows can make the page, so its arm stops there, in a subquery of its
            // own, as an arm of a compound cannot sort alone.
            if let saving {
                ownLimit = limit != nil
                arms.append("SELECT * FROM (SELECT id, ours, theirs \(saving)\(ownLimit ? sorted + limited : ""))")
            }
            sql = "SELECT \(selecting) FROM (" + arms.joined(separator: " UNION ALL ") + ")" + sorted + limited
        }
        let statement: OpaquePointer = try self.statement(sql)

        // The predicate's arguments for each arm, in the order the arms spell their `?`s, with the container's own
        // limit after its arguments when it has one, then the page's limit. Each bind runs only while the ones before
        // it succeeded, so the first error is the one thrown.
        var limits: [Int] = []
        if let limit, ownLimit { limits.append(limit) }
        if let limit { limits.append(limit) }
        var code: Int32 = SQLITE_OK
        var index: Int32 = 0
        for _ in 0..<max(arms.count, 1) {
            for argument: any Sendable in predicate?.arguments ?? [] where code == SQLITE_OK {
                index += 1
                switch argument {
                case let integer as Int64: code = sqlite3_bind_int64(statement, index, integer)
                case let number as Double: code = sqlite3_bind_double(statement, index, number)
                case let text as String: code = sqlite3_bind_text(statement, index, text, Int32(text.utf8.count), transient)
                case let jsonb as Data: code = bind(jsonb, to: statement, at: index)
                default: code = sqlite3_bind_null(statement, index)
                }
            }
        }
        // The container's arm is the last, so its limit follows every argument.
        for limit: Int in limits where code == SQLITE_OK {
            index += 1
            code = sqlite3_bind_int64(statement, index, Int64(limit))
        }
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

    /// Settles every row of `schema`'s table that may not be: stamped with another schema or none, waiting to merge,
    /// or with a failure. Each is reconciled by ``Database/Row/reconcile(as:using:)`` and written when that changed
    /// it. A partial index cannot name the schema, so this reads the whole table, but decodes only the rows it finds:
    /// none, unless the type or its rows changed since the last launch.
    mutating func reconcile(_ schema: Database.Schema) throws {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let sql: String = #"SELECT schema, modified, failure, ours, theirs, base, tag, id FROM main."\#(schema.table)" WHERE schema IS NOT ?1 OR base IS NOT NULL OR failure IS NOT NULL"#
        // Read first, then write, so no write happens while the statement is stepping.
        var unsettled: [Database.Row] = []
        do {
            let statement: OpaquePointer
            do { statement = try self.statement(sql) }
            catch let error as DatabaseError where error.message.hasPrefix("no such table") { return }
            defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
            let bound: Int32 = withUnsafeBytes(of: schema.id.uuid) { (bytes: UnsafeRawBufferPointer) -> Int32 in
                sqlite3_bind_blob(statement, 1, bytes.baseAddress, 16, transient)
            }
            guard bound == SQLITE_OK else { throw DatabaseError(code: bound, handle: handle) }
            var stepped: Int32 = sqlite3_step(statement)
            while stepped == SQLITE_ROW {
                unsettled.append(row(try rowID(statement, 7), from: statement))
                stepped = sqlite3_step(statement)
            }
            guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
        }
        for stored: Database.Row in unsettled {
            var settled: Database.Row = stored
            settled.reconcile(as: schema.type, using: schema)
            guard settled != stored else { continue }
            // A merge of two deletions leaves nothing to keep.
            if settled.ours == nil && settled.theirs == nil { _ = try remove(id: settled.id, from: schema.table) }
            else { try insert(settled, into: schema.table) }
        }
    }

    /// Writes `draft`, a change made here, over `stored`, the row with its id in `table` as just fetched: the write
    /// ``Database/save(_:)`` makes for each draft.
    ///
    ///     try connection.merge(draft, over: try connection.fetch(id: draft.id, in: table), into: table, using: schema)
    ///
    /// The draft is merged with `stored` by ``Database/Row/merging(_:using:)``, measured against `draft.base`, the
    /// version it checked out; written as it is when nothing is stored; or left alone when there is nothing to write.
    /// A tombstone the server never saw, or one it already has, removes the row instead, as there is nothing to tell
    /// it.
    /// - Throws: A ``Database/Failure`` before anything is written, such as a delete of a row edited since, or a
    ///   database error.
    mutating func merge(_ draft: Database.Row, over stored: Database.Row?, into table: String, using schema: Database.Schema) throws {
        // Not `stored?.merging(draft) ?? draft`: a stored row that merges to nil means nothing to write, not the draft.
        let written: Database.Row?
        if let stored {
            written = try stored.merging(draft, using: schema)
        } else {
            // A new row, or one removed since the app checked it out. Its `theirs` is the server's version, which a
            // row with no stored version has none of, and a failure stamped on the draft is not the disk's.
            var fresh: Database.Row = draft
            fresh.theirs = nil
            fresh.base = nil
            fresh.failure = nil
            written = fresh
        }
        guard let written else { return }
        if written.isDeleted && (written.tag == nil || written.ours == nil) {
            if stored != nil { _ = try remove(id: written.id, from: table) }
        } else {
            try insert(written, into: table)
        }
    }

    /// Removes every row from every table that holds rows, keeping the tables, as a context's drafts are cleared
    /// once saved or rolled back.
    mutating func removeAll() throws {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        for table: String in try tables() {
            // Kept, as every statement is, so clearing after each save parses nothing.
            let statement: OpaquePointer = try self.statement(#"DELETE FROM main."\#(table)""#)
            let cleared: Int32 = sqlite3_step(statement)
            sqlite3_reset(statement)
            guard cleared == SQLITE_DONE else { throw DatabaseError(code: cleared, handle: handle) }
        }
    }

    /// The names of the tables that hold rows, one per type, in no particular order: every table but SQLite's own
    /// (`sqlite_…`) and this database's own (`_…`), such as the tokens table.
    mutating func tables() throws -> [String] {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let list: OpaquePointer = try statement(#"SELECT name FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite\_%' ESCAPE '\' AND name NOT LIKE '\_%' ESCAPE '\'"#)
        defer { sqlite3_reset(list) }
        var names: [String] = []
        var stepped: Int32 = sqlite3_step(list)
        while stepped == SQLITE_ROW {
            if let name: UnsafePointer<UInt8> = sqlite3_column_text(list, 0) { names.append(String(cString: name)) }
            stepped = sqlite3_step(list)
        }
        guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
        return names
    }

    /// The compiled statement for `sql`, compiled the first time and kept until the database closes.
    ///
    /// A failure, such as "no such table", is thrown and nothing is kept, so the next call compiles again.
    /// The caller resets the statement when done with it, and must never finalize it.
    fileprivate mutating func statement(_ sql: String) throws -> OpaquePointer {
        if let kept: OpaquePointer = statements[sql] { return kept }
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        var statement: OpaquePointer? = nil
        let code: Int32 = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else {
            sqlite3_finalize(statement)
            throw DatabaseError(code: code, handle: handle)
        }
        statements[sql] = statement
        return statement
    }
}

extension DatabaseError {
    /// The error SQLite reported on `handle`, with its message.
    init(code: Int32, handle: OpaquePointer) {
        self.init(code: code, message: String(cString: sqlite3_errmsg(handle)))
    }

    /// The error for using a database after ``Database/close()``.
    static let closed: DatabaseError = DatabaseError(code: SQLITE_MISUSE, message: "The database is closed.")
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
        return try container.transaction { (connection: inout Database.Connection) throws -> [(type: String, row: Database.Row)] in
            guard let handle: OpaquePointer = connection.handle else { throw DatabaseError.closed }
            // One table, or every table this database has created.
            let tables: [String] = try type.map { (type: String) -> [String] in [type] } ?? connection.tables()

            // The partial index on `modified` holds exactly the rows with `ours`, already in order.
            var found: [(type: String, row: Database.Row)] = []
            for table: String in tables {
                let sql: String = #"SELECT schema, modified, failure, ours, theirs, base, tag, id FROM "\#(table)" WHERE ours IS NOT NULL AND failure IS NULL AND base IS NULL ORDER BY modified LIMIT ?1"#
                let statement: OpaquePointer
                do { statement = try connection.statement(sql) }
                catch let error as DatabaseError where error.message.hasPrefix("no such table") { continue }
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

    /// The token last saved for `zone`, or nil when there is none, so a fetch of changes starts from the beginning.
    /// Read from the container's last commit; a token waiting in this context is not saved yet.
    ///
    ///     let token: Data? = try context.fetchToken(zone: "Notes")
    ///
    /// A server hands back one token per batch rather than one per record: a `CKServerChangeToken` per CloudKit zone,
    /// or a REST server's "changes since" cursor. `zone` names whose feed it is; nil is a feed of the whole database,
    /// and is the same as `""`.
    /// - Throws: A database error.
    func fetchToken(zone: String? = nil) throws -> Data? {
        try container.transaction { (connection: inout Database.Connection) throws -> Data? in
            guard let handle: OpaquePointer = connection.handle else { throw DatabaseError.closed }
            let statement: OpaquePointer
            do { statement = try connection.statement(#"SELECT token FROM "_tokens" WHERE zone = ?1"#) }
            catch let error as DatabaseError where error.message.hasPrefix("no such table") { return nil }
            defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
            let bound: Int32 = sqlite3_bind_text(statement, 1, zone ?? "", -1, transient)
            guard bound == SQLITE_OK else { throw DatabaseError(code: bound, handle: handle) }
            let stepped: Int32 = sqlite3_step(statement)
            if stepped == SQLITE_DONE { return nil }
            guard stepped == SQLITE_ROW else { throw DatabaseError(code: stepped, handle: handle) }
            return blob(statement, 0)
        }
    }
}

/// Throws unless `table` is safe to write between double quotes in SQL and is not one SQLite or this database
/// reserves (`sqlite_…` and `_…`), for a name that comes from outside the app, such as from a server.
func validate(_ table: String) throws {
    // Byte by byte, as this runs for every record a server sends.
    let bytes: String.UTF8View = table.utf8
    // "sqlite_" in any case: each letter matches itself or, with the 0x20 bit cleared, its capital.
    let reserved: Bool = bytes.count >= 7 && zip(bytes, "sqlite_".utf8).allSatisfy { (pair: (byte: UInt8, lower: UInt8)) -> Bool in
        pair.byte == pair.lower || (pair.lower >= 0x61 && pair.byte == pair.lower & ~0x20)
    }
    guard let first: UInt8 = bytes.first, first != 0x5F, !reserved, !bytes.contains(0x22), !bytes.contains(0) else {
        throw DatabaseError(code: SQLITE_MISUSE, message: "\"\(table)\" is not a valid table name.")
    }
}

/// Tells SQLite to copy bound text and blobs, as Swift may free or move them before the statement runs.
private var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }

/// Binds an id as its JSON scalar's own SQLite type: a string as TEXT, an integer as INTEGER, any other number as
/// REAL. A string that is a UUID as `uuidString` spells it binds as the UUID's 16 bytes, a BLOB less than half the
/// text's size, compared byte by byte. A composite id (an object or array) binds as its JSONB, never 16 bytes long.
private func bind(_ id: Database.Row.ID, to statement: OpaquePointer?, at index: Int32) throws -> Int32 {
    switch id {
    case .string(let text):
        // Only the uppercase spelling, so reading the key back gives exactly the same string.
        var uuid: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        let isUUID: Bool = text.utf8.count == 36 && text.utf8.withContiguousStorageIfAvailable { (utf8: UnsafeBufferPointer<UInt8>) -> Bool in
            withUnsafeMutableBytes(of: &uuid) { (bytes: UnsafeMutableRawBufferPointer) -> Bool in
                var position: Int = 0
                for offset: Int in 0..<16 {
                    // 8-4-4-4-12: a hyphen before bytes 4, 6, 8 and 10.
                    if offset == 4 || offset == 6 || offset == 8 || offset == 10 {
                        guard utf8[position] == UInt8(ascii: "-") else { return false }
                        position += 1
                    }
                    var byte: UInt8 = 0
                    for unit: UInt8 in utf8[position..<position + 2] {
                        switch unit {
                        case UInt8(ascii: "0")...UInt8(ascii: "9"): byte = byte << 4 | (unit - UInt8(ascii: "0"))
                        case UInt8(ascii: "A")...UInt8(ascii: "F"): byte = byte << 4 | (unit - UInt8(ascii: "A") + 10)
                        default: return false
                        }
                    }
                    bytes[offset] = byte
                    position += 2
                }
                return true
            }
        } ?? false
        if isUUID {
            return withUnsafeBytes(of: uuid) { (bytes: UnsafeRawBufferPointer) -> Int32 in
                sqlite3_bind_blob(statement, index, bytes.baseAddress, 16, transient)
            }
        }
        return sqlite3_bind_text(statement, index, text, Int32(text.utf8.count), transient)
    case .number(let text):
        if let integer: Int64 = Int64(text) { return sqlite3_bind_int64(statement, index, integer) }
        if let real: Double = Double(text) { return sqlite3_bind_double(statement, index, real) }
        return sqlite3_bind_text(statement, index, text, Int32(text.utf8.count), transient)
    default:
        var jsonb: Data = try JSONBEncoder().encode(id)
        // 16 bytes is a UUID key's length. A container that encodes to exactly that takes a 9-byte header instead of
        // 5, which JSONB allows, so a composite key and a UUID key never look alike.
        if jsonb.count == 16, jsonb[0] & 0xF0 == 0xE0 { jsonb = Data([0xF0 | jsonb[0] & 0x0F, 0, 0, 0, 0]) + jsonb.dropFirst() }
        return bind(jsonb, to: statement, at: index)
    }
}

/// Binds a blob, or NULL for nil.
private func bind(_ data: Data?, to statement: OpaquePointer?, at index: Int32) -> Int32 {
    guard let data else { return sqlite3_bind_null(statement, index) }
    return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Int32 in
        // An empty buffer has no address, which SQLite would read as NULL; a zero-length blob is not NULL.
        guard let address: UnsafeRawPointer = bytes.baseAddress else { return sqlite3_bind_zeroblob(statement, index, 0) }
        return sqlite3_bind_blob(statement, index, address, Int32(bytes.count), transient)
    }
}

/// The id in `column` of the current result row, read back as `bind(_:to:at:)` bound it: TEXT as a string,
/// INTEGER or REAL as a number, a 16-byte BLOB as a UUID's string, and any other BLOB as the JSONB of a composite id.
private func rowID(_ statement: OpaquePointer?, _ column: Int32) throws -> Database.Row.ID {
    switch sqlite3_column_type(statement, column) {
    case SQLITE_INTEGER:
        return .number(String(sqlite3_column_int64(statement, column)))
    case SQLITE_FLOAT:
        return .number(String(sqlite3_column_double(statement, column)))
    case SQLITE_BLOB where sqlite3_column_bytes(statement, column) == 16:
        // A UUID's 16 bytes, read back as `uuidString` spells it.
        let uuid: uuid_t = UnsafeRawPointer(sqlite3_column_blob(statement, column)!).loadUnaligned(as: uuid_t.self)
        return try Database.Row.ID(id: UUID(uuid: uuid))
    case SQLITE_BLOB:
        return try JSONBDecoder().decode(Database.Row.ID.self, from: blob(statement, column) ?? Data())
    default:
        return .string(sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "")
    }
}

/// The blob in `column` of the current result row, or nil for NULL.
private func blob(_ statement: OpaquePointer?, _ column: Int32) -> Data? {
    guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
    let count: Int = Int(sqlite3_column_bytes(statement, column))
    guard let bytes: UnsafeRawPointer = sqlite3_column_blob(statement, column) else { return Data() }
    return Data(bytes: bytes, count: count)
}

/// The row with `id` from the current result of `statement`, whose columns are, in order:
/// schema, modified, failure, ours, theirs, base, tag.
private func row(_ id: Database.Row.ID, from statement: OpaquePointer?) -> Database.Row {
    // A schema is 16 bytes of `uuid_t`; anything else was not written here and is treated as unknown.
    let schema: UUID? = blob(statement, 0).flatMap { (bytes: Data) -> UUID? in
        bytes.count == 16 ? UUID(uuid: bytes.withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) }) : nil
    }
    let milliseconds: Int64 = sqlite3_column_int64(statement, 1)
    // A failure written by a newer version of the app, with a case this one lacks, reads as none.
    let failure: Database.Failure? = sqlite3_column_text(statement, 2).flatMap { (text: UnsafePointer<UInt8>) -> Database.Failure? in
        Database.Failure(rawValue: String(cString: text))
    }
    return Database.Row(
        id: id,
        schema: schema,
        modified: Date(timeIntervalSince1970: Double(milliseconds) / 1000),
        failure: failure,
        ours: blob(statement, 3),
        theirs: blob(statement, 4),
        base: blob(statement, 5),
        tag: blob(statement, 6)
    )
}
