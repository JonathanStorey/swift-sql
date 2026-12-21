#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Synchronization
import Versioning

extension Database {
    /// Merges `context`'s drafts and tokens into the database in one transaction, then clears them: the writer
    /// behind ``Context/save()``. Saving nothing does nothing.
    ///
    /// An app's draft, `ours` with no `tag`, is the app's edit, made from `base`: its type is registered first, then
    /// it is merged over the stored row by ``Connection/merge(_:over:into:using:)``, as every app write is. A
    /// ``Failure`` rolls the whole save back, is stamped on that draft, and is thrown.
    ///
    /// Every other draft is the server's latest word on one record: its version in `theirs`, nil for a deletion,
    /// with its `tag`, and any refusal in `failure`, with what was refused in `base`; or, for an upload's
    /// confirmation, what was sent in `ours`, with the new `tag`, and in `base` the tag the upload was made from. A
    /// draft of a
    /// type registered on the database merges here, by the type's own rules, through the connection. A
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
    /// A confirmation makes what was sent the server's version, and never changes what the app sees: in sync, unless
    /// the app changed the row again while the upload ran, and then that change, made from what was sent, waits to
    /// upload, a deletion included. A confirmation that arrives after the row moved past the version its upload was
    /// made from, through a pull or a later answer, keeps the newer version and only marks what it confirms as sent. A
    /// new server version clears any failure; a refusal is stamped after, only while the row still holds what was
    /// refused. A row left with neither `ours` nor `theirs` is removed.
    ///
    /// Each token is kept in this database's own `_tokens` table, which no type's table can be named, in the same
    /// transaction as the changes it ends; a nil token forgets its zone's.
    ///
    /// All or nothing: on any error nothing is written, the drafts stay, and the error is thrown.
    func save(_ context: Context) throws {
        // The context's lock first, then the database's, as every save takes them.
        try context.drafts.connection.withLock { (drafts: inout Connection) throws -> Void in
            guard drafts.handle != nil else { throw DatabaseError.closed }
            // Keep only table metadata outside the writer lock. A context can
            // receive downloads before an app edit supplies the table's type.
            var received: [(table: String, local: Schema?)] = []
            for table in drafts.changed {
                var local = drafts.schemas.values.first { $0.table == table }
                if local != nil, try !drafts.hasLocalDraft(in: table) { local = nil }
                received.append((table, local))
            }
            let tokens: [String: Data?] = context.tokens.withLock { (tokens: inout [String: Data?]) -> [String: Data?] in tokens }
            guard !received.isEmpty || !tokens.isEmpty else { return }

            // The app's draft that failed to merge, to stamp once the save has rolled back.
            var failed: (table: String, id: Row.ID)? = nil
            do {
                try transaction { (connection: inout Connection) throws -> Void in
                    for (table, local) in received {
                        let schema = local ?? connection.schemas.values.first { $0.table == table }
                        if let schema { try connection.register(schema) }
                        try drafts.forEachRow(in: table) { draft in
                            let stored: Row? = try connection.fetch(id: draft.id, in: table)
                            if draft.tag == nil, draft.ours != nil {
                                // The app's edit, merged over the stored row from the version it was made from, `base`.
                                guard let schema else { preconditionFailure("The app's drafts register their type before saving.") }
                                failed = (table: table, id: draft.id)
                                try connection.merge(draft, over: stored, into: table, using: schema)
                                failed = nil
                                return
                            }
                            var written: Row? = stored
                            if let tag: Data = draft.tag, draft.ours != nil {
                                // A confirmation: what was sent, `ours`, is the server's version now. It never changes
                                // what the app sees: a change the app made while the upload ran, an undo or a deletion
                                // included, was made from what was sent, so it waits to upload with nothing to merge.
                                let sent: Data? = draft.value
                                let visible: Data? = stored?.value
                                if stored?.tag == draft.base {
                                    var row: Row = stored ?? Row(id: draft.id, schema: nil, modified: Date())
                                    row.ours = visible == sent ? nil : (visible ?? Row.tombstone)
                                    row.theirs = sent
                                    row.base = nil
                                    row.tag = tag
                                    row.failure = nil
                                    written = row
                                } else if var row: Row = stored, row.ours != nil, row.value == sent {
                                    // A late answer: a pull or a later answer already moved the row past the version
                                    // the upload was made from. The server's version and tag stay; only the change it
                                    // confirms is no longer waiting.
                                    row.ours = nil
                                    row.base = nil
                                    written = row
                                } else {
                                    return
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
                                    written = row
                                } else if let theirs {
                                    written = Row(id: draft.id, schema: nil, modified: Date(), theirs: theirs, tag: tag)
                                }
                                if let schema, let written {
                                    try connection.reconcile(written, over: stored, using: schema, refusal: draft.failure)
                                    return
                                }
                            }
                            // Confirmations, standalone refusals and unregistered downloads need no typed merge.
                            guard var row = written else { return }
                            // A refusal holds what was refused in `base`: a change the app made since is not refused.
                            if let failure = draft.failure, draft.base == nil || (row.value ?? Row.tombstone) == draft.base { row.failure = failure }
                            try connection.persist(row, over: stored, in: table)
                        }
                    }

                    // The tokens, with the changes they end. A nil zone is stored as "", as SQLite would let many NULLs
                    // share a primary key.
                    guard let handle: OpaquePointer = connection.handle else { throw DatabaseError.closed }
                    for (zone, token) in tokens {
                        let sql: String = token == nil
                            ? #"DELETE FROM "_tokens" WHERE zone = ?1"#
                            : #"INSERT INTO "_tokens" (zone, token) VALUES (?1, ?2) ON CONFLICT (zone) DO UPDATE SET token = excluded.token"#
                        var compiled: OpaquePointer? = try connection.statement(ifTablesExist: sql)
                        if compiled == nil {
                            // Nothing to forget yet.
                            guard token != nil else { continue }
                            let create: String = #"CREATE TABLE "_tokens" (zone TEXT PRIMARY KEY NOT NULL, token BLOB NOT NULL) STRICT"#
                            let created: Int32 = sqlite3_exec(handle, create, nil, nil, nil)
                            guard created == SQLITE_OK else { throw DatabaseError(code: created, handle: handle) }
                            compiled = try connection.statement(sql)
                        }
                        guard let statement: OpaquePointer = compiled else { continue }
                        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
                        var code: Int32 = sqlite3_bind_text(statement, 1, zone, Int32(zone.utf8.count), transient)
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
            context.discardDrafts(&drafts)
            // Token staging has its own lock. Leave later changes for the next save.
            context.tokens.withLock { pending in
                for (zone, token) in tokens where pending[zone] == .some(token) {
                    pending.removeValue(forKey: zone)
                }
            }
        }
    }
}
