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
    /// with its `tag`; or its answer to an upload, holding that ``Row/upload``. A draft of a type registered on the
    /// database merges here, by the type's own rules, through the connection. A draft of any other type is stored as
    /// the server sent it, with an edit made here waiting in `ours` and the version it was made from in `base`, and
    /// the same reconcile merges it when its type is registered. Server data never needs a registered type.
    ///
    /// | Stored row | Outcome |
    /// |---|---|
    /// | None | The server's version, validated and stamped once its type is registered; nothing for a deletion. |
    /// | In sync, or deleted here and on the server | The server's version, in sync. |
    /// | Edited here | Merged with the server's version from the version the edit was made from, now or once the type is registered, even when the two are equal, as both may have added one like; a merge that fails is stamped and waits for the app. |
    /// | Edited here, its upload in flight | Kept beside the edit, unmerged, until the answer: only that says whether the server's version holds what was sent. |
    ///
    /// An answer matches the row's upload in flight by its key, and one to an upload no longer in flight changes
    /// nothing, so an answer repeated after sending again, or arriving late, is harmless. A save makes what was sent
    /// the server's version, and never changes what the app sees: in sync, unless the app changed the row again while
    /// the upload ran, and then that change, made from what was sent, waits to upload, a deletion included. A version
    /// that arrived while it was in flight came after what was sent, so a change made since merges with it from what
    /// was sent. A conflict leaves such a version to merge from the version before it, as the server never took what
    /// was sent. A refusal is stamped only while the row still holds what was refused; a new server version clears
    /// any failure. A row left with neither `ours` nor `theirs` is removed.
    ///
    /// The token is kept in this database's own `_token` table, which no type's table can be named, in the same
    /// transaction as the changes it ends; a nil token forgets it. The files a server's downloads name are copied into
    /// ``assetsDirectory`` first, under the write lock, as an app's are.
    ///
    /// All or nothing: on any error nothing is written, the drafts stay, and the error is thrown.
    func save(_ context: Context) throws {
        // The tables the save wrote, and the draft a failure was stamped on, whose readers hear of it once both locks
        // are released, so they may read the context at once.
        var written: Set<String> = []
        var stamped: [Context.Dependency] = []
        defer {
            commits.notify(written)
            context.changes.notify(stamped)
        }
        // The context's lock first, then the database's, as every save takes them.
        try context.drafts.connection.withLock { (drafts: inout Connection) throws -> Void in
            guard drafts.handle != nil else { throw DatabaseError.closed }
            // Each table that holds drafts, with the type the app's drafts in it were made from; nil for a table of the
            // server's changes alone, which saves under the type the container registered, if any.
            var received: [(table: String, local: Schema?)] = []
            for table: String in drafts.changed {
                var local: Schema? = drafts.schemas.values.first { (schema: Schema) -> Bool in schema.table == table }
                if local != nil, try !drafts.hasLocalDraft(in: table) { local = nil }
                received.append((table: table, local: local))
            }
            let token: Data?? = context.token.withLock { (token: inout Data??) -> Data?? in token }
            let files: [String: Data] = context.files.withLock { (files: inout [String: Data]) -> [String: Data] in files }
            guard !received.isEmpty || token != nil else { return }

            // Apply delete rules once every table has merged, including links added in this save.
            var deleted: [Relationship.Endpoint: any Relationship.Model.Type] = [:]
            // The app's draft that failed to merge, to stamp once the save has rolled back.
            var failed: (table: String, id: Row.ID)? = nil
            do {
                // Reserve the writer before copying files so another connection opening the store cannot
                // reclaim them before the rows that name them commit.
                let copiesFiles: Bool = !files.isEmpty || received.contains { $0.local?.assets != nil }
                try transaction(immediate: copiesFiles, written: &written) { (connection: inout Connection) throws -> Void in
                    for (name, data): (String, Data) in files {
                        try Assets.store(data, named: name, in: assetsDirectory)
                    }
                    for (table, local): (String, Schema?) in received {
                        let schema: Schema? = local ?? connection.schemas.values.first { (schema: Schema) -> Bool in schema.table == table }
                        if let schema { try connection.register(schema) }
                        try drafts.forEachRow(in: table) { (draft: Row) throws -> Void in
                            let stored: Row? = try connection.fetch(id: draft.id, in: table)
                            if draft.tag == nil, draft.ours != nil {
                                // The app's edit, merged over the stored row from the version it was made from, `base`.
                                guard let schema else { preconditionFailure("The app's drafts register their type before saving.") }
                                failed = (table: table, id: draft.id)
                                try connection.merge(draft, over: stored, into: table, using: schema)
                                if draft.isDeleted, schema.type != Relationship.Reference.self {
                                    deleted[Relationship.Endpoint(table, draft.id)] = schema.type
                                }
                                failed = nil
                                return
                            }
                            if let upload: Row.Upload = draft.upload {
                                // The server's answer to an upload. One to an upload no longer in flight, such as the
                                // answer to a send repeated after a lost one, was already received.
                                guard var row: Row = stored, row.upload?.key == upload.key else { return }
                                row.upload = nil
                                let visible: Data = row.value ?? Row.tombstone
                                var refusal: Failure? = nil
                                if let tag: Data = draft.tag {
                                    if row.tag == upload.tag {
                                        // Saved, and nothing arrived since it was sent: what was sent is the server's
                                        // version now. What the app sees never changes: a change made while the upload
                                        // ran, an undo or a deletion included, was made from what was sent, so it
                                        // waits to upload with nothing to merge.
                                        row.ours = visible == upload.sent ? nil : visible
                                        row.theirs = upload.sent == Row.tombstone ? nil : upload.sent
                                        row.base = nil
                                        row.tag = tag
                                        row.failure = nil
                                    } else if visible == upload.sent {
                                        // Saved, and a newer server version arrived while it was in flight, made from
                                        // what was sent, with nothing changed here since: that version is the value.
                                        row.ours = nil
                                        row.base = nil
                                    } else {
                                        // Saved, and a newer version arrived, made from what was sent, as was the
                                        // change made here since: they merge from what was sent.
                                        row.base = (row.theirs ?? Row.tombstone) == upload.sent ? nil : upload.sent
                                    }
                                } else if let failure: Failure = draft.failure, visible == upload.sent {
                                    // Refused, and the row still holds what was refused: it stops uploading until the
                                    // app resolves it. A change made since was not refused, and uploads next.
                                    refusal = failure
                                }
                                // A conflict keeps everything as it is: a version that arrived meanwhile merges now
                                // from `base`, the version before it, and otherwise the next pull brings one.
                                // A value that changed, such as a newer version taken whole, is not yet validated.
                                if row.value != stored?.value { row.schema = nil }
                                // A version left to merge, or a value no longer validated, is settled by the type
                                // now; any other answer writes as it is.
                                if let schema, row.needsMerge || (row.value != nil && row.schema != schema.id) {
                                    try connection.reconcile(row, over: stored, using: schema, refusal: refusal)
                                } else {
                                    if let refusal { row.failure = refusal }
                                    if let schema { assert(row.stampHolds(using: schema), "A schema was stamped on \(row.id) without validating it.") }
                                    try connection.persist(row, over: stored, in: table)
                                }
                                return
                            }
                            guard let tag: Data = draft.tag else { return }
                            // The server's version, or its deletion.
                            let theirs: Data? = draft.theirs
                            var written: Row? = nil
                            if var row: Row = stored {
                                if theirs != row.theirs { row.failure = nil }
                                if row.upload != nil {
                                    // An upload is in flight, and only its answer says whether this version already
                                    // holds what was sent: it waits beside the app's value, unmerged, from the version
                                    // before it, as if the server had not saved the upload. A save's answer moves that
                                    // ancestor to what was sent.
                                    if theirs != row.theirs || tag != row.tag {
                                        if row.ours == nil { row.ours = row.theirs ?? Row.tombstone }
                                        if row.base == nil { row.base = row.theirs ?? Row.tombstone }
                                    }
                                } else if row.ours == nil || (row.value == nil && theirs == nil) {
                                    // Nothing waiting here, or deleted on both sides: the server's version is the
                                    // value. An equal edit made here is not taken for this one, as it may be another
                                    // device's equal change, such as one more like; it merges below.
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
                            guard let row: Row = written else { return }
                            if let schema {
                                try connection.reconcile(row, over: stored, using: schema)
                            } else {
                                // A type not registered yet: stored as the server sent it, merged once it is.
                                try connection.persist(row, over: stored, in: table)
                            }
                        }
                    }

                    try connection.applyDeleteRules(deleted: deleted, released: drafts.released, exclusive: drafts.exclusive)

                    // The token, with the changes it ends, in a table of one row.
                    guard let handle: OpaquePointer = connection.handle else { throw DatabaseError.closed }
                    if let token {
                        let sql: String = token == nil
                            ? #"DELETE FROM "_token""#
                            : #"INSERT INTO "_token" (id, token) VALUES (1, ?1) ON CONFLICT (id) DO UPDATE SET token = excluded.token"#
                        var compiled: OpaquePointer? = try connection.statement(ifTablesExist: sql)
                        if compiled == nil, token != nil {
                            // Nothing to forget yet, when forgetting.
                            let create: String = #"CREATE TABLE "_token" (id INTEGER PRIMARY KEY CHECK (id = 1), token BLOB NOT NULL) STRICT"#
                            let created: Int32 = sqlite3_exec(handle, create, nil, nil, nil)
                            guard created == SQLITE_OK else { throw DatabaseError(code: created, handle: handle) }
                            compiled = try connection.statement(sql)
                        }
                        if let statement: OpaquePointer = compiled {
                            defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
                            if let token {
                                let code: Int32 = Database.Connection.bind(token, to: statement, at: 1)
                                guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
                            }
                            let stepped: Int32 = sqlite3_step(statement)
                            guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
                        }
                    }
                }
            } catch let failure as Failure {
                // Rolled back, every draft kept; the app's draft that failed says why.
                if let failed, var draft: Row = try drafts.fetch(id: failed.id, in: failed.table) {
                    draft.failure = failure
                    try drafts.insert(draft, into: failed.table)
                    stamped = [.row(failed.table, id: failed.id)]
                    drafts.move(stamped)
                }
                throw failure
            }

            // Saved: the drafts are done with. A token received on another thread while this saved waits for the
            // next save, as only the token read above was saved; so do files named since.
            drafts.removeAll()
            context.token.withLock { (pending: inout Data??) -> Void in
                if pending == token { pending = nil }
            }
            context.files.withLock { (pending: inout [String: Data]) -> Void in
                for name: String in files.keys { pending.removeValue(forKey: name) }
            }
        }
    }
}
