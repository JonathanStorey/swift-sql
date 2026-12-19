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
    ///
    /// A context will keep the app's edits as drafts on its own connection, read the container's last commit under
    /// them, and merge them into the container when it saves. Its app drafts are being rebuilt on that design.
    ///
    /// A sync adapter receives the server's changes through a context of its own. Each download, deletion, upload
    /// confirmation and refusal is written to the context's drafts as it arrives, and the change token is kept beside
    /// them, until ``save()`` merges them all into the container in one transaction.
    ///
    ///     let context: Database.Context = Database.Context(database)
    ///     for record in page { try context.insert(json: record.json, id: record.id, tag: record.tag, type: record.type) }
    ///     context.insert(token: page.token)
    ///     try context.save()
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
        /// private database in memory, written the moment they arrive and read by ``Database/save(_:)``.
        ///
        /// A server's change holds its version in `theirs`, nil for a deletion, with its `tag`, and any refusal in
        /// `failure`. An upload's confirmation holds what was sent in `ours` instead, with the new `tag`. `base` stays
        /// nil. A later change to a record replaces the earlier one, and a refusal is stamped on whatever waits.
        let drafts: Database
        /// The change tokens waiting for ``save()``, keyed by zone, `""` for none; a nil token forgets that zone's.
        let tokens: Mutex<[String: Data?]> = Mutex([:])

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
        private init(_ container: Database, owner: Database?) {
            self.container = container
            self.owner = owner
            do {
                drafts = try Database()
            } catch {
                // A database in memory fails to open only when memory runs out.
                preconditionFailure("A context could not open its drafts: \(error)")
            }
            // Drafts live only as long as the context, so they need no journal to roll back to: each write is one
            // statement, and a save or rollback clears them whole.
            drafts.connection.withLock { (drafts: inout Connection) -> Void in
                _ = sqlite3_exec(drafts.handle, "PRAGMA journal_mode=OFF", nil, nil, nil)
            }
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
    /// The save is all or nothing: if any draft fails, nothing is written, the error is thrown, and every draft still
    /// waits, so the caller can retry or drop the context.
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
