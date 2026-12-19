#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
public import Foundation
import Synchronization
public import Versioning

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
    ///     try database.transaction { (connection: inout Database.Connection) in
    ///         guard var person: Person = try connection.fetch(Person.self, id: id) else { return }
    ///         person.age += 1
    ///         try connection.insert(person)
    ///     }
    ///
    /// Every operation on a ``Connection`` plays by the same rules, so a single insert, a context's save, and a
    /// server's batch of changes are all transactions alike:
    /// - An operation finishes, or throws having written nothing. Letting the error escape `body` rolls the whole
    ///   transaction back; catching it, as a sync might for one bad record, keeps the rest.
    /// - An operation throws only when it cannot do what it was asked: a database error, invalid input such as a
    ///   table name or text that is not JSON, or a write made here that would lose data, a ``Database/Failure``.
    /// - A fact from the server never throws for one row's sake. Downloads, confirmations and fetches store what they
    ///   were given and stamp any ``Database/Failure`` on its row, so one record cannot block the rest.
    ///
    /// A stamp written in a transaction that then rolls back is rolled back with it; the fetch that wrote it writes
    /// it again.
    ///
    /// The transaction is deferred, SQLite's default: it takes no lock until it first reads, and SQLite's write lock
    /// only when it first writes, so a transaction that only reads never blocks another connection's writer. One
    /// connection per database means nothing in this process can take the write lock first. Another process on the
    /// same file, such as an app extension, can: then the first write throws SQLITE_BUSY and the transaction rolls
    /// back, like any other error. `R` is `Sendable` because `Mutex.withLock(_:)` sends its result out of the lock.
    public func transaction<R: Sendable>(_ body: (inout Connection) throws -> R) throws -> R {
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
                throw error
            }
        }
    }

    /// The row with `id` in `table`, or nil when there is none.
    ///
    /// A table is created by the first write of its type, so a missing table means no rows rather than an error.
    func fetch(id: Row.ID, in table: String) throws -> Row? {
        try connection.withLock { connection in try connection.fetch(id: id, in: table) }
    }

    /// The value of `type` with `id`, or nil when there is none, it is deleted, or it does not decode: a read of the
    /// last committed snapshot, from any thread, that never waits on a transaction, such as a sync's.
    ///
    ///     let note: Note? = database[Note.self, id: "n1"]
    ///
    /// It reads on the database's own read-only connection, so a long transaction on another thread does not block
    /// it, and it sees nothing that transaction has not committed. It never writes: a row not yet settled, such as one
    /// downloaded before its type was registered, is settled in memory, as ``Connection/fetch(_:id:)`` would settle
    /// and write it. To read a value and then write it, read it inside the ``transaction(_:)`` that writes it.
    ///
    /// It never throws, as SwiftData's `model(for:)` does not. Reading a closed database is a programmer error, and a
    /// disk that fails, such as with an I/O error or a corrupt file, leaves nothing to recover, so both trap, as
    /// SwiftData does when it cannot fulfill a fault. A brief lock, such as SQLite recovering its log after a crash,
    /// is waited out. A type with no schema, or an id that cannot encode, is a programmer error and traps too.
    public subscript<T: Codable & Identifiable & SendableMetatype>(_ type: T.Type, id id: T.ID) -> T? where T.ID: Encodable {
        let key: Row.ID
        do {
            key = try Row.ID(id: id)
        } catch {
            preconditionFailure("The id of \(type) cannot be stored: \(error)")
        }
        guard let value: Data = fetch(id: key, as: type)?.value else { return nil }
        return try? JSONBDecoder().decode(type, from: value)
    }

    /// The row with `id` in the table of `type`, settled in memory: ``Connection/fetch(id:as:)`` on the reader, or on
    /// the writer in a database in memory, which has no reader. It traps on a closed or failing database, as the
    /// subscript does.
    func fetch<T: Codable & SendableMetatype>(id: Row.ID, as type: T.Type) -> Row? {
        do {
            if readsFromWriter { return try connection.withLock { connection in try connection.fetch(id: id, as: type) } }
            return try reader.withLock { reader in try reader.fetch(id: id, as: type) }
        } catch {
            preconditionFailure("Reading \(type) failed: \(error)")
        }
    }
}

extension Database.Connection {
    /// The row with `id` in `table`, or nil when there is none, on a connection whose lock the caller holds, as
    /// inside ``Database/transaction(_:)``. A missing table means no rows rather than an error.
    mutating func fetch(id: Database.Row.ID, in table: String) throws -> Database.Row? {
        try withRow(id: id, in: table) { (statement: OpaquePointer) -> Database.Row in row(id, from: statement) }
    }

    /// Runs `body` on the row with `id` in `table` while SQLite still holds it, so its columns can be read in place,
    /// or returns nil when there is none. A missing table means no rows rather than an error.
    ///
    /// `body` gets the statement on its one result row, columns in order: schema, modified, failure, ours, theirs,
    /// base, tag. The statement is reset when `body` returns, so nothing read in place may outlive it, and nothing
    /// may be written until then.
    mutating func withRow<R>(id: Database.Row.ID, in table: String, _ body: (OpaquePointer) throws -> R) throws -> R? {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let sql: String = #"SELECT schema, modified, failure, ours, theirs, base, tag FROM "\#(table)" WHERE id = ?1"#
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

    /// Sets `ours` and `modified` on the row with `id` in `table`, and nothing else: the write for a settled row,
    /// whose schema, server version and tag stay as they are.
    mutating func update(ours: Data?, modified: Date, id: Database.Row.ID, in table: String) throws {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let statement: OpaquePointer = try self.statement(#"UPDATE "\#(table)" SET modified = ?2, ours = ?3 WHERE id = ?1"#)
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        let milliseconds: Int64 = Int64((modified.timeIntervalSince1970 * 1000).rounded())
        var code: Int32 = try bind(id, to: statement, at: 1)
        if code == SQLITE_OK { code = sqlite3_bind_int64(statement, 2, milliseconds) }
        if code == SQLITE_OK { code = bind(ours, to: statement, at: 3) }
        guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
        let stepped: Int32 = sqlite3_step(statement)
        guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
    }

    /// The value with `id`, decoded as `type` from its own table, or nil when there is none, it is deleted, or it
    /// does not decode. On a connection whose lock the caller holds, as inside ``Database/transaction(_:)``.
    ///
    ///     let person: Person? = try connection.fetch(Person.self, id: id)
    ///
    /// The first fetch, insert, or delete of a type on a connection registers it, as ``register(_:)`` does, settling
    /// its table; after that every write here settles its row, so a fetch normally only reads, straight from SQLite's
    /// buffer. A row that arrives unsettled anyway, such as one another process wrote, is reconciled by
    /// ``Database/Row/reconcile(as:using:)`` as below, and written, so the next fetch takes the fast path.
    ///
    /// A row's `schema`
    /// means a schema that fully describes its value: saving carries forward the fields of a row whose schema is not
    /// the app's, so the app's schema is stamped only when the type reads every key of the value.
    ///
    /// | Stored row | Returns | Writes |
    /// |---|---|---|
    /// | No table, no row, or a tombstone | nil | nothing |
    /// | The app's schema | the value | nothing |
    /// | Another schema or none, and it does not decode | nil | ``Database/Failure/schemaMismatch`` |
    /// | Another schema or none, and the type reads every key | the value | the app's schema |
    /// | Another schema or none, with a key the type does not read | the value | nothing; saving carries its fields |
    ///
    /// A row whose server version moved on under an edit made here, ``Database/Row/needsMerge``, is merged first, and
    /// the merge is written. A merge that fails is stamped instead, and this device's version is returned, so the app
    /// still reads what it wrote; the merge is tried again on every fetch until the app resolves it, by inserting or
    /// deleting.
    ///
    /// A row stamped ``Database/Failure/schemaMismatch`` is decoded again on every fetch, so a newer version of the
    /// app reads it, and the stamp is cleared once it decodes. Any other failure leaves the value readable. Besides a
    /// waiting merge, only `schema` and `failure` are ever written: the value, its time, and its sync state are the
    /// app's and the server's to change.
    ///
    /// A row's problems are stamped, never thrown. A type with no schema, or an id that cannot encode, is a
    /// programmer error and traps.
    /// - Throws: A database error, such as an I/O error, a corrupt file, or a closed database.
    public mutating func fetch<T: Codable & Identifiable & SendableMetatype>(_ type: T.Type, id: T.ID) throws -> T? where T.ID: Encodable {
        let schema: Database.Schema = try self.schema(for: type)
        let key: Database.Row.ID
        do {
            key = try Database.Row.ID(id: id)
        } catch {
            preconditionFailure("The id of \(type) cannot be stored: \(error)")
        }

        // One read of the row. A settled row, the app's own schema with no failure and no merge waiting, decodes
        // straight from SQLite's buffer for the column: no Row is built and no bytes are copied. Any other row, or a
        // settled one that does not decode, is built from the same result for the full path. Written out rather than
        // through `withRow(id:in:_:)`, whose closure measured slower on this, the hottest path.
        let stored: Database.Row
        do {
            guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
            let statement: OpaquePointer
            do { statement = try self.statement(schema.select) }
            catch let error as DatabaseError where error.message.hasPrefix("no such table") { return nil }
            // Reset before any write below, so the read is finished; clearing frees the copied id.
            defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
            let bound: Int32 = try bind(key, to: statement, at: 1)
            guard bound == SQLITE_OK else { throw DatabaseError(code: bound, handle: handle) }
            let stepped: Int32 = sqlite3_step(statement)
            if stepped == SQLITE_DONE { return nil }
            guard stepped == SQLITE_ROW else { throw DatabaseError(code: stepped, handle: handle) }

            if isSettled(statement, as: schema.id) {
                // A deletion made here, or none on either side.
                guard let bytes: UnsafeRawBufferPointer = document(in: statement) else { return nil }
                if let decoded: T = try? JSONBDecoder().decode(type, from: bytes) { return decoded }
            }
            stored = row(key, from: statement)
        }

        // Anything else is reconciled, and written when that changed it, so the next read takes the fast path.
        var settled: Database.Row = stored
        let value: T? = settled.reconcile(as: type, using: schema)
        if settled != stored {
            // A merge of two deletions leaves nothing to keep.
            if settled.ours == nil && settled.theirs == nil { _ = try remove(id: settled.id, from: schema.table) }
            else { try insert(settled, into: schema.table) }
        }
        return value
    }

    /// The row with `id` in the table of `type`, settled as `type` in memory, or nil when there is none or nothing
    /// is left of it: the read behind the database's subscript and a context's reads of the container.
    ///
    ///     let row: Database.Row? = try reader.fetch(id: key, as: Note.self)
    ///
    /// It never writes. A row that is not settled, with another schema, a failure, or a merge waiting, is settled by
    /// ``Database/Row/reconcile(as:using:)`` on the copy returned, and again on every read until a write settles it
    /// on disk, which every write of a registered type does. On the reader, a type is kept the first time it is read,
    /// inferred but not reconciled, as the reader cannot write; on the writer, as in a database in memory, it
    /// registers as any first use does.
    mutating func fetch<T: Codable & SendableMetatype>(id: Database.Row.ID, as type: T.Type) throws -> Database.Row? {
        let schema: Database.Schema
        if let kept: Database.Schema = schemas[ObjectIdentifier(type)] {
            schema = kept
        } else if isReader {
            do {
                schema = try Database.schema(for: type)
            } catch {
                preconditionFailure("\(type) cannot be stored: \(error)")
            }
            schemas[ObjectIdentifier(type)] = schema
        } else {
            schema = try self.schema(for: type)
        }
        guard var row: Database.Row = try fetch(id: id, in: schema.table) else { return nil }
        if row.schema != schema.id || row.failure != nil || row.base != nil {
            row.reconcile(as: type, using: schema)
        }
        // A merge of two deletions leaves nothing.
        return row.ours == nil && row.theirs == nil ? nil : row
    }

    /// Writes `value` to its type's table over the row with its id, keeping what the stored row knows that the app's
    /// type does not. On a connection whose lock the caller holds, as inside ``Database/transaction(_:)``.
    ///
    ///     try connection.insert(person)
    ///
    /// The value is saved over the stored row by ``Database/Row/merging(_:using:)``, as a draft that checked out the stored
    /// value: the lock is held, so that is exactly what it replaces, and the merge always fast-forwards. That keeps:
    /// - fields the app's type does not know, such as a newer version's or the server's, when the stored row's schema
    ///   is not the app's, so the row keeps its own schema;
    /// - the server's version, `theirs` and its `tag`, with the value in `ours`, so syncing sees an edit to upload;
    ///   a value equal to the server's leaves the row in sync.
    ///
    /// A value equal to the stored one writes nothing. A tombstone is brought back, and any failure clears.
    ///
    /// It replaces whatever is stored: without the version the app read, it cannot tell a stale value from a new one.
    /// A context will keep that version for each draft.
    ///
    /// A type with no schema, or a value or id that cannot encode, is a programmer error and traps.
    /// - Throws: ``Database/Failure/schemaMismatch`` when the carried value does not decode as `T`, or a database
    ///   error, so a transaction rolls back.
    public mutating func insert<T: Codable & Identifiable & SendableMetatype>(_ value: T) throws where T.ID: Encodable {
        let schema: Database.Schema = try self.schema(for: T.self)
        let table: String = schema.table
        var incoming: Database.Row
        do {
            incoming = Database.Row(
                id: try Database.Row.ID(id: value.id),
                schema: schema.id,
                modified: Date(),
                ours: try JSONBEncoder().encode(value)
            )
        } catch {
            preconditionFailure("A \(T.self) or its id cannot be stored: \(error)")
        }
        // A settled row, the app's own schema with no failure and no merge waiting, always fast-forwards: the value
        // is compared in place, and only `ours` and `modified` are written, `ours` clearing when the value is the
        // server's version. Any other row is built from the same result and merged.
        var stored: Database.Row? = nil
        let encoded: Data = incoming.ours ?? Data()
        let settled: (changed: Bool, inSync: Bool)? = try withRow(id: incoming.id, in: table) { (statement: OpaquePointer) -> (changed: Bool, inSync: Bool)? in
            guard let schema: UUID = incoming.schema, isSettled(statement, as: schema) else {
                stored = row(incoming.id, from: statement)
                return nil
            }
            let current: UnsafeRawBufferPointer? = document(in: statement)
            let theirs: UnsafeRawBufferPointer? = blob(in: statement, 4)
            return encoded.withUnsafeBytes { (encoded: UnsafeRawBufferPointer) -> (changed: Bool, inSync: Bool) in
                (changed: current.map { !$0.elementsEqual(encoded) } ?? true, inSync: theirs.map { $0.elementsEqual(encoded) } ?? false)
            }
        } ?? nil
        if let settled {
            if settled.changed { try update(ours: settled.inSync ? nil : encoded, modified: incoming.modified, id: incoming.id, in: table) }
            return
        }
        // A draft that checked out exactly what is stored, as the lock is held.
        incoming.theirs = stored?.value
        try merge(incoming, over: stored, into: table, using: schema)
    }

    /// Deletes the value of `type` with `id` by leaving a tombstone, a row whose `ours` is ``Database/Row/tombstone``,
    /// so the deletion can sync. On a connection whose lock the caller
    /// holds, as inside ``Database/transaction(_:)``.
    ///
    ///     try connection.delete(Person.self, id: person.id)
    ///
    /// The tombstone is saved over the stored row by ``Database/Row/merging(_:using:)``, as ``insert(_:)`` saves a value: it
    /// keeps the server's version, `theirs` and its `tag`, so syncing sees a deletion to upload. A row that
    /// never synced is removed instead, as the server has nothing to delete. With no stored row, or one already
    /// deleted, it writes nothing.
    ///
    /// A type with no schema, or an id that cannot encode, is a programmer error and traps.
    /// - Throws: A database error, so a transaction rolls back.
    public mutating func delete<T: Codable & Identifiable & SendableMetatype>(_ type: T.Type, id: T.ID) throws where T.ID: Encodable {
        let schema: Database.Schema = try self.schema(for: type)
        let table: String = schema.table
        var tombstone: Database.Row
        do {
            tombstone = Database.Row(id: try Database.Row.ID(id: id), schema: schema.id, modified: Date(), ours: Database.Row.tombstone)
        } catch {
            preconditionFailure("The id of \(type) cannot be stored: \(error)")
        }
        // A settled row, as in `insert(_:)`: a tombstone where the server has a version to delete, and nothing at
        // all for a row the server never had. Any other row is built from the same result and merged.
        var stored: Database.Row? = nil
        let settled: (deleted: Bool, removes: Bool)? = try withRow(id: tombstone.id, in: table) { (statement: OpaquePointer) -> (deleted: Bool, removes: Bool)? in
            guard let schema: UUID = tombstone.schema, isSettled(statement, as: schema) else {
                stored = row(tombstone.id, from: statement)
                return nil
            }
            return (deleted: document(in: statement) == nil,
                    removes: sqlite3_column_type(statement, 4) == SQLITE_NULL || sqlite3_column_type(statement, 6) == SQLITE_NULL)
        } ?? nil
        if let settled {
            if settled.deleted { return }
            if settled.removes { _ = try remove(id: tombstone.id, from: table) }
            else { try update(ours: Database.Row.tombstone, modified: tombstone.modified, id: tombstone.id, in: table) }
            return
        }
        tombstone.theirs = stored?.value
        try merge(tombstone, over: stored, into: table, using: schema)
    }

    // MARK: Syncing with a server

    /// Writes the server's version of a record, as JSON text, to `table` as the row with `id`, for a type this app
    /// may not even have, such as one a newer version added. On a connection whose lock the caller holds, as inside
    /// ``Database/transaction(_:)``, so a whole batch of changes commits with the server's cursor for it.
    ///
    ///     try connection.insert(json: text, id: .string(recordName), tag: systemFields, type: "Person")
    ///
    /// `table` is a type's name as ``Database/tableName(for:)`` writes it, and `id` the value's id as JSON, the form
    /// rows keep: `.number("42")` for an `Int`, `.string(…)` for a `UUID`. `tag` is the server's metadata for this
    /// version, such as an ETag or `CKRecord` system fields, sent back with the next upload. The JSON is converted to
    /// JSONB without a type, so no field is dropped, and with the same encoder as every other value, so equal values
    /// have equal bytes.
    ///
    /// It never merges, as the row's type may not be known yet: it becomes `theirs`, and an edit made here waits in
    /// `ours` with the version it was made from in `base`, for a typed ``fetch(_:id:)`` or ``fetchPending(type:limit:)``
    /// to merge them.
    ///
    /// | Stored row | Outcome |
    /// |---|---|
    /// | None, or in sync | The server's version, in sync; its schema unknown if the value changed. |
    /// | Edited here to this same value | In sync. |
    /// | Edited here | `theirs` moves on, and the version the edit was made from becomes `base`, or ``Database/Row/tombstone`` for a row created here. |
    /// | Already waiting to merge | Only `theirs` moves; `base` clears if the server went back to it. |
    ///
    /// A new server version clears any failure, as each was judged against the version before.
    /// - Throws: `DecodingError` when `json` is not JSON, a ``DatabaseError`` for a table name that is empty, holds a
    ///   double quote, or begins with `sqlite_` or `_`, or a database error, so a transaction rolls back.
    public mutating func insert(json: String, id: Database.Row.ID, tag: Data, type table: String) throws {
        try validate(table)
        let theirs: Data = try JSONBEncoder().encode(parsing: json)
        try receive(theirs, id: id, tag: tag, in: table)
    }

    /// Records that the server deleted the record with `id` from `table`, as ``insert(json:id:tag:type:)`` records a
    /// new version: `theirs` becomes nil, with the server's `tag` for the deletion.
    ///
    ///     try connection.delete(id: .string(recordName), tag: systemFields, type: "Person")
    ///
    /// A row with no edit here, or one deleted here too, is removed. An edit made here is kept, waiting to merge,
    /// and the merge stamps ``Database/Failure/deletedOnServer`` so the app can choose to restore it or let it go.
    /// - Throws: A ``DatabaseError`` for a table name that is empty, holds a double quote, or begins with `sqlite_` or `_`,
    ///   or a database error, so a transaction rolls back.
    public mutating func delete(id: Database.Row.ID, tag: Data, type table: String) throws {
        try validate(table)
        try receive(nil, id: id, tag: tag, in: table)
    }

    /// The rows waiting to upload, oldest change first, with the table each belongs to. On a connection whose lock
    /// the caller holds, as inside ``Database/transaction(_:)``.
    ///
    ///     let pending: [(type: String, row: Database.Row)] = try connection.fetchPending(limit: 400)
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
    /// It only reads. A row waiting to merge, ``Database/Row/needsMerge``, is skipped: its type is not registered on
    /// this connection yet, as a registered type's rows merge as they download, and it uploads once the type is
    /// registered, with ``register(_:)`` or by its first use. A row with a failure is skipped too, until the app
    /// resolves it.
    /// - Throws: A ``DatabaseError`` for a table name that is empty, holds a double quote, or begins with `sqlite_` or `_`,
    ///   or a database error.
    public mutating func fetchPending(type: String? = nil, limit: Int? = nil) throws -> [(type: String, row: Database.Row)] {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        // One table, or every table this database has created.
        let tables: [String]
        if let type {
            try validate(type)
            tables = [type]
        } else {
            tables = try self.tables()
        }

        // The partial index on `modified` holds exactly the rows with `ours`, already in order.
        var found: [(type: String, row: Database.Row)] = []
        for table: String in tables {
            let sql: String = #"SELECT schema, modified, failure, ours, theirs, base, tag, id FROM "\#(table)" WHERE ours IS NOT NULL AND failure IS NULL AND base IS NULL ORDER BY modified LIMIT ?1"#
            let statement: OpaquePointer
            do { statement = try self.statement(sql) }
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

    /// Records that the server accepted `row`, as ``fetchPending(type:limit:)`` returned it, and gave its new version
    /// `tag`. On a connection whose lock the caller holds, as inside ``Database/transaction(_:)``.
    ///
    ///     try connection.insert(uploaded: row, tag: systemFields, type: type)
    ///
    /// What was sent becomes `theirs`, with `tag`, and `base` and any failure clear. `ours` clears too, so the row is
    /// in sync, unless the app changed it again while the upload ran: then the new change waits to upload over what
    /// was sent. An uploaded deletion removes the row. A row removed since does nothing.
    /// - Throws: A ``DatabaseError`` for a table name that is empty, holds a double quote, or begins with `sqlite_` or `_`,
    ///   or a database error, so a transaction rolls back.
    public mutating func insert(uploaded row: Database.Row, tag: Data, type table: String) throws {
        try validate(table)
        guard var stored: Database.Row = try fetch(id: row.id, in: table) else { return }
        let sent: Data? = row.value
        if stored.value == sent { stored.ours = nil }
        stored.theirs = sent
        stored.base = nil
        stored.tag = tag
        stored.failure = nil
        if stored.ours == nil && stored.theirs == nil { _ = try remove(id: stored.id, from: table) }
        else { try insert(stored, into: table) }
    }

    /// Stamps `failure` on the row with `id` in `table`, such as the server's reason for refusing an upload, so the
    /// row stops uploading until the app resolves it. On a connection whose lock the caller holds, as inside
    /// ``Database/transaction(_:)``.
    ///
    ///     try connection.insert(failure: .recordTooLarge, id: row.id, type: type)
    ///
    /// Only `failure` is written. Inserting or deleting the value clears it, as does a new version from the server.
    /// A missing row does nothing.
    /// - Throws: A ``DatabaseError`` for a table name that is empty, holds a double quote, or begins with `sqlite_` or `_`,
    ///   or a database error, so a transaction rolls back.
    public mutating func insert(failure: Database.Failure, id: Database.Row.ID, type table: String) throws {
        try validate(table)
        guard var stored: Database.Row = try fetch(id: id, in: table), stored.failure != failure else { return }
        stored.failure = failure
        try insert(stored, into: table)
    }

    /// Keeps `token`, the server's bookmark in its feed of changes for `zone`, or forgets it when `token` is nil. On
    /// a connection whose lock the caller holds, as inside ``Database/transaction(_:)``, so the token commits with
    /// the batch of changes it ends.
    ///
    ///     try database.transaction { (connection: inout Database.Connection) in
    ///         for record in changed { try connection.insert(json: record.json, id: record.id, tag: record.tag, type: record.type) }
    ///         try connection.insert(token: newToken, zone: "Notes")
    ///     }
    ///
    /// A server hands back one token per batch rather than one per record: a `CKServerChangeToken` per CloudKit zone,
    /// or a REST server's "changes since" cursor. `zone` names whose feed it is; nil is a feed of the whole database,
    /// such as CloudKit's database token or a single REST feed, and is the same as `""`. Forgetting a token, as when
    /// CloudKit answers `changeTokenExpired`, makes the next fetch start from the beginning.
    ///
    /// Tokens live in this database's own `_tokens` table, which no type's table can be named, beside the rows.
    /// - Throws: A database error, so a transaction rolls back.
    public mutating func insert(token: Data?, zone: String? = nil) throws {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        guard let token else {
            let statement: OpaquePointer
            do { statement = try self.statement(#"DELETE FROM "_tokens" WHERE zone = ?1"#) }
            catch let error as DatabaseError where error.message.hasPrefix("no such table") { return }
            defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
            let bound: Int32 = sqlite3_bind_text(statement, 1, zone ?? "", -1, transient)
            guard bound == SQLITE_OK else { throw DatabaseError(code: bound, handle: handle) }
            let stepped: Int32 = sqlite3_step(statement)
            guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
            return
        }
        let sql: String = #"INSERT INTO "_tokens" (zone, token) VALUES (?1, ?2) ON CONFLICT (zone) DO UPDATE SET token = excluded.token"#
        let statement: OpaquePointer
        do { statement = try self.statement(sql) }
        catch let error as DatabaseError where error.message.hasPrefix("no such table") {
            // A nil zone is stored as "", as SQLite would let many NULLs share a primary key.
            let create: String = #"CREATE TABLE "_tokens" (zone TEXT PRIMARY KEY NOT NULL, token BLOB NOT NULL) STRICT"#
            let created: Int32 = sqlite3_exec(handle, create, nil, nil, nil)
            guard created == SQLITE_OK else { throw DatabaseError(code: created, handle: handle) }
            statement = try self.statement(sql)
        }
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        let codes: [Int32] = [
            sqlite3_bind_text(statement, 1, zone ?? "", -1, transient),
            bind(token, to: statement, at: 2),
        ]
        if let failed: Int32 = codes.first(where: { $0 != SQLITE_OK }) { throw DatabaseError(code: failed, handle: handle) }
        let stepped: Int32 = sqlite3_step(statement)
        guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
    }

    /// The token kept for `zone` by ``insert(token:zone:)``, or nil when there is none, so a fetch of changes starts
    /// from the beginning. On a connection whose lock the caller holds, as inside ``Database/transaction(_:)``.
    ///
    ///     let token: Data? = try connection.fetchToken(zone: "Notes")
    ///
    /// - Throws: A database error.
    public mutating func fetchToken(zone: String? = nil) throws -> Data? {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let statement: OpaquePointer
        do { statement = try self.statement(#"SELECT token FROM "_tokens" WHERE zone = ?1"#) }
        catch let error as DatabaseError where error.message.hasPrefix("no such table") { return nil }
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        let bound: Int32 = sqlite3_bind_text(statement, 1, zone ?? "", -1, transient)
        guard bound == SQLITE_OK else { throw DatabaseError(code: bound, handle: handle) }
        let stepped: Int32 = sqlite3_step(statement)
        if stepped == SQLITE_DONE { return nil }
        guard stepped == SQLITE_ROW else { throw DatabaseError(code: stepped, handle: handle) }
        return blob(statement, 0)
    }

    /// Writes `theirs`, the server's version with `tag`, or nil for its deletion, under the row with `id` in `table`,
    /// by the rules of ``insert(json:id:tag:type:)``. Never merges.
    fileprivate mutating func receive(_ theirs: Data?, id: Database.Row.ID, tag: Data, in table: String) throws {
        // A type registered on this connection settles as it downloads: merged, validated, and stamped in this one
        // write. Any other waits as it is until its type is registered.
        let schema: Database.Schema? = schemas.values.first { (schema: Database.Schema) -> Bool in schema.table == table }
        guard let stored: Database.Row = try fetch(id: id, in: table) else {
            // Nothing here: the server's version as it is, or nothing at all for a deletion.
            guard let theirs else { return }
            var new: Database.Row = Database.Row(id: id, schema: nil, modified: Date(), theirs: theirs, tag: tag)
            if let schema { new.reconcile(as: schema.type, using: schema) }
            try insert(new, into: table)
            return
        }
        var written: Database.Row = stored
        written.theirs = theirs
        written.tag = tag
        if theirs != stored.theirs { written.failure = nil }

        if stored.ours == nil || stored.value == theirs {
            // In sync, or this device made the same change: the server's version is the value.
            written.ours = nil
            written.base = nil
            if written.value != stored.value { written.schema = nil }
        } else if let base: Data = stored.base {
            // Already waiting to merge from `base`: only the server's side moves, unless it went back to `base`.
            if theirs == (base == Database.Row.tombstone ? nil : base) { written.base = nil }
        } else if theirs != stored.theirs {
            // An edit made from the previous server version, or from nothing, which is now the merge's ancestor.
            written.base = stored.theirs ?? Database.Row.tombstone
        }

        // A row still settled, such as the same version again under a new tag, needs no decoding.
        if let schema, written.schema != schema.id || written.failure != nil || written.base != nil {
            written.reconcile(as: schema.type, using: schema)
        }
        if written.ours == nil && written.theirs == nil { _ = try remove(id: id, from: table) }
        else if written != stored { try insert(written, into: table) }
    }

    /// Writes every field of `row` to `table`, replacing the row with the same id: an upsert, as a context's drafts
    /// are written. Creates the table the first time a type is written.
    mutating func insert(_ row: Database.Row, into table: String) throws {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let sql: String = #"""
            INSERT INTO "\#(table)" (id, schema, modified, failure, ours, theirs, base, tag)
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
                CREATE TABLE "\#(table)" (
                    id ANY PRIMARY KEY NOT NULL, schema BLOB, modified INTEGER NOT NULL,
                    failure TEXT, ours BLOB, theirs BLOB, base BLOB, tag BLOB
                ) STRICT;
                CREATE INDEX "\#(table).pending" ON "\#(table)" (modified) WHERE ours IS NOT NULL;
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
    }

    /// Removes the row with `id` from `table` and returns it, or returns nil when there is none, as
    /// `Dictionary.removeValue(forKey:)` does. A missing table means no rows rather than an error.
    ///
    /// This deletes the row itself. Deleting a value leaves a tombstone instead, a row whose `value` is nil, so the
    /// deletion can sync; removing is for rows that are finished with, such as saved drafts.
    mutating func remove(id: Database.Row.ID, from table: String) throws -> Database.Row? {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let sql: String = #"DELETE FROM "\#(table)" WHERE id = ?1 RETURNING schema, modified, failure, ours, theirs, base, tag"#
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
        return removed
    }

    /// Every row in `table`, tombstones included, in no particular order. A missing table means none.
    ///
    /// Saving reads a context's drafts table by table with it.
    mutating func fetch(in table: String) throws -> [Database.Row] {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let sql: String = #"SELECT schema, modified, failure, ours, theirs, base, tag, id FROM "\#(table)""#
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

    /// Settles every row of `schema`'s table that may not be: stamped with another schema or none, waiting to merge,
    /// or with a failure. Each is reconciled by ``Database/Row/reconcile(as:using:)`` and written when that changed
    /// it. A partial index cannot name the schema, so this reads the whole table, but decodes only the rows it finds:
    /// none, unless the type or its rows changed since the last launch.
    mutating func reconcile(_ schema: Database.Schema) throws {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let sql: String = #"SELECT schema, modified, failure, ours, theirs, base, tag, id FROM "\#(schema.table)" WHERE schema IS NOT ?1 OR base IS NOT NULL OR failure IS NOT NULL"#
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

    /// Writes `draft`, a change made here, over `stored`, the row with its id in `table` as just fetched: the one
    /// write behind the typed ``insert(_:)`` and ``delete(_:id:)``, and the one a context's save will use.
    ///
    ///     try connection.merge(draft, over: try connection.fetch(id: draft.id, in: table), into: table, using: schema)
    ///
    /// The draft is merged with `stored` by ``Database/Row/merging(_:using:)``, measured against `draft.theirs`, the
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

/// Throws unless `table` is safe to write between double quotes in SQL and is not one SQLite or this database
/// reserves (`sqlite_…` and `_…`), for a name that comes from outside the app, such as from a server.
private func validate(_ table: String) throws {
    guard !table.isEmpty, !table.contains("\""), !table.contains("\0"), !table.hasPrefix("_"),
          !table.lowercased().hasPrefix("sqlite_") else {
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

/// The bytes in `column` of the current result row, read in place, or nil for NULL. Valid until the statement
/// moves on or resets.
private func blob(in statement: OpaquePointer, _ column: Int32) -> UnsafeRawBufferPointer? {
    guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
    let count: Int = Int(sqlite3_column_bytes(statement, column))
    return UnsafeRawBufferPointer(start: sqlite3_column_blob(statement, column), count: count)
}

/// The current result row's document read in place, as ``Database/Row/value`` reads it: `ours` when this device has a
/// change, otherwise `theirs`, and nil for a deletion made here.
private func document(in statement: OpaquePointer) -> UnsafeRawBufferPointer? {
    guard let ours: UnsafeRawBufferPointer = blob(in: statement, 3) else { return blob(in: statement, 4) }
    return ours.count == 1 && ours[0] == Database.Row.tombstone[0] ? nil : ours
}

/// Whether the current result row is settled for the app's `schema`: stamped with it, with no failure and no merge
/// waiting (`base` NULL). Such a row is exactly what the app would write, so it decodes and fast-forwards as it is.
private func isSettled(_ statement: OpaquePointer, as schema: UUID) -> Bool {
    guard sqlite3_column_type(statement, 2) == SQLITE_NULL, sqlite3_column_type(statement, 5) == SQLITE_NULL,
          let stamped: UnsafeRawBufferPointer = blob(in: statement, 0), stamped.count == 16 else { return false }
    return withUnsafeBytes(of: schema.uuid) { (app: UnsafeRawBufferPointer) -> Bool in memcmp(app.baseAddress!, stamped.baseAddress!, 16) == 0 }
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
