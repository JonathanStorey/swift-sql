#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Synchronization
import Versioning

extension Database {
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
    /// so counts move in the order transactions commit. Once the lock is released, whoever read those tables through
    /// Observation, such as a view, hears of it.
    ///
    /// The transaction is deferred, SQLite's default: it takes no lock until it first reads, and SQLite's write lock
    /// only when it first writes, so a transaction that only reads never blocks another connection's writer. One
    /// connection per database means nothing in this process can take the write lock first. Another process on the
    /// same file, such as an app extension, can: then the first write throws SQLITE_BUSY and the transaction rolls
    /// back, like any other error. `immediate` takes the write lock at once instead, as a save copying `@Asset` files
    /// does, so no other process's open removes them before the rows naming them commit. `R` is `Sendable` because
    /// `Mutex.withLock(_:)` sends its result out of the lock.
    func transaction<R: Sendable>(immediate: Bool = false, _ body: (inout Connection) throws -> R) throws -> R {
        // The tables the transaction wrote, whose readers hear of it once the lock is released.
        var written: Set<String> = []
        defer { notifyCommits(to: written) }
        return try transaction(immediate: immediate, written: &written, body)
    }

    /// Runs `body` in a transaction as ``transaction(immediate:_:)`` does, adding the tables it wrote to `written`
    /// for the caller to tell their readers of, once it has released every lock it holds, such as a context's.
    func transaction<R: Sendable>(immediate: Bool, written: inout Set<String>, _ body: (inout Connection) throws -> R) throws -> R {
        try connection.withLock { (connection: inout Connection) throws -> R in
            guard let handle: OpaquePointer = connection.handle else { throw DatabaseError.closed }
            // Prepared once and kept, as every other statement is, so neither is parsed again per transaction.
            let begin: OpaquePointer = try connection.statement(immediate ? "BEGIN IMMEDIATE" : "BEGIN")
            let began: Int32 = sqlite3_step(begin)
            let beginError: DatabaseError? = began == SQLITE_DONE ? nil : DatabaseError(code: began, handle: handle)
            sqlite3_reset(begin)
            if let beginError { throw beginError }
            // What registering learns is undone with the rows, as a failed commit rolls back too. Copies share
            // storage until the transaction changes them.
            let schemas: [ObjectIdentifier: Database.Schema] = connection.schemas
            let versions: [ObjectIdentifier: Int64] = connection.reconciledVersions
            do {
                let result: R = try body(&connection)
                let commit: OpaquePointer = try connection.statement("COMMIT")
                let committed: Int32 = sqlite3_step(commit)
                let commitError: DatabaseError? = committed == SQLITE_DONE ? nil : DatabaseError(code: committed, handle: handle)
                sqlite3_reset(commit)
                if let commitError { throw commitError }
                if !connection.changed.isEmpty {
                    let changed: Set<String> = connection.changed
                    written.formUnion(changed)
                    connection.changed.removeAll(keepingCapacity: true)
                    changeCounts.withLock { (counts: inout [String: Int]) -> Void in
                        for table: String in changed { counts[table, default: 0] += 1 }
                    }
                }
                buildWantedIndexes(&connection)
                return result
            } catch {
                // A failed COMMIT leaves the transaction open, so it rolls back too.
                sqlite3_exec(handle, "ROLLBACK", nil, nil, nil)
                // A table created inside the transaction is gone again, but a statement compiled against it would be
                // kept and fail on its next step instead of creating the table. Rolling back is rare, so every kept
                // statement is dropped and compiled again on next use.
                for statement: OpaquePointer in connection.statements.values { sqlite3_finalize(statement) }
                connection.statements = [:]
                connection.schemas = schemas
                connection.reconciledVersions = versions
                // Nothing was written after all.
                connection.changed.removeAll(keepingCapacity: true)
                throw error
            }
        }
    }

}

extension Database.Connection {
    /// The row with `id` in `table`, or nil when there is none, on a connection whose lock the caller holds, as
    /// inside ``Database/transaction(_:)``. A missing table means no rows rather than an error.
    ///
    /// `database` names where `table` is: `"main"`, this connection's own database, or one attached to it, as a
    /// context reads its container through `"container"`.
    mutating func fetch(id: Database.Row.ID, in table: String, of database: String = "main") throws -> Database.Row? {
        try withRow(id: id, in: table, of: database) { (statement: OpaquePointer) -> Database.Row in Self.row(id, from: statement) }
    }

    /// Runs `body` on the row with `id` in `table` while SQLite still holds it, so its columns can be read in place,
    /// or returns nil when there is none. A missing table means no rows rather than an error.
    ///
    /// `body` gets the statement on its one result row, columns in order: schema, modified, failure, ours, theirs,
    /// base, tag, upload. The statement is reset when `body` returns, so nothing read in place may outlive it, and nothing
    /// may be written until then.
    mutating func withRow<R>(id: Database.Row.ID, in table: String, of database: String = "main", _ body: (OpaquePointer) throws -> R) throws -> R? {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let sql: String = #"SELECT schema, modified, failure, ours, theirs, base, tag, upload FROM \#(database)."\#(table)" WHERE id = ?1"#
        guard let statement: OpaquePointer = try self.statement(ifTablesExist: sql) else { return nil }
        // Reset, not finalize: the statement is kept for the next call. Clearing frees the copied id.
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        let bound: Int32 = try Self.bind(id, to: statement, at: 1)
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
            INSERT INTO main."\#(table)" (id, schema, modified, failure, ours, theirs, base, tag, upload)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
            ON CONFLICT (id) DO UPDATE SET schema = excluded.schema, modified = excluded.modified,
                failure = excluded.failure, ours = excluded.ours, theirs = excluded.theirs, base = excluded.base,
                tag = excluded.tag, upload = excluded.upload
            """#
        var compiled: OpaquePointer? = try self.statement(ifTablesExist: sql)
        if compiled == nil {
            // One STRICT table per type. `id` is ANY so it keeps the JSON scalar's own type: an integer id stays
            // an integer.
            var create: String = #"""
                CREATE TABLE main."\#(table)" (
                    id ANY PRIMARY KEY NOT NULL, schema BLOB, modified INTEGER NOT NULL,
                    failure TEXT, ours BLOB, theirs BLOB, base BLOB, tag BLOB, upload BLOB
                ) STRICT;
                """#
            if !isDrafts {
                create += #"""
                    CREATE INDEX main."\#(table).ready" ON "\#(table)" (modified)
                        WHERE ours IS NOT NULL AND base IS NULL AND failure IS NULL;
                    CREATE INDEX main."\#(table).waiting" ON "\#(table)" (id)
                        WHERE ours IS NOT NULL AND base IS NOT NULL AND failure IS NULL;
                    CREATE INDEX main."\#(table).sending" ON "\#(table)" (modified) WHERE upload IS NOT NULL;
                    """#
            }
            // References are read by either end, never by scanning them all, drafts too: each link a context makes
            // looks up the references at its ends, so a batch of links would otherwise read every drafted one for each.
            if table == Database.tableName(for: Relationship.Reference.self) { create += Self.referenceIndexes }
            let created: Int32 = sqlite3_exec(handle, create, nil, nil, nil)
            guard created == SQLITE_OK else { throw DatabaseError(code: created, handle: handle) }
            if schemas.values.contains(where: { (schema: Database.Schema) -> Bool in schema.table == table && schema.assets != nil }) {
                try countAssets(in: table)
            }
            compiled = try self.statement(sql)
        }
        guard let statement: OpaquePointer = compiled else { throw DatabaseError.closed }
        // Reset, not finalize: the statement is kept for the next call. Clearing frees the copied blobs.
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }

        // Each bind runs only while the ones before it succeeded, so the first error is the one thrown.
        let milliseconds: Int64 = Int64((row.modified.timeIntervalSince1970 * 1000).rounded())
        var code: Int32 = try Self.bind(row.id, to: statement, at: 1)
        if code == SQLITE_OK {
            code = row.schema.map { (schema: UUID) -> Int32 in
                withUnsafeBytes(of: schema.uuid) { (bytes: UnsafeRawBufferPointer) -> Int32 in
                    sqlite3_bind_blob(statement, 2, bytes.baseAddress, 16, Database.Connection.transient)
                }
            } ?? sqlite3_bind_null(statement, 2)
        }
        if code == SQLITE_OK { code = sqlite3_bind_int64(statement, 3, milliseconds) }
        if code == SQLITE_OK {
            code = row.failure.map { (failure: Database.Failure) -> Int32 in
                sqlite3_bind_text(statement, 4, failure.rawValue, -1, Database.Connection.transient)
            } ?? sqlite3_bind_null(statement, 4)
        }
        if code == SQLITE_OK { code = Self.bind(row.ours, to: statement, at: 5) }
        if code == SQLITE_OK { code = Self.bind(row.theirs, to: statement, at: 6) }
        if code == SQLITE_OK { code = Self.bind(row.base, to: statement, at: 7) }
        if code == SQLITE_OK { code = Self.bind(row.tag, to: statement, at: 8) }
        if code == SQLITE_OK { code = Self.bind(row.upload?.data, to: statement, at: 9) }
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
        guard let statement: OpaquePointer = try self.statement(ifTablesExist: sql) else { return false }
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        var code: Int32 = try Self.bind(id, to: statement, at: 1)
        if code == SQLITE_OK { code = sqlite3_bind_int64(statement, 2, Int64((modified.timeIntervalSince1970 * 1000).rounded())) }
        if code == SQLITE_OK { code = Self.bind(ours, to: statement, at: 3) }
        guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
        let stepped: Int32 = sqlite3_step(statement)
        guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
        guard sqlite3_changes(handle) > 0 else { return false }
        changed.insert(table)
        return true
    }

    /// Writes `upload` over the row with `id` in `table`, and nothing else: how
    /// ``Database/Context/fetchPending(type:limit:)`` keeps an upload in flight.
    mutating func update(upload: Database.Row.Upload, id: Database.Row.ID, in table: String) throws {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let statement: OpaquePointer = try self.statement(#"UPDATE main."\#(table)" SET upload = ?2 WHERE id = ?1"#)
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        var code: Int32 = try Self.bind(id, to: statement, at: 1)
        if code == SQLITE_OK { code = Self.bind(upload.data, to: statement, at: 2) }
        guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
        let stepped: Int32 = sqlite3_step(statement)
        guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
        changed.insert(table)
    }

    /// Removes the row with `id` from `table`, if there is one. A missing table means no rows rather than an error.
    ///
    /// This deletes the row itself. Deleting a value leaves a tombstone instead, a row whose `value` is nil, so the
    /// deletion can sync; removing is for rows that are finished with, such as a deletion the server has confirmed.
    mutating func remove(id: Database.Row.ID, from table: String) throws {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        guard let statement: OpaquePointer = try self.statement(ifTablesExist: #"DELETE FROM main."\#(table)" WHERE id = ?1"#) else { return }
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        let bound: Int32 = try Self.bind(id, to: statement, at: 1)
        guard bound == SQLITE_OK else { throw DatabaseError(code: bound, handle: handle) }
        let stepped: Int32 = sqlite3_step(statement)
        guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
        if sqlite3_changes(handle) > 0 { changed.insert(table) }
    }

    /// Whether `table` holds an app's draft, a change with no `tag`: a context's drafts hold the app's edits and the
    /// server's changes alike, and only an app's edit needs the type its context knows, so a table of downloads alone
    /// saves under the type the container registered, if any.
    mutating func hasLocalDraft(in table: String) throws -> Bool {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let query: OpaquePointer = try statement(#"SELECT 1 FROM main."\#(table)" WHERE tag IS NULL AND ours IS NOT NULL LIMIT 1"#)
        defer { sqlite3_reset(query) }
        let code: Int32 = sqlite3_step(query)
        guard code == SQLITE_ROW || code == SQLITE_DONE else { throw DatabaseError(code: code, handle: handle) }
        return code == SQLITE_ROW
    }

    /// Runs `body` on every row of `table`, one at a time, as a save reads a context's drafts: a page of downloads is
    /// never held in memory whole. A missing table means no rows.
    ///
    /// `body` must not use this connection, whose statement is stepping; a save writes through the container's.
    mutating func forEachRow(in table: String, _ body: (Database.Row) throws -> Void) throws {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let sql: String = #"SELECT schema, modified, failure, ours, theirs, base, tag, upload, id FROM main."\#(table)""#
        guard let cursor: OpaquePointer = try statement(ifTablesExist: sql) else { return }
        defer { sqlite3_reset(cursor) }
        var code: Int32 = sqlite3_step(cursor)
        while code == SQLITE_ROW {
            try body(Self.row(try Self.rowID(cursor, 8), from: cursor))
            code = sqlite3_step(cursor)
        }
        guard code == SQLITE_DONE else { throw DatabaseError(code: code, handle: handle) }
    }

    /// Settles every row of `schema`'s table that may not be: stamped with another schema or none, waiting to merge,
    /// or with a failure. Each is resolved by ``Database/Row/resolve(as:using:)`` and written when that changed
    /// it. A partial index cannot name the schema, so this reads the whole table, but decodes only the rows it finds:
    /// none, unless the type or its rows changed since the last launch.
    mutating func reconcile(_ schema: Database.Schema) throws(DatabaseError) {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let sql: String = #"SELECT schema, modified, failure, ours, theirs, base, tag, upload, id FROM main."\#(schema.table)" WHERE schema IS NOT ?1 OR base IS NOT NULL OR failure IS NOT NULL"#
        // Read first, then write, so no write happens while the statement is stepping.
        var unsettled: [Database.Row] = []
        do {
            guard let statement: OpaquePointer = try self.statement(ifTablesExist: sql) else { return }
            defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
            let bound: Int32 = withUnsafeBytes(of: schema.id.uuid) { (bytes: UnsafeRawBufferPointer) -> Int32 in
                sqlite3_bind_blob(statement, 1, bytes.baseAddress, 16, Database.Connection.transient)
            }
            guard bound == SQLITE_OK else { throw DatabaseError(code: bound, handle: handle) }
            var stepped: Int32 = sqlite3_step(statement)
            while stepped == SQLITE_ROW {
                unsettled.append(Self.row(try Self.rowID(statement, 8), from: statement))
                stepped = sqlite3_step(statement)
            }
            guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
        } catch let error as DatabaseError {
            throw error
        } catch {
            // A failure reading a value is stamped on its row, but a key that cannot be read leaves no row to stamp.
            throw DatabaseError(code: SQLITE_CORRUPT, message: "Invalid stored key in \(schema.table): \(error)")
        }
        for stored: Database.Row in unsettled {
            try reconcile(stored, over: stored, using: schema)
        }
    }

    /// Settles `candidate`, a stored row or one a server's change made from it, as `schema`'s type reads it, and
    /// writes it over `stored`, the row read in this transaction, with `refusal` stamped when given. A merge that
    /// fails, or a value the type cannot read, is stamped on the row: only a database error is thrown.
    mutating func reconcile(
        _ candidate: Database.Row, over stored: Database.Row?, using schema: Database.Schema,
        refusal: Database.Failure? = nil
    ) throws(DatabaseError) {
        // A merge may copy an `@Asset` file, so the write lock is taken first, as a save copying files takes it, so no
        // other process's open removes the copy before the row naming it commits. A no-op delete from the row's own
        // table takes it once per transaction; with no table yet there is no stored row to merge with.
        if schema.assets != nil, !isDrafts, let handle, sqlite3_txn_state(handle, "main") != SQLITE_TXN_WRITE {
            do {
                if let reserve: OpaquePointer = try statement(ifTablesExist: #"DELETE FROM main."\#(schema.table)" WHERE 0"#) {
                    let reserved: Int32 = sqlite3_step(reserve)
                    sqlite3_reset(reserve)
                    guard reserved == SQLITE_DONE else { throw DatabaseError(code: reserved, handle: handle) }
                }
            } catch let error as DatabaseError {
                throw error
            } catch {
                throw DatabaseError(code: SQLITE_ERROR, message: "\(error)")
            }
        }
        var row: Database.Row = candidate.resolved(using: schema)
        assert(row.stampHolds(using: schema), "A schema was stamped on \(row.id) without validating it.")
        if let refusal { row.failure = refusal }
        try persist(row, over: stored, in: schema.table)
    }

    /// Writes `row` over `stored` when it differs: a row with neither `ours` nor `theirs`, deleted on both sides, is
    /// removed instead, as nothing is left to sync.
    mutating func persist(_ row: Database.Row, over stored: Database.Row?, in table: String) throws(DatabaseError) {
        guard row != stored else { return }
        do {
            if row.ours == nil && row.theirs == nil {
                if stored != nil { try remove(id: row.id, from: table) }
            } else {
                try insert(row, into: table)
            }
        } catch let error as DatabaseError {
            throw error
        } catch {
            // Only a composite id, encoded to bind, can fail otherwise.
            throw DatabaseError(code: SQLITE_MISMATCH, message: "Cannot bind row ID in \(table): \(error)")
        }
    }

    /// Writes `draft`, a change made here, over `stored`, the row with its id in `table` as just fetched: the write
    /// ``Database/save(_:)`` makes for each draft.
    ///
    ///     try connection.merge(draft, over: try connection.fetch(id: draft.id, in: table), into: table, using: schema)
    ///
    /// The draft is merged with `stored` by ``Database/Row/merging(_:using:)``, measured against `draft.base`, the
    /// version it checked out. A missing row has the same value as a deletion.
    /// A tombstone the server never saw, or one it already has, removes the row instead, as there is nothing to tell
    /// it.
    /// - Throws: A ``Database/Failure`` before anything is written, such as a delete of a row edited since, or a
    ///   database error.
    mutating func merge(_ draft: Database.Row, over stored: Database.Row?, into table: String, using schema: Database.Schema) throws {
        // A missing row merges as a deletion: a draft that changed nothing follows it, and an edit restores the value.
        let current: Database.Row = stored ?? Database.Row(id: draft.id, schema: nil, modified: draft.modified)
        var draft: Database.Row = draft
        if let assets: Database.Assets = schema.assets, let bytes: Data = draft.value {
            draft.ours = try assets.adopting(bytes)
        }
        guard let written: Database.Row = try current.merging(draft, using: schema) else { return }
        assert(written.stampHolds(using: schema), "A schema was stamped on \(written.id) without validating it.")
        // Kept while an upload is in flight, so its answer finds the row and the deletion uploads after it.
        if written.isDeleted && (written.tag == nil || written.ours == nil) && written.upload == nil {
            if stored != nil { try remove(id: written.id, from: table) }
        } else {
            try insert(written, into: table)
        }
    }

    /// Removes every row from every table that holds rows, keeping the tables, as a context's drafts are cleared
    /// once saved or rolled back.
    ///
    /// Clearing tables in memory fails only when the drafts are closed or memory runs out, and drafts a save already
    /// committed must never save again, so a failure traps.
    mutating func removeAll() {
        // Only the tables written since they were last cleared hold rows.
        for table: String in changed {
            do {
                // Kept, as every statement is, so clearing after each save parses nothing.
                guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
                let statement: OpaquePointer = try self.statement(#"DELETE FROM main."\#(table)""#)
                let cleared: Int32 = sqlite3_step(statement)
                sqlite3_reset(statement)
                guard cleared == SQLITE_DONE else { throw DatabaseError(code: cleared, handle: handle) }
            } catch {
                preconditionFailure("A context could not clear its drafts: \(error)")
            }
        }
        exclusive.removeAll()
        released.removeAll()
        changed.removeAll()
        downloaded.removeAll()
    }

    /// The names of the tables that hold rows, one per type, in no particular order: every table with a type's
    /// columns, so neither SQLite's own (`sqlite_…`), this database's own (`_…`), such as the tokens table, nor one the
    /// app keeps in the same file. `database` names whose tables:
    /// `"main"`, this connection's own, or one attached to it, as a context reads its container through `"container"`.
    mutating func tables(of database: String = "main") throws -> [String] {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let list: OpaquePointer = try statement(#"SELECT name FROM \#(database).sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite\_%' ESCAPE '\' AND name NOT LIKE '\_%' ESCAPE '\' AND sql LIKE '%failure TEXT, ours BLOB, theirs BLOB, base BLOB, tag BLOB%'"#)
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

    /// The compiled statement for `sql`, as ``statement(_:)`` keeps it, or nil when a table it names is not made yet:
    /// a table is made by the first write of its type, so a missing one holds no rows rather than being an error.
    mutating func statement(ifTablesExist sql: String) throws -> OpaquePointer? {
        do { return try statement(sql) }
        catch let error as DatabaseError where error.message.hasPrefix("no such table") { return nil }
    }

    /// The compiled statement for `sql`, a list fetch's or a count's, kept as ``statement(_:)`` keeps one, but for SQL
    /// that spells a predicate's own values. A predicate that reads a dictionary by a captured key spells that key in
    /// its SQL, so lists take any number of shapes: past ``Database/statementLimit`` kept statements, every one is
    /// finalized, to compile again as asked. And `String`'s `==` ignores Unicode normalization where SQLite's JSON
    /// paths do not, so a kept statement whose SQL differs in its bytes is compiled again.
    ///
    /// Called only by a list or a count, while no other kept statement is stepping.
    mutating func statement(listing sql: String) throws -> OpaquePointer {
        if let kept: OpaquePointer = statements[sql] {
            // The same bytes, compared without copying either.
            if sql.withCString({ (text: UnsafePointer<CChar>) -> Bool in strcmp(sqlite3_sql(kept), text) == 0 }) { return kept }
            sqlite3_finalize(kept)
            statements[sql] = nil
        } else if statements.count >= Database.statementLimit {
            for statement: OpaquePointer in statements.values { sqlite3_finalize(statement) }
            statements.removeAll()
        }
        return try statement(sql)
    }

    /// The compiled statement for `sql`, compiled the first time and kept until the database closes.
    ///
    /// A failure, such as "no such table", is thrown and nothing is kept, so the next call compiles again.
    /// The caller resets the statement when done with it, and must never finalize it.
    mutating func statement(_ sql: String) throws -> OpaquePointer {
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

extension Database.Connection {
    /// Tells SQLite to copy bound text and blobs, as Swift may free or move them before the statement runs.
    static var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }

    /// Binds an id as its JSON scalar's own SQLite type: a string as TEXT, a signed integer as INTEGER,
    /// a larger UInt64 as a tagged BLOB, and floating-point numbers as REAL. A UUID spelled as `uuidString`
    /// binds as its 16 bytes, a BLOB less than half the text's size, compared byte by byte.
    /// A composite id (an object or array) binds as its JSONB, never 16 bytes long.
    static func bind(_ id: Database.Row.ID, to statement: OpaquePointer?, at index: Int32) throws -> Int32 {
        switch id {
        case .string(let text):
            if let uuid: uuid_t = text.uppercaseUUID {
                return withUnsafeBytes(of: uuid) { (bytes: UnsafeRawBufferPointer) -> Int32 in
                    sqlite3_bind_blob(statement, index, bytes.baseAddress, 16, Self.transient)
                }
            }
            return sqlite3_bind_text(statement, index, text, Int32(text.utf8.count), Self.transient)
        case .number(let text):
            if let integer: Int64 = Int64(text) { return sqlite3_bind_int64(statement, index, integer) }
            // Above Int64.max adjacent integers can round to the same REAL. The reserved JSONB
            // type nibble 0xF distinguishes this key from every container, and 9 bytes cannot be a UUID.
            // Big endian keeps SQLite's byte order consistent with unsigned order.
            if let unsigned: UInt64 = UInt64(text) {
                var key: Data = Data([0xFF])
                withUnsafeBytes(of: unsigned.bigEndian) { (bytes: UnsafeRawBufferPointer) -> Void in key.append(contentsOf: bytes) }
                return bind(key, to: statement, at: index)
            }
            if let real: Double = Double(text) { return sqlite3_bind_double(statement, index, real) }
            return sqlite3_bind_text(statement, index, text, Int32(text.utf8.count), Self.transient)
        default:
            return bind(try compositeKey(id), to: statement, at: index)
        }
    }

    /// A composite id's key: its JSONB with every object's keys sorted, so the key is the same whichever order its
    /// fields were written in, by the app's type, by a server, or by a reference's text, which sorts them too.
    static func compositeKey(_ id: Database.Row.ID) throws -> Data {
        func sorted(_ value: Database.Row.ID) -> Database.Row.ID {
            switch value {
            case .object(let fields):
                return .object(fields.map { (key: $0.key, value: sorted($0.value)) }.sorted { $0.key < $1.key })
            case .array(let elements):
                return .array(elements.map(sorted))
            default:
                return value
            }
        }
        var jsonb: Data = try JSONBEncoder().encode(sorted(id))
        // 16 bytes is a UUID key's length. A container that encodes to exactly that takes a 9-byte header instead of
        // 5, which JSONB allows, so a composite key and a UUID key never look alike.
        if jsonb.count == 16, jsonb[0] & 0xF0 == 0xE0 { jsonb = Data([0xF0 | jsonb[0] & 0x0F, 0, 0, 0, 0]) + jsonb.dropFirst() }
        return jsonb
    }

    /// Binds a blob, or NULL for nil.
    static func bind(_ data: Data?, to statement: OpaquePointer?, at index: Int32) -> Int32 {
        guard let data else { return sqlite3_bind_null(statement, index) }
        return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Int32 in
            // An empty buffer has no address, which SQLite would read as NULL; a zero-length blob is not NULL.
            guard let address: UnsafeRawPointer = bytes.baseAddress else { return sqlite3_bind_zeroblob(statement, index, 0) }
            return sqlite3_bind_blob(statement, index, address, Int32(bytes.count), Self.transient)
        }
    }

    /// The id in `column` of the current result row, read back as `bind(_:to:at:)` bound it: TEXT as a string,
    /// INTEGER or REAL as a number, a 16-byte BLOB as a UUID's string, a tagged UInt64 or a JSONB composite id.
    static func rowID(_ statement: OpaquePointer?, _ column: Int32) throws -> Database.Row.ID {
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
            let bytes: Data = blob(statement, column) ?? Data()
            if bytes.count == 9, bytes.first == 0xFF {
                let bits: UInt64 = bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> UInt64 in raw.loadUnaligned(fromByteOffset: 1, as: UInt64.self) }
                return .number(String(UInt64(bigEndian: bits)))
            }
            return try JSONBDecoder().decode(Database.Row.ID.self, from: bytes)
        default:
            guard let text: UnsafePointer<UInt8> = sqlite3_column_text(statement, column) else {
                throw DatabaseError(code: SQLITE_CORRUPT, message: "Missing row key.")
            }
            let count: Int = Int(sqlite3_column_bytes(statement, column))
            return .string(String(decoding: UnsafeBufferPointer(start: text, count: count), as: UTF8.self))
        }
    }

    /// The blob in `column` of the current result row, or nil for NULL.
    static func blob(_ statement: OpaquePointer?, _ column: Int32) -> Data? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        let count: Int = Int(sqlite3_column_bytes(statement, column))
        guard let bytes: UnsafeRawPointer = sqlite3_column_blob(statement, column) else { return Data() }
        return Data(bytes: bytes, count: count)
    }

    /// The row with `id` from the current result of `statement`, whose columns are, in order:
    /// schema, modified, failure, ours, theirs, base, tag, upload.
    static func row(_ id: Database.Row.ID, from statement: OpaquePointer?) -> Database.Row {
        // A schema is 16 bytes of `uuid_t`, read in place; anything else was not written here and is treated as unknown.
        let schema: UUID? = sqlite3_column_blob(statement, 0).flatMap { (bytes: UnsafeRawPointer) -> UUID? in
            sqlite3_column_bytes(statement, 0) == 16 ? UUID(uuid: bytes.loadUnaligned(as: uuid_t.self)) : nil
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
            tag: blob(statement, 6),
            upload: blob(statement, 7).flatMap(Database.Row.Upload.init(_:))
        )
    }
}

extension String {
    /// The 16 bytes of the UUID this spells as `uuidString` does, uppercase, or nil for any other text: read by hand,
    /// as `UUID(uuidString:)` costs more than the bind it serves. Only the uppercase spelling, so reading a key back
    /// gives exactly the same string.
    var uppercaseUUID: uuid_t? {
        guard utf8.count == 36 else { return nil }
        var uuid: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        let parsed: Bool = utf8.withContiguousStorageIfAvailable { (utf8: UnsafeBufferPointer<UInt8>) -> Bool in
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
        return parsed ? uuid : nil
    }
}
