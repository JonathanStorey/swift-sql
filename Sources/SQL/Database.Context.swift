#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Synchronization

extension Database {
    /// A scratchpad of uncommitted changes to a database, as SwiftData's `ModelContext` is to its container.
    ///
    ///     let context: Database.Context = database.mainContext
    ///     context.insert(note)
    ///     let read: Note? = try context.fetch(Note.self, id: note.id)
    ///     try context.save()
    ///
    /// A context keeps its changes as drafts, rows of the same shape as the database's, one table per type, in a
    /// private database in memory, until ``save()`` merges them all into the container in one transaction. The
    /// container's last commit is read under them through its file, attached read-only to the drafts, so a context
    /// never writes the container before it saves and never waits on its writer to read.
    ///
    /// An app's draft holds its value in `ours`, or ``Database/Row/tombstone`` for a deletion, and in `base` the
    /// container's value it was made from, read when the app first inserted or deleted that id here; nil when the
    /// container had none. A sync adapter receives the server's changes through a context of its own: each
    /// download, deletion, upload confirmation and refusal is written to the drafts as it arrives, with the
    /// server's `tag`, and the change token is kept beside them.
    ///
    ///     let inbox: Database.Context = Database.Context(database)
    ///     for record in page { try inbox.insert(json: record.json, id: record.id, tag: record.tag, type: record.type) }
    ///     inbox.insert(token: page.token)
    ///     try inbox.save()
    ///
    /// Keep the app's changes and the server's in separate contexts: both are kept by id, so a server's change to
    /// a record replaces an app's draft of it in the same context.
    ///
    /// Like `ModelContext`, a context made with ``init(_:)`` keeps its database alive, while the
    /// ``Database/mainContext`` does not: keep the database itself for as long as its main context is used.
    public final class Context: Sendable {
        /// The database the context commits to.
        ///
        /// Unowned: a database owns its main context, so a strong reference back would be a cycle. A context made
        /// with ``init(_:)`` keeps its container alive through `owner` instead.
        unowned let container: Database
        /// The container, held strongly, for a context made with ``init(_:)``; nil for the main context.
        private let owner: Database?
        /// The changes waiting for ``save()``: rows of the same shape as the database's, one table per type, in a
        /// private database in memory, written the moment they arrive and read by ``Database/save(_:)``. The
        /// container's file is attached to it read-only, as `container`.
        ///
        /// An app's draft holds its value in `ours` and the container's value it was made from in `base`, with no
        /// `tag`. A server's change holds its version in `theirs`, nil for a deletion, with its `tag`, and any refusal
        /// in `failure`. An upload's confirmation holds what was sent in `ours` instead, with the new `tag`. A later
        /// change to a record replaces the earlier one, and a refusal is stamped on whatever waits.
        ///
        /// Its connection's `schemas` keep each type the app touched here, inferred once and never registered, so
        /// saving knows the type of each table of app drafts.
        let drafts: Database
        /// The change tokens waiting for ``save()``, keyed by zone, `""` for none; a nil token forgets that zone's.
        let tokens: Mutex<[String: Data?]> = Mutex([:])
        /// Whether the container's file is attached to the drafts, read-only, as `container`. False for a container
        /// in memory, which has no file to attach, so its rows are read under its own lock instead.
        let attached: Bool
        /// The container's change count of each table when every app draft of it was last rebased onto the
        /// container, so ``fetch(_:id:)`` reads the container for its drafts only after the table changed.
        private let rebased: Mutex<[String: Int]> = Mutex([:])

        /// A new, empty context for `container`, separate from its ``Database/mainContext``, as
        /// `ModelContext(container)` is: it keeps `container` alive for as long as the context lives.
        ///
        ///     let background: Database.Context = Database.Context(database)
        public convenience init(_ container: Database) {
            self.init(container, owner: container)
        }

        /// The main context of `container`, which `container` owns, so it does not keep `container` alive.
        convenience init(mainOf container: Database) {
            self.init(container, owner: nil)
        }

        /// A context for `container`, holding it strongly through `owner` when the context is not its main one.
        ///
        /// Takes the container's lock once, to learn its file, so a context cannot be made inside the container's
        /// ``Database/transaction(_:)``.
        private init(_ container: Database, owner: Database?) {
            self.container = container
            self.owner = owner
            let drafts: Database
            do {
                drafts = try Database()
            } catch {
                // A database in memory fails to open only when memory runs out.
                preconditionFailure("A context could not open its drafts: \(error)")
            }
            // The container's file, or "" for a database in memory.
            let file: String = container.connection.withLock { (connection: inout Connection) -> String in
                guard let handle: OpaquePointer = connection.handle, let name: UnsafePointer<CChar> = sqlite3_db_filename(handle, "main") else { return "" }
                return String(cString: name)
            }
            attached = drafts.connection.withLock { (drafts: inout Connection) -> Bool in
                // Drafts live only as long as the context, so they need no journal to roll back to: each write is one
                // statement, and a save or rollback clears them whole. Only `main`: the container keeps its own.
                _ = sqlite3_exec(drafts.handle, "PRAGMA main.journal_mode=OFF", nil, nil, nil)
                // The container, read-only: each read sees its last commit, in a snapshot of the write-ahead log, so
                // it never waits on the container's writer, and the drafts cannot write it by mistake. Every
                // statement on the drafts names `main.` or `container.` for that reason.
                guard !file.isEmpty, let path: String = file.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return false }
                let uri: String = "file:\(path)?mode=ro".replacingOccurrences(of: "'", with: "''")
                return sqlite3_exec(drafts.handle, "ATTACH DATABASE '\(uri)' AS container", nil, nil, nil) == SQLITE_OK
            }
            self.drafts = drafts
        }
    }

    /// The database's own context: the same context on every access, as `ModelContainer.mainContext` is.
    ///
    ///     let context: Database.Context = database.mainContext
    ///
    /// The database owns it, and it does not keep the database alive, so `try Database().mainContext` is a context
    /// whose database is already gone, and using it traps. Keep the database, as an app does for its whole launch;
    /// for a context that keeps its own database alive, such as in a test or background work, use
    /// ``Context/init(_:)``.
    public var mainContext: Context {
        main.withLock { (main: inout Context?) -> Context in
            if let main { return main }
            // Created on first use.
            let context: Context = Context(mainOf: self)
            main = context
            return context
        }
    }
}

extension Database.Context {
    // MARK: Saving

    /// Merges every draft and token waiting in the context into its container in one transaction, then clears them.
    /// Saving a context with nothing waiting does nothing.
    ///
    ///     try context.save()
    ///
    /// An app's draft is merged over the container's row from its `base`, the draft winning each conflict, so an edit
    /// made here and a change that reached the container since, such as a download, both survive; a draft that
    /// changes nothing writes nothing. Its type is registered on the container first. The server's changes merge as
    /// ``Database/save(_:)`` describes.
    ///
    /// The save is all or nothing: if any draft fails, nothing is written, the error is thrown, and every draft still
    /// waits, so the caller can retry or drop the context. An app's draft whose merge fails, such as a deletion here
    /// of a value changed since, is stamped with the ``Database/Failure``, for the app to resolve by inserting or
    /// deleting again.
    public func save() throws {
        try container.save(self)
    }

    /// Drops every draft and token waiting in the context, as `ModelContext.rollback()` does: what a sync adapter
    /// calls when a batch fails partway, so the context can take the next one.
    public func rollback() {
        do {
            try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Void in try drafts.removeAll() }
        } catch {
            // Clearing tables in memory fails only when the drafts are closed or memory runs out.
            preconditionFailure("A context could not clear its drafts: \(error)")
        }
        tokens.withLock { (tokens: inout [String: Data?]) -> Void in tokens = [:] }
    }

    // MARK: The app's changes

    /// Keeps `value` as a draft, to merge into the container on ``save()``, replacing any draft with its id.
    ///
    ///     context.insert(note)
    ///
    /// The first insert or delete of an id here reads the container's value for it and keeps it as the draft's
    /// `base`, so saving knows what the app changed. That read only reads, from the container's last commit through
    /// its file attached read-only, so it never writes and never waits on a sync's transaction on another thread; a
    /// merge the server left waiting there is settled in memory first, so the draft starts from what ``fetch(_:id:)``
    /// shows. Later inserts change only the draft's value. Over a failure a save stamped on the draft, an insert is
    /// the app's answer to it: the draft is made from the container's value again, so the app's choice saves.
    ///
    /// It never throws, as SwiftData's does not: it writes only the drafts, in memory. A value or id that cannot
    /// encode, a type with no schema, or a closed or failing container is a programmer error and traps.
    public func insert<T: Codable & Identifiable & SendableMetatype>(_ value: T) where T.ID: Encodable {
        let id: Database.Row.ID
        let ours: Data
        do {
            id = try Database.Row.ID(id: value.id)
            ours = try JSONBEncoder().encode(value)
        } catch {
            preconditionFailure("A \(T.self) or its id cannot be stored: \(error)")
        }
        insert(ours: ours, id: id, as: T.self)
    }

    /// Keeps the deletion of the value of `type` with `id` as a draft, a ``Database/Row/tombstone``, to merge into the
    /// container on ``save()``, as ``insert(_:)`` keeps a value.
    ///
    ///     context.delete(Note.self, id: note.id)
    ///
    /// Deleting what the container does not have saves as nothing, as does deleting a value inserted here and never
    /// saved. It never throws, as ``insert(_:)`` does not, and traps as it does.
    public func delete<T: Codable & Identifiable & SendableMetatype>(_ type: T.Type, id: T.ID) where T.ID: Encodable {
        let key: Database.Row.ID
        do {
            key = try Database.Row.ID(id: id)
        } catch {
            preconditionFailure("The id of \(type) cannot be stored: \(error)")
        }
        insert(ours: Database.Row.tombstone, id: key, as: type)
    }

    /// The value of `type` with `id` as the app sees it through this context: its draft when it has one, otherwise
    /// the container's, or nil when there is none, it is deleted, or it does not decode.
    ///
    ///     let note: Note? = try context.fetch(Note.self, id: id)
    ///
    /// The container's row is read as ``insert(_:)`` reads it, from its last commit without waiting or writing, and
    /// settled as `type` in memory. A value with a draft reads only the draft, until the container's table changes.
    ///
    /// Once the container's table has changed, every draft of it whose container value moved since its `base`, such
    /// as by a download, is rebased first: the draft is merged with the container's value from `base`, as ``save()``
    /// will merge it, the draft winning each conflict; the merge becomes the draft, and the container's value its new
    /// `base`. So the app reads its own edits over
    /// the newest values, and a struct it read before still saves as the changes it made. A merge that fails, such as
    /// a deletion here of a value edited there, is stamped on the draft, which keeps its value; ``save()`` meets the
    /// same failure until the app inserts or deletes again, which settles it as the app chooses.
    ///
    /// A type with no schema, or an id that cannot encode, is a programmer error and traps.
    /// - Throws: A database error reading the container or writing the draft, or an error decoding a version being
    ///   merged.
    public func fetch<T: Codable & Identifiable & SendableMetatype>(_ type: T.Type, id: T.ID) throws -> T? where T.ID: Encodable {
        let key: Database.Row.ID
        do {
            key = try Database.Row.ID(id: id)
        } catch {
            preconditionFailure("The id of \(type) cannot be stored: \(error)")
        }
        return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> T? in
            // Registering on the drafts settles nothing: a type registers before its first draft is written, and the
            // drafts never run a transaction, whose rollback would forget it.
            let schema: Database.Schema = try drafts.schema(for: type)

            // Rebase every app draft of the table once the container's table has changed since the last rebase. The
            // count is read before the container, so a commit made while rebasing is met again on the next fetch.
            // A commit by another process moves no count here: its changes still merge on save.
            let count: Int = container.changeCounts.withLock { (counts: inout [String: Int]) -> Int in counts[schema.table] ?? 0 }
            if rebased.withLock({ (rebased: inout [String: Int]) -> Int? in rebased[schema.table] }) != count {
                for var draft: Database.Row in try drafts.fetch(in: schema.table) where draft.tag == nil && draft.ours != nil {
                    var stored: Database.Row? = try self.stored(id: draft.id, in: schema.table, drafts: &drafts)
                    if stored?.needsMerge == true { stored?.reconcile(as: type, using: schema) }
                    let current: Data? = stored?.value
                    guard current != draft.base else { continue }
                    // Merging a draft over a row is exactly what saving does; with no row, the container's value is
                    // gone, and an empty row stands for it.
                    do {
                        let under: Database.Row = stored ?? Database.Row(id: draft.id, schema: nil, modified: draft.modified)
                        // Nil is nothing to write: the draft changes nothing the container does not already hold.
                        let merged: Database.Row? = try under.merging(draft, using: schema)
                        draft.ours = (merged != nil ? merged?.value : current) ?? Database.Row.tombstone
                        draft.base = current
                        draft.failure = nil
                    } catch let failure as Database.Failure {
                        draft.failure = failure
                    }
                    try drafts.insert(draft, into: schema.table)
                }
                rebased.withLock { (rebased: inout [String: Int]) -> Void in rebased[schema.table] = count }
            }

            // The draft's value only, copied once out of SQLite. Decoding it in place would return a value from
            // inside the drafts' lock, which Swift cannot prove safe to send out of it.
            let drafted: Data?? = try drafts.withRow(id: key, in: schema.table) { (statement: OpaquePointer) -> Data? in
                guard let bytes: UnsafeRawPointer = sqlite3_column_blob(statement, 3) else { return nil }
                return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 3)))
            }
            if let drafted {
                guard let ours: Data = drafted, ours != Database.Row.tombstone else { return nil }
                return try? JSONBDecoder().decode(type, from: ours)
            }
            // No draft: the container's value, settled in memory, never written.
            var stored: Database.Row? = try self.stored(id: key, in: schema.table, drafts: &drafts)
            return stored?.reconcile(as: type, using: schema)
        }
    }

    /// Keeps `ours`, a value of `type` or a ``Database/Row/tombstone``, as the draft for `id`: the one write behind
    /// ``insert(_:)`` and ``delete(_:id:)``. The first touch of `id` keeps the container's value as `base`.
    private func insert<T: Codable & SendableMetatype>(ours: Data, id: Database.Row.ID, as type: T.Type) {
        drafts.connection.withLock { (drafts: inout Database.Connection) -> Void in
            do {
                // As in `fetch(_:id:)`.
                let schema: Database.Schema = try drafts.schema(for: type)
                let now: Date = Date()
                // A draft already kept: only its value changes, in one statement.
                if try drafts.update(ours: ours, modified: now, id: id, in: schema.table) { return }
                // The first touch, or the app's answer to a failed save: made from the value it now sees, so it is
                // the app's choice that saves, as deleting again over a conflict must. The container's bytes, not a
                // decoded copy, so fields the type lacks are kept; settled in memory only when a merge waits there,
                // as a registered type's rows never do.
                var stored: Database.Row? = try self.stored(id: id, in: schema.table, drafts: &drafts)
                if stored?.needsMerge == true { stored?.reconcile(as: type, using: schema) }
                let draft: Database.Row = Database.Row(id: id, schema: schema.id, modified: now, ours: ours, base: stored?.value)
                try drafts.insert(draft, into: schema.table)
            } catch {
                // The drafts live in memory, and the container is read without a lock to wait on: only a closed or
                // failing database, or running out of memory, fails them.
                preconditionFailure("A context could not keep a draft: \(error)")
            }
        }
    }

    /// The container's row with `id` in `table`, as its last commit left it, or nil when there is none, read on
    /// `drafts`, the context's connection, whose lock the caller holds.
    ///
    /// Read through the container's file, attached read-only to the drafts, so it never writes and never waits on
    /// the container's writer: a sync's transaction on another thread goes on while the app reads. A container in
    /// memory has no file to attach, so its row is read under its own lock instead, taken after the drafts', as
    /// saving takes them.
    private func stored(id: Database.Row.ID, in table: String, drafts: inout Database.Connection) throws -> Database.Row? {
        if attached { return try drafts.fetch(id: id, in: table, of: "container") }
        return try container.connection.withLock { (connection: inout Database.Connection) throws -> Database.Row? in
            try connection.fetch(id: id, in: table)
        }
    }

    // MARK: Receiving from a server

    /// Receives the server's version of the record with `id` in `type`'s table, as JSON, with the server's `tag`,
    /// such as an ETag or `CKRecord` system fields, sent back with the next upload. It is written to the drafts now,
    /// as JSONB converted without a type so no field is dropped, in `theirs`. On save it merges with any edit made
    /// here, now if its type is registered, otherwise once it is.
    ///
    ///     try context.insert(json: text, id: .string(recordName), tag: systemFields, type: "Person")
    ///
    /// `type` is a type's name as ``Database/tableName(for:)`` writes it, and `id` the value's id as JSON, the form
    /// rows keep: `.number("42")` for an `Int`, `.string(…)` for a `UUID`.
    /// - Throws: `DecodingError` when `json` is not JSON, or a ``DatabaseError`` for a table name that is empty,
    ///   holds a double quote, or begins with `sqlite_` or `_`.
    func insert(json: String, id: Database.Row.ID, tag: Data, type: String) throws {
        try validate(type)
        let draft: Database.Row = Database.Row(id: id, schema: nil, modified: Date(), theirs: try JSONBEncoder().encode(parsing: json), tag: tag)
        try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Void in try drafts.insert(draft, into: type) }
    }

    /// Receives the server's deletion of the record with `id` in `type`'s table, with the server's `tag`. On save a
    /// row with no edit here, or one deleted here too, is removed, and an edit made here merges against the deletion,
    /// which stamps ``Database/Failure/deletedOnServer`` so the app can restore it or let it go.
    /// - Throws: A ``DatabaseError`` for a table name that is empty, holds a double quote, or begins with `sqlite_` or `_`.
    func delete(id: Database.Row.ID, tag: Data, type: String) throws {
        try validate(type)
        let draft: Database.Row = Database.Row(id: id, schema: nil, modified: Date(), tag: tag)
        try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Void in try drafts.insert(draft, into: type) }
    }

    /// Receives the server's answer that it saved `row`, as ``fetchPending(type:limit:)`` returned it, under `tag`.
    /// The draft holds what was sent in `ours`, the one server draft that does. On save the row is in sync, unless the
    /// app changed it again while the upload ran: that change was made from what was sent, so it waits to upload
    /// with nothing to merge.
    /// - Throws: A ``DatabaseError`` for a table name that is empty, holds a double quote, or begins with `sqlite_` or `_`.
    func insert(uploaded row: Database.Row, tag: Data, type: String) throws {
        try validate(type)
        let draft: Database.Row = Database.Row(id: row.id, schema: nil, modified: Date(), ours: row.value ?? Database.Row.tombstone, tag: tag)
        try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Void in try drafts.insert(draft, into: type) }
    }

    /// Receives the server's refusal of the row with `id`, as `failure`, stamped on any change to it already waiting.
    /// On save the stored row is stamped, so it stops uploading until the app resolves it; a missing row is left alone.
    /// - Throws: A ``DatabaseError`` for a table name that is empty, holds a double quote, or begins with `sqlite_` or `_`.
    func insert(failure: Database.Failure, id: Database.Row.ID, type: String) throws {
        try validate(type)
        try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Void in
            var draft: Database.Row = try drafts.fetch(id: id, in: type) ?? Database.Row(id: id, schema: nil, modified: Date())
            draft.failure = failure
            try drafts.insert(draft, into: type)
        }
    }

    /// Receives `token`, the server's bookmark in its feed of changes for `zone`, or its loss when nil, as when
    /// CloudKit answers `changeTokenExpired`. On save it is kept in the same transaction as the changes it ends; nil
    /// `zone` is a feed of the whole database, the same as `""`.
    func insert(token: Data?, zone: String? = nil) {
        // `.some`, so a nil token is kept as a forgetting rather than removing the key.
        tokens.withLock { (tokens: inout [String: Data?]) -> Void in tokens[zone ?? ""] = .some(token) }
    }
}
