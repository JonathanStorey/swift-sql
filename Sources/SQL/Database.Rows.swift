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

    /// Runs `body` inside one SQLite transaction, in one hold of the lock: BEGIN IMMEDIATE before it and COMMIT
    /// after it. If `body` throws, or the commit fails, the transaction rolls back and the error is rethrown.
    ///
    ///     try database.transaction { (connection: inout Database.Connection) in
    ///         guard var person: Person = connection.fetch(Person.self, id: id) else { return }
    ///         person.age += 1
    ///         try connection.insert(person)
    ///     }
    ///
    /// IMMEDIATE takes SQLite's write lock up front, so a transaction cannot fail halfway with SQLITE_BUSY when
    /// it first writes. `R` is `Sendable` because `Mutex.withLock(_:)` sends its result out of the lock.
    public func transaction<R: Sendable>(_ body: (inout Connection) throws -> R) throws -> R {
        try connection.withLock { connection in
            guard let handle: OpaquePointer = connection.handle else { throw DatabaseError.closed }
            let began: Int32 = sqlite3_exec(handle, "BEGIN IMMEDIATE", nil, nil, nil)
            guard began == SQLITE_OK else { throw DatabaseError(code: began, handle: handle) }
            do {
                let result: R = try body(&connection)
                let committed: Int32 = sqlite3_exec(handle, "COMMIT", nil, nil, nil)
                guard committed == SQLITE_OK else { throw DatabaseError(code: committed, handle: handle) }
                return result
            } catch {
                // A failed COMMIT leaves the transaction open, so it rolls back too.
                sqlite3_exec(handle, "ROLLBACK", nil, nil, nil)
                // A table created inside the transaction is gone again, but a statement compiled against it would be
                // kept and fail on its next step instead of creating the table. Rolling back is rare, so every kept
                // statement is dropped and compiled again on next use.
                for statement: OpaquePointer in connection.statements.values { sqlite3_finalize(statement) }
                connection.statements = [:]
                throw error
            }
        }
    }

    /// Saves every draft in `drafts` into this database, all or nothing, then removes them from `drafts`.
    ///
    ///     try database.save(drafts: context.drafts)
    ///
    /// Each draft is saved over the stored row with its id by ``Database/Row/merging(_:)``: fast-forwarded, merged,
    /// or left alone when there is nothing to write, all inside one ``transaction(_:)``. A draft that cannot be saved,
    /// such as a delete of a row edited since, rolls the whole save back: the draft is stamped with its
    /// ``Database/Failure`` and the failure is thrown, and every draft stays for the app to resolve and save again.
    ///
    /// The drafts' lock is held throughout, drafts first and this database second, the one order locks are ever
    /// taken in. So no draft can change between being read and being removed, and inserting waits for a save.
    /// - Throws: A ``Database/Failure``, or a database error.
    func save(drafts: Database) throws {
        try drafts.connection.withLock { (staged: inout Connection) throws -> Void in
            // The drafts database holds only draft tables, one per type, so its own list of tables is the list to save.
            guard let handle: OpaquePointer = staged.handle else { throw DatabaseError.closed }
            let list: OpaquePointer = try staged.statement(#"SELECT name FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite\_%' ESCAPE '\'"#)
            var tables: [String] = []
            var stepped: Int32 = sqlite3_step(list)
            while stepped == SQLITE_ROW {
                if let name: UnsafePointer<UInt8> = sqlite3_column_text(list, 0) { tables.append(String(cString: name)) }
                stepped = sqlite3_step(list)
            }
            sqlite3_reset(list)
            guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }

            // Read before taking this database's lock, so the transaction holds it no longer than the writes need.
            var pending: [(table: String, drafts: [Row])] = []
            for table: String in tables {
                let rows: [Row] = try staged.fetch(in: table)
                if !rows.isEmpty { pending.append((table: table, drafts: rows)) }
            }
            guard !pending.isEmpty else { return }

            // The draft that could not be saved, to stamp once the transaction has rolled back.
            var failed: (table: String, draft: Row, failure: Failure)? = nil
            do {
                try transaction { (connection: inout Connection) throws -> Void in
                    for (table, rows) in pending {
                        for draft: Row in rows {
                            do {
                                try connection.save(draft, into: table)
                            } catch let failure as Failure {
                                failed = (table: table, draft: draft, failure: failure)
                                throw failure
                            }
                        }
                    }
                }
            } catch {
                if let failed {
                    var stamped: Row = failed.draft
                    stamped.failure = failed.failure
                    try staged.insert(stamped, into: failed.table)
                }
                throw error
            }

            // Committed: every draft is on disk, so none is needed any more.
            for (table, rows) in pending {
                for draft: Row in rows { _ = try staged.remove(id: draft.id, from: table) }
            }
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
    mutating func fetch(id: Database.Row.ID, in table: String) throws -> Database.Row? {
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
        return row(id, from: statement)
    }

    /// The model with `id`, decoded as `type` from its own table, or nil when there is none, it is deleted, or it
    /// does not decode. On a connection whose lock the caller holds, as inside ``Database/transaction(_:)``.
    ///
    ///     let person: Person? = connection.fetch(Person.self, id: id)
    ///
    /// This is where a stored row first meets the app's type, so it is where rows are validated. A row's `schema`
    /// means a schema that fully describes its value: saving carries forward the fields of a row whose schema is not
    /// the app's, so the app's schema is stamped only when the app would write the value back unchanged.
    ///
    /// | Stored row | Returns | Writes |
    /// |---|---|---|
    /// | No table, no row, or a tombstone | nil | nothing |
    /// | The app's schema | the model | nothing |
    /// | Another schema or none, and it does not decode | nil | ``Database/Failure/schemaMismatch`` |
    /// | Another schema or none, and it encodes back to the same bytes | the model | the app's schema |
    /// | Another schema or none, and it encodes back differently | the model | nothing; saving carries its fields |
    ///
    /// A row whose server version moved on under an edit made here, ``Database/Row/needsMerge``, is merged first by
    /// ``Database/Row/merge(as:using:)``, now that its type is known, and the merge is written. A merge that fails is
    /// stamped instead, and this device's version is returned, so the app still reads what it wrote; the merge is
    /// tried again on every fetch until the app resolves it, by inserting or deleting.
    ///
    /// A row stamped ``Database/Failure/schemaMismatch`` is decoded again on every fetch, so a newer version of the
    /// app reads it, and the stamp is cleared once it decodes. Any other failure leaves the value readable. Besides a
    /// waiting merge, only `schema` and `failure` are ever written: the value, its time, and its sync state are the
    /// app's and the server's to change. A stamp that cannot be written is skipped, since the read itself was sound;
    /// the next fetch tries again.
    ///
    /// Nothing here is the app's to recover from, so it does not throw. A type with no schema, an id that cannot
    /// encode, or a database error, such as an I/O error, a corrupt file, or a closed database, traps.
    public mutating func fetch<T: Codable & Identifiable & SendableMetatype>(_ type: T.Type, id: T.ID) -> T? where T.ID: Encodable {
        let schema: (id: JSONSchema.ID, table: String, schema: JSONSchema, type: any (Codable & SendableMetatype).Type, merge: DefaultMerge<JSONRepresentation>)
        let stored: Database.Row
        do {
            schema = try Database.schemas[type: type]
            let key: Database.Row.ID = try JSONRepresentation(id)
            guard let found: Database.Row = try fetch(id: key, in: schema.table) else { return nil }
            stored = found
        } catch {
            preconditionFailure("Fetching \(id) as \(type) failed: \(error)")
        }
        // The merge and stamps to write, if any differ from the stored row.
        var stamped: Database.Row = stored
        // Whether no merge is left waiting; a failed one keeps its own failure stamped.
        var merged: Bool = true
        if stored.needsMerge {
            do throws(Database.Failure) { try stamped.merge(as: type, using: schema.merge) }
            catch { stamped.failure = error; merged = false }
        }

        let model: T?
        if let value: Data = stamped.value {
            do {
                let decoded: T = try JSONBDecoder().decode(type, from: value)
                model = decoded
                if merged, stamped.failure == .schemaMismatch { stamped.failure = nil }
                // The fast path, for every row this app wrote or already validated, skips the encode.
                if stamped.schema != schema.id, (try? JSONBEncoder().encode(decoded)) == value { stamped.schema = schema.id }
            } catch {
                model = nil
                stamped.failure = .schemaMismatch
            }
        } else {
            model = nil
        }

        if stamped != stored {
            // A merge of two deletions leaves nothing to keep.
            if stamped.ours == nil && stamped.theirs == nil { _ = try? remove(id: stamped.id, from: schema.table) }
            else { try? insert(stamped, into: schema.table) }
        }
        return model
    }

    /// Writes `value` to its type's table over the row with its id, keeping what the stored row knows that the app's
    /// type does not. On a connection whose lock the caller holds, as inside ``Database/transaction(_:)``.
    ///
    ///     try connection.insert(person)
    ///
    /// The value is saved over the stored row by ``Database/Row/merging(_:)``, as a draft that checked out the stored
    /// value: the lock is held, so that is exactly what it replaces, and the merge always fast-forwards. That keeps:
    /// - fields the app's type does not know, such as a newer version's or the server's, when the stored row's schema
    ///   is not the app's, so the row keeps its own schema;
    /// - the server's version, `theirs` and its `tag`, with the value in `ours`, so syncing sees an edit to upload;
    ///   a value equal to the server's leaves the row in sync.
    ///
    /// A value equal to the stored one writes nothing. A tombstone is brought back, and any failure clears.
    ///
    /// It replaces whatever is stored: without the version the app read, it cannot tell a stale model from a new one.
    /// A ``Database/Context`` keeps that version for each draft, so apps insert through one.
    ///
    /// A type with no schema, or a value or id that cannot encode, is a programmer error and traps, as in
    /// ``Database/Context/insert(_:)``.
    /// - Throws: ``Database/Failure/schemaMismatch`` when the carried value does not decode as `T`, or a database
    ///   error, so a transaction rolls back.
    public mutating func insert<T: Codable & Identifiable & SendableMetatype>(_ value: T) throws where T.ID: Encodable {
        var incoming: Database.Row
        let table: String
        do {
            let schema: (id: JSONSchema.ID, table: String, schema: JSONSchema, type: any (Codable & SendableMetatype).Type, merge: DefaultMerge<JSONRepresentation>) = try Database.schemas[type: T.self]
            table = schema.table
            incoming = Database.Row(
                id: try JSONRepresentation(value.id),
                schema: schema.id,
                modified: Date(),
                ours: try JSONBEncoder().encode(value)
            )
        } catch {
            preconditionFailure("""
                \(T.self) cannot be stored: \(error)
                Stored enums must be raw-value enums that conform to CaseIterable, and dictionaries must be keyed by String.
                """)
        }
        guard let stored: Database.Row = try fetch(id: incoming.id, in: table) else {
            try insert(incoming, into: table)
            return
        }
        incoming.theirs = stored.value
        // Not `stored.merging(incoming) ?? incoming`: nil means nothing to write.
        guard let written: Database.Row = try stored.merging(incoming) else { return }
        try insert(written, into: table)
    }

    /// Deletes the model of `type` with `id` by leaving a tombstone, a row whose `ours` is ``Database/Row/tombstone``,
    /// so the deletion can sync, as ``Database/Context/delete(_:id:)`` does. On a connection whose lock the caller
    /// holds, as inside ``Database/transaction(_:)``.
    ///
    ///     try connection.delete(Person.self, id: person.id)
    ///
    /// The tombstone is saved over the stored row by ``Database/Row/merging(_:)``, as ``insert(_:)`` saves a value: it
    /// keeps the server's version, `theirs` and its `tag`, so syncing sees a deletion to upload. A row that
    /// never synced is removed instead, as the server has nothing to delete. With no stored row, or one already
    /// deleted, it writes nothing.
    ///
    /// A type with no schema, or an id that cannot encode, is a programmer error and traps.
    /// - Throws: A database error, so a transaction rolls back.
    public mutating func delete<T: Codable & Identifiable & SendableMetatype>(_ type: T.Type, id: T.ID) throws where T.ID: Encodable {
        var tombstone: Database.Row
        let table: String
        do {
            let schema: (id: JSONSchema.ID, table: String, schema: JSONSchema, type: any (Codable & SendableMetatype).Type, merge: DefaultMerge<JSONRepresentation>) = try Database.schemas[type: type]
            table = schema.table
            tombstone = Database.Row(id: try JSONRepresentation(id), schema: schema.id, modified: Date(), ours: Database.Row.tombstone)
        } catch {
            preconditionFailure("""
                \(T.self) cannot be stored: \(error)
                Stored enums must be raw-value enums that conform to CaseIterable, and dictionaries must be keyed by String.
                """)
        }
        guard let stored: Database.Row = try fetch(id: tombstone.id, in: table) else { return }
        tombstone.theirs = stored.value
        guard let written: Database.Row = try stored.merging(tombstone) else { return }
        // A tombstone the server never saw, or one it already has, leaves nothing to tell it, so the row itself goes,
        // as saving does.
        if written.tag == nil || written.ours == nil && written.theirs == nil { _ = try remove(id: written.id, from: table) }
        else { try insert(written, into: table) }
    }

    // MARK: Syncing with a server

    /// Writes the server's version of a record, as JSON text, to `table` as the row with `id`, for a type this app
    /// may not even have, such as one a newer version added. On a connection whose lock the caller holds, as inside
    /// ``Database/transaction(_:)``, so a whole batch of changes commits with the server's cursor for it.
    ///
    ///     try connection.insert(json: text, id: .string(recordName), tag: systemFields, into: "Person")
    ///
    /// `table` is a type's name as ``Database/tableName(for:)`` writes it, and `id` the model's id as JSON, the form
    /// rows keep: `.number("42")` for an `Int`, `.string(…)` for a `UUID`. `tag` is the server's metadata for this
    /// version, such as an ETag or `CKRecord` system fields, sent back with the next upload. The JSON is converted to
    /// JSONB without a type, so no field is dropped, and with the same encoder as every other value, so equal values
    /// have equal bytes.
    ///
    /// It never merges, as the row's type may not be known yet: it becomes `theirs`, and an edit made here waits in
    /// `ours` with the version it was made from in `base`, for a typed ``fetch(_:id:)`` or ``fetch(_:type:limit:)``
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
    public mutating func insert(json: String, id: Database.Row.ID, tag: Data, into table: String) throws {
        try validate(table)
        let theirs: Data = try JSONBEncoder().encode(try JSONRepresentation(parsing: json))
        try receive(theirs, id: id, tag: tag, in: table)
    }

    /// Records that the server deleted the record with `id` from `table`, as ``insert(json:id:tag:into:)`` records a
    /// new version: `theirs` becomes nil, with the server's `tag` for the deletion.
    ///
    ///     try connection.delete(id: .string(recordName), tag: systemFields, from: "Person")
    ///
    /// A row with no edit here, or one deleted here too, is removed. An edit made here is kept, waiting to merge,
    /// and the merge stamps ``Database/Failure/deletedOnServer`` so the app can choose to restore it or let it go.
    /// - Throws: A ``DatabaseError`` for a table name that is empty, holds a double quote, or begins with `sqlite_` or `_`,
    ///   or a database error, so a transaction rolls back.
    public mutating func delete(id: Database.Row.ID, tag: Data, from table: String) throws {
        try validate(table)
        try receive(nil, id: id, tag: tag, in: table)
    }

    /// The rows waiting to upload, oldest change first, with the table each belongs to. On a connection whose lock
    /// the caller holds, as inside ``Database/transaction(_:)``.
    ///
    ///     let pending: [(table: String, row: Database.Row)] = try connection.fetch(.pending, limit: 400)
    ///     for (table, row) in pending {
    ///         // Upload `try row.json`, or a deletion when it is nil, with `row.tag` as the precondition.
    ///     }
    ///
    /// `type` is a table name, as ``Database/tableName(for:)`` writes it, to fetch from one type; nil fetches from
    /// every type. `limit` caps the rows read from each table, and the whole result; nil, or a negative limit, reads
    /// them all.
    ///
    /// A row waiting to merge, ``Database/Row/needsMerge``, is merged first by ``Database/Row/merge(as:using:)``
    /// when its type is registered, and the merge is written. One whose type is not registered yet is skipped, to
    /// upload once it is; registering the types an app syncs at launch, with ``Database/register(_:)``, avoids that.
    /// A merge that fails is stamped on the row, which is skipped, as is any row with a failure, until the app
    /// resolves it. So a limit can return fewer rows than there are to upload.
    /// - Throws: A ``DatabaseError`` for a table name that is empty, holds a double quote, or begins with `sqlite_` or `_`,
    ///   or a database error.
    public mutating func fetch(_ filter: Database.Row.Filter, type: String? = nil, limit: Int? = nil) throws -> [(table: String, row: Database.Row)] {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        // One table, or every table this database has created.
        let tables: [String]
        if let type {
            try validate(type)
            tables = [type]
        } else {
            // Tables beginning with `_` are the database's own, such as the tokens table, and hold no rows.
            let list: OpaquePointer = try statement(#"SELECT name FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite\_%' ESCAPE '\' AND name NOT LIKE '\_%' ESCAPE '\'"#)
            var names: [String] = []
            var stepped: Int32 = sqlite3_step(list)
            while stepped == SQLITE_ROW {
                if let name: UnsafePointer<UInt8> = sqlite3_column_text(list, 0) { names.append(String(cString: name)) }
                stepped = sqlite3_step(list)
            }
            sqlite3_reset(list)
            guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
            tables = names
        }

        // Read first, then merge, so no write happens while a statement is stepping. The partial index on `modified`
        // holds exactly the rows with `ours`, already in order.
        var found: [(table: String, row: Database.Row)] = []
        for table: String in tables {
            let sql: String = #"SELECT schema, modified, failure, ours, theirs, base, tag, id FROM "\#(table)" WHERE ours IS NOT NULL AND failure IS NULL ORDER BY modified LIMIT ?1"#
            let statement: OpaquePointer
            do { statement = try self.statement(sql) }
            catch let error as DatabaseError where error.message.hasPrefix("no such table") { continue }
            defer { sqlite3_reset(statement) }
            // A negative limit is no limit.
            let bound: Int32 = sqlite3_bind_int64(statement, 1, Int64(limit ?? -1))
            guard bound == SQLITE_OK else { throw DatabaseError(code: bound, handle: handle) }
            var stepped: Int32 = sqlite3_step(statement)
            while stepped == SQLITE_ROW {
                found.append((table: table, row: row(try rowID(statement, 7), from: statement)))
                stepped = sqlite3_step(statement)
            }
            guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
        }
        if tables.count > 1 { found.sort { $0.row.modified < $1.row.modified } }
        if let limit, limit >= 0, found.count > limit { found.removeLast(found.count - limit) }

        var pending: [(table: String, row: Database.Row)] = []
        pending.reserveCapacity(found.count)
        for (table, stored) in found {
            guard stored.needsMerge else {
                pending.append((table: table, row: stored))
                continue
            }
            guard let entry: (id: JSONSchema.ID, table: String, schema: JSONSchema, type: any (Codable & SendableMetatype).Type, merge: DefaultMerge<JSONRepresentation>) =
                Database.schemas[table: table] else { continue }
            var merged: Database.Row = stored
            do throws(Database.Failure) {
                try merged.merge(as: entry.type, using: entry.merge)
            } catch {
                merged.failure = error
                try insert(merged, into: table)
                continue
            }
            // A merge that settles on the server's version leaves nothing to upload.
            if merged.ours == nil && merged.theirs == nil { _ = try remove(id: merged.id, from: table) }
            else { try insert(merged, into: table) }
            if merged.needsUpload { pending.append((table: table, row: merged)) }
        }
        return pending
    }

    /// Records that the server accepted `row`, as ``fetch(_:type:limit:)`` returned it, and gave its new version
    /// `tag`. On a connection whose lock the caller holds, as inside ``Database/transaction(_:)``.
    ///
    ///     try connection.insert(uploaded: row, tag: systemFields, into: table)
    ///
    /// What was sent becomes `theirs`, with `tag`, and `base` and any failure clear. `ours` clears too, so the row is
    /// in sync, unless the app changed it again while the upload ran: then the new change waits to upload over what
    /// was sent. An uploaded deletion removes the row. A row removed since does nothing.
    /// - Throws: A ``DatabaseError`` for a table name that is empty, holds a double quote, or begins with `sqlite_` or `_`,
    ///   or a database error, so a transaction rolls back.
    public mutating func insert(uploaded row: Database.Row, tag: Data, into table: String) throws {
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
    ///     try connection.failure(.recordTooLarge, id: row.id, table: table)
    ///
    /// Only `failure` is written. Inserting or deleting the model clears it, as does a new version from the server.
    /// A missing row does nothing.
    /// - Throws: A ``DatabaseError`` for a table name that is empty, holds a double quote, or begins with `sqlite_` or `_`,
    ///   or a database error, so a transaction rolls back.
    public mutating func failure(_ failure: Database.Failure, id: Database.Row.ID, table: String) throws {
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
    ///         for record in changed { try connection.insert(json: record.json, id: record.id, tag: record.tag, into: record.type) }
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
    ///     let token: Data? = try connection.fetch(.token, in: "Notes")
    ///
    /// - Throws: A database error.
    public mutating func fetch(_ token: Database.Token, in zone: String? = nil) throws -> Data? {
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
    /// by the rules of ``insert(json:id:tag:into:)``. Never merges.
    fileprivate mutating func receive(_ theirs: Data?, id: Database.Row.ID, tag: Data, in table: String) throws {
        guard let stored: Database.Row = try fetch(id: id, in: table) else {
            // Nothing here: the server's version as it is, or nothing at all for a deletion.
            guard let theirs else { return }
            try insert(Database.Row(id: id, schema: nil, modified: Date(), theirs: theirs, tag: tag), into: table)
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

        if written.ours == nil && written.theirs == nil { _ = try remove(id: id, from: table) }
        else if written != stored { try insert(written, into: table) }
    }

    /// Writes every field of `row` to `table`, replacing the row with the same id: an upsert, as
    /// ``Database/Context/insert(_:)`` is. Creates the table the first time a type is written.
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

        // Each bind returns SQLITE_OK or the first error, so they are checked together.
        let schema: Data? = row.schema.map { (schema: UUID) -> Data in withUnsafeBytes(of: schema.uuid) { Data($0) } }
        let milliseconds: Int64 = Int64((row.modified.timeIntervalSince1970 * 1000).rounded())
        let codes: [Int32] = [
            try bind(row.id, to: statement, at: 1),
            bind(schema, to: statement, at: 2),
            sqlite3_bind_int64(statement, 3, milliseconds),
            row.failure.map { (failure: Database.Failure) -> Int32 in
                sqlite3_bind_text(statement, 4, failure.rawValue, -1, transient)
            } ?? sqlite3_bind_null(statement, 4),
            bind(row.ours, to: statement, at: 5),
            bind(row.theirs, to: statement, at: 6),
            bind(row.base, to: statement, at: 7),
            bind(row.tag, to: statement, at: 8),
        ]
        if let failed: Int32 = codes.first(where: { $0 != SQLITE_OK }) {
            throw DatabaseError(code: failed, handle: handle)
        }
        let stepped: Int32 = sqlite3_step(statement)
        guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
    }

    /// Removes the row with `id` from `table` and returns it, or returns nil when there is none, as
    /// `Dictionary.removeValue(forKey:)` does. A missing table means no rows rather than an error.
    ///
    /// This deletes the row itself. Deleting a model leaves a tombstone instead, a row whose `value` is nil, so the
    /// deletion can sync; removing is for rows that are finished with, such as saved drafts.
    fileprivate mutating func remove(id: Database.Row.ID, from table: String) throws -> Database.Row? {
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

    /// Saves `draft` over the row with its id in `table`: merged with the stored row by
    /// ``Database/Row/merging(_:)``, written as it is when there is none, or left alone when there is nothing to
    /// write. A tombstone for a row that never synced removes the row instead, as the server has nothing to delete. Runs inside ``Database/transaction(_:)``, so a whole save commits or rolls back together.
    /// - Throws: ``Database/Failure/localMergeConflict``, or a database error.
    fileprivate mutating func save(_ draft: Database.Row, into table: String) throws {
        // Not `stored?.merging(draft) ?? draft`: a stored row that merges to nil means nothing to write, not the draft.
        let written: Database.Row?
        if let stored: Database.Row = try fetch(id: draft.id, in: table) {
            written = try stored.merging(draft)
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
        // A tombstone the server never saw, or one it already has, leaves nothing to tell it, so the row itself goes.
        if written.isDeleted && (written.tag == nil || written.ours == nil) { _ = try remove(id: written.id, from: table) }
        else { try insert(written, into: table) }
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

extension Database {
    /// What ``Connection/fetch(_:in:)`` reads: the server's token for a zone, kept by
    /// ``Connection/insert(token:zone:)``. Its one case lets the fetch read as `fetch(.token, in: zone)`, beside
    /// `fetch(.pending)`, while returning a token rather than rows.
    public enum Token: Hashable, Sendable {
        case token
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
/// REAL. A composite id (an object or array) binds as its JSONB.
private func bind(_ id: Database.Row.ID, to statement: OpaquePointer?, at index: Int32) throws -> Int32 {
    switch id {
    case .string(let text):
        return sqlite3_bind_text(statement, index, text, Int32(text.utf8.count), transient)
    case .number(let text):
        if let integer: Int64 = Int64(text) { return sqlite3_bind_int64(statement, index, integer) }
        if let real: Double = Double(text) { return sqlite3_bind_double(statement, index, real) }
        return sqlite3_bind_text(statement, index, text, Int32(text.utf8.count), transient)
    default:
        return bind(try JSONBEncoder().encode(id), to: statement, at: index)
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

/// The id in `column` of the current result row, read back as `bind(_:to:at:)` bound it:
/// TEXT as a string, INTEGER or REAL as a number, and a BLOB as the JSONB of a composite id.
private func rowID(_ statement: OpaquePointer?, _ column: Int32) throws -> Database.Row.ID {
    switch sqlite3_column_type(statement, column) {
    case SQLITE_INTEGER:
        return .number(String(sqlite3_column_int64(statement, column)))
    case SQLITE_FLOAT:
        return .number(String(sqlite3_column_double(statement, column)))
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
