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
            // Only the tables written since the drafts were last cleared hold any.
            for table: String in drafts.changed {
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
                            // Older files may already hold a rounded REAL for this unsigned ID. Never
                            // guess its owner or silently create a second row. The old key is indexed.
                            if case .number(let text) = draft.id, text.utf8.count >= 19,
                               let unsigned = UInt64(text), unsigned > Int64.max,
                               try connection.withRow(id: .number(String(Double(unsigned))), in: table, { _ in true }) == true {
                                throw DatabaseError(code: SQLITE_MISMATCH, message: "Ambiguous legacy REAL key in \(table) for \(text). Audit the stored IDs before saving.")
                            }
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
                                if stored != nil { try connection.remove(id: row.id, from: table) }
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
            try drafts.removeAll()
            context.tokens.withLock { (tokens: inout [String: Data?]) -> Void in tokens = [:] }
        }
    }
}
