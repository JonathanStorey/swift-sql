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
    /// A sync adapter receives the server's changes through a context of its own: downloads, deletions, upload
    /// confirmations, refusals and the change token wait in the context until ``save()`` applies them, in the order
    /// they arrived, in one transaction.
    ///
    ///     let context: Database.Context = Database.Context(database)
    ///     for record in page { context.insert(json: record.json, id: record.id, tag: record.tag, type: record.type) }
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
        /// A change waiting for ``save()``: the step that applies it, run inside the save's transaction.
        typealias Change = @Sendable (inout Connection) throws -> Void

        /// The server's changes waiting for ``save()``, in the order they arrived.
        private let received: Mutex<[Change]> = Mutex([])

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

    /// Applies every change waiting in the context to its container in one transaction, then forgets them. Saving a
    /// context with nothing waiting does nothing.
    ///
    /// The save is all or nothing: if any change fails, such as a download that is not JSON, nothing is written, the
    /// error is thrown, and every change still waits, so the caller can retry or drop the context.
    public func save() throws {
        try received.withLock { (received: inout [Change]) throws -> Void in
            guard !received.isEmpty else { return }
            try container.transaction { (connection: inout Database.Connection) throws -> Void in
                for apply: Change in received { try apply(&connection) }
            }
            received.removeAll()
        }
    }

    // MARK: Receiving from a server

    /// Receives the server's version of the record with `id` in `type`'s table, as JSON, with the server's `tag`,
    /// such as an ETag or `CKRecord` system fields. On save it is stored by the rules of
    /// ``Database/Connection/insert(json:id:tag:type:)``.
    func insert(json: String, id: Database.Row.ID, tag: Data, type: String) {
        received.withLock { (received: inout [Change]) -> Void in
            received.append { (connection: inout Database.Connection) throws -> Void in try connection.insert(json: json, id: id, tag: tag, type: type) }
        }
    }

    /// Receives the server's deletion of the record with `id` in `type`'s table, with the server's `tag`. On save it
    /// is stored by the rules of ``Database/Connection/delete(id:tag:type:)``.
    func delete(id: Database.Row.ID, tag: Data, type: String) {
        received.withLock { (received: inout [Change]) -> Void in
            received.append { (connection: inout Database.Connection) throws -> Void in try connection.delete(id: id, tag: tag, type: type) }
        }
    }

    /// Receives the server's answer that it saved `row`, as uploaded, under `tag`. On save it is stored by the rules
    /// of ``Database/Connection/insert(uploaded:tag:type:)``.
    func insert(uploaded row: Database.Row, tag: Data, type: String) {
        received.withLock { (received: inout [Change]) -> Void in
            received.append { (connection: inout Database.Connection) throws -> Void in try connection.insert(uploaded: row, tag: tag, type: type) }
        }
    }

    /// Receives the server's refusal of the row with `id`, as `failure`. On save it is stamped by the rules of
    /// ``Database/Connection/insert(failure:id:type:)``.
    func insert(failure: Database.Failure, id: Database.Row.ID, type: String) {
        received.withLock { (received: inout [Change]) -> Void in
            received.append { (connection: inout Database.Connection) throws -> Void in try connection.insert(failure: failure, id: id, type: type) }
        }
    }

    /// Receives `token`, the server's bookmark in its feed of changes for `zone`, or its loss when nil. On save it
    /// is kept by ``Database/Connection/insert(token:zone:)``, in the same transaction as the changes it ends.
    func insert(token: Data?, zone: String? = nil) {
        received.withLock { (received: inout [Change]) -> Void in
            received.append { (connection: inout Database.Connection) throws -> Void in try connection.insert(token: token, zone: zone) }
        }
    }
}
