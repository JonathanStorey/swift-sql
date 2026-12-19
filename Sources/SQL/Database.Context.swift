import Foundation
import Synchronization
import Versioning

extension Database {
    /// A scratchpad of uncommitted changes to a database, as SwiftData's `ModelContext` is to its container.
    ///
    ///     let context: Database.Context = database.mainContext
    ///
    /// A context starts empty. Its drafts live in a private in-memory database with the same tables as its
    /// container, so they cost nothing on disk and vanish with the context. A draft row keeps two versions:
    /// - `ours`, the app's value, or ``Database/Row/tombstone`` for a deletion;
    /// - `base`, the container's value the draft is based on, read when the app first inserts or deletes that id
    ///   here, or nil when the container had none. Its `theirs` and `tag` stay nil: the server's state stays in
    ///   the container.
    ///
    /// Saving merges every draft into the container in one transaction, by the same merge as any other write, so an
    /// edit made here and a change that reached the container since, such as a download, both survive. Fetching a
    /// value with a draft does the same merge early: when the container moved under the draft, the draft is rebased
    /// onto it, so the app reads its own edits over the newest values. Every draft is stamped with the id of its
    /// type's schema; schemas themselves are never stored.
    ///
    /// Each context has its own connection, so editing in one never waits on another, or on a commit. Its state
    /// lives behind locks, so it is `Sendable` and runs on whatever thread calls it.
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
        /// The drafts: a private in-memory database with a table for each type stored here.
        let drafts: Database
        /// The first error reading the container while inserting or deleting, which cannot throw, as SwiftData's
        /// cannot: the next ``save()`` throws it.
        private let pending: Mutex<(any Error)?> = Mutex(nil)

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
                // Opening an empty database in memory fails only when memory runs out.
                preconditionFailure("A context's drafts could not be opened: \(error)")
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
            // Created on first use, so a context's drafts database, which is never asked, makes none of its own.
            let context: Context = Context(mainOf: self)
            main = context
            return context
        }
    }
}

extension Database.Context {
    /// Keeps `value` as a draft, to merge into the container on ``save()``, replacing any draft with its id.
    ///
    ///     context.insert(note)
    ///
    /// The first insert or delete of an id here reads the container's value for it, settled as the app's type in
    /// memory, and keeps it as the draft's `base`, so saving knows what the app changed. Later ones change only the
    /// draft's value, and clear any failure a save stamped on it.
    ///
    /// It never throws, as SwiftData's does not: it writes only the drafts, in memory. A disk error reading the
    /// container is kept for the next ``save()`` to throw, and the draft is kept with no `base`, so saving merges it
    /// two ways, the draft winning each conflict. A type with no schema, or a value or id that cannot encode, is a
    /// programmer error and traps.
    public func insert<T: Codable & Identifiable & SendableMetatype>(_ value: T) where T.ID: Encodable {
        let id: Database.Row.ID
        let ours: Data
        do {
            id = try Database.Row.ID(id: value.id)
            ours = try JSONBEncoder().encode(value)
        } catch {
            preconditionFailure("A \(T.self) or its id cannot be stored: \(error)")
        }
        drafts.connection.withLock { (drafts: inout Database.Connection) -> Void in
            do {
                // Registering on the drafts settles nothing: a type registers before its first draft is written, and
                // the drafts never run a transaction, whose rollback would forget it.
                let schema: Database.Schema = try drafts.schema(for: T.self)
                var draft: Database.Row
                if let kept: Database.Row = try drafts.fetch(id: id, in: schema.table) {
                    draft = kept
                } else {
                    // The first touch: the container's value, settled in memory, so a merge waiting there is made first
                    // and the draft starts from what the app would read. Its bytes, not a decoded copy, keep fields the
                    // type lacks. Nothing is written to the container.
                    var base: Data? = nil
                    do {
                        base = try container.transaction { (connection: inout Database.Connection) throws -> Data? in
                            let schema: Database.Schema = try connection.schema(for: T.self)
                            guard var stored: Database.Row = try connection.fetch(id: id, in: schema.table) else { return nil }
                            if stored.schema != schema.id || stored.failure != nil || stored.base != nil {
                                stored.reconcile(as: T.self, using: schema)
                            }
                            return stored.value
                        }
                    } catch {
                        pending.withLock { (pending: inout (any Error)?) -> Void in pending = pending ?? error }
                    }
                    draft = Database.Row(id: id, schema: schema.id, modified: Date(), base: base)
                }
                draft.schema = schema.id
                draft.modified = Date()
                draft.failure = nil
                draft.ours = ours
                try drafts.insert(draft, into: schema.table)
            } catch {
                // The drafts live in memory: only running out of it fails them.
                preconditionFailure("A context's drafts could not be written: \(error)")
            }
        }
    }

    /// Keeps the deletion of the value of `type` with `id` as a draft, a ``Database/Row/tombstone``, to merge into the
    /// container on ``save()``, as ``insert(_:)`` keeps a value.
    ///
    ///     context.delete(Note.self, id: note.id)
    ///
    /// Deleting what the container does not have saves as nothing, as does deleting a value inserted here and never
    /// saved. It never throws, as ``insert(_:)`` does not. An id that cannot encode, or a type with no schema, is a
    /// programmer error and traps.
    public func delete<T: Codable & Identifiable & SendableMetatype>(_ type: T.Type, id: T.ID) where T.ID: Encodable {
        let key: Database.Row.ID
        do {
            key = try Database.Row.ID(id: id)
        } catch {
            preconditionFailure("The id of \(type) cannot be stored: \(error)")
        }
        drafts.connection.withLock { (drafts: inout Database.Connection) -> Void in
            do {
                // As in `insert(_:)`.
                let schema: Database.Schema = try drafts.schema(for: type)
                var draft: Database.Row
                if let kept: Database.Row = try drafts.fetch(id: key, in: schema.table) {
                    draft = kept
                } else {
                    var base: Data? = nil
                    do {
                        base = try container.transaction { (connection: inout Database.Connection) throws -> Data? in
                            let schema: Database.Schema = try connection.schema(for: type)
                            guard var stored: Database.Row = try connection.fetch(id: key, in: schema.table) else { return nil }
                            if stored.schema != schema.id || stored.failure != nil || stored.base != nil {
                                stored.reconcile(as: type, using: schema)
                            }
                            return stored.value
                        }
                    } catch {
                        pending.withLock { (pending: inout (any Error)?) -> Void in pending = pending ?? error }
                    }
                    draft = Database.Row(id: key, schema: schema.id, modified: Date(), base: base)
                }
                draft.schema = schema.id
                draft.modified = Date()
                draft.failure = nil
                draft.ours = Database.Row.tombstone
                try drafts.insert(draft, into: schema.table)
            } catch {
                preconditionFailure("A context's drafts could not be written: \(error)")
            }
        }
    }

    /// The value of `type` with `id` as the app sees it through this context: its draft when it has one, otherwise
    /// the container's, or nil when there is none, it is deleted, or it does not decode.
    ///
    ///     let note: Note? = try context.fetch(Note.self, id: id)
    ///
    /// A draft whose container value moved since its `base`, such as by a download, is rebased first: the draft is
    /// merged with the container's value from `base`, as ``save()`` will merge it, the draft winning each conflict;
    /// the merge becomes the draft, and the container's value its new `base`. So the app reads its own edits over
    /// the newest values, and a struct it read before still saves as the changes it made. A merge that fails, such as
    /// a deletion here of a value edited there, is stamped on the draft, which keeps its value; ``save()`` meets the
    /// same failure until the app inserts or deletes again.
    ///
    /// The container's row is read as its typed fetch reads it, settled and written back when that changed it.
    ///
    /// A type with no schema, or an id that cannot encode, is a programmer error and traps.
    /// - Throws: A database error, such as an I/O error or a closed database.
    public func fetch<T: Codable & Identifiable & SendableMetatype>(_ type: T.Type, id: T.ID) throws -> T? where T.ID: Encodable {
        let key: Database.Row.ID
        do {
            key = try Database.Row.ID(id: id)
        } catch {
            preconditionFailure("The id of \(type) cannot be stored: \(error)")
        }
        return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> T? in
            // As in `insert(_:)`.
            let schema: Database.Schema = try drafts.schema(for: type)
            // The container's row, settled, as its bytes: a `transaction` returns only what it can send.
            let stored: Database.Row? = try container.transaction { (connection: inout Database.Connection) throws -> Database.Row? in
                let schema: Database.Schema = try connection.schema(for: type)
                guard let stored: Database.Row = try connection.fetch(id: key, in: schema.table) else { return nil }
                if stored.schema == schema.id && stored.failure == nil && stored.base == nil { return stored }
                return try connection.settle(stored, as: type, using: schema).row
            }
            guard var draft: Database.Row = try drafts.fetch(id: key, in: schema.table) else {
                guard let value: Data = stored?.value else { return nil }
                return try? JSONBDecoder().decode(type, from: value)
            }

            // Rebase the draft when the container moved under it. Merging a draft over a row is exactly what saving
            // does; with no row, the container's value is gone, and an empty row stands for it.
            let current: Data? = stored?.value
            if current != draft.base {
                do {
                    let under: Database.Row = stored ?? Database.Row(id: key, schema: nil, modified: draft.modified)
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
            guard let value: Data = draft.value else { return nil }
            return try? JSONBDecoder().decode(type, from: value)
        }
    }

    /// Merges every draft into the container in one transaction, then clears the drafts.
    ///
    ///     try context.save()
    ///
    /// Each draft is written over the container's row by the same merge as the typed ``Database/Connection/insert(_:)``,
    /// measured from the draft's `base`: a value changed only here fast-forwards, a value changed in both places merges
    /// from `base`, the draft winning each conflict, and a draft that changes nothing writes nothing. The container's
    /// server state, `theirs` and `tag`, is kept, so syncing uploads what was saved.
    ///
    /// It saves every draft or none. A draft whose merge fails, such as a deletion here of a value the container
    /// changed since, rolls the whole save back; that draft is stamped with the failure and every draft is kept, for
    /// the app to resolve by inserting or deleting again.
    /// A disk error that an insert or delete kept is thrown first, once, and the drafts are kept for the next save.
    /// - Throws: An error kept by an insert or delete, the ``Database/Failure`` of the draft that failed, or a
    ///   database error.
    public func save() throws {
        let kept: (any Error)? = pending.withLock { (pending: inout (any Error)?) -> (any Error)? in
            defer { pending = nil }
            return pending
        }
        if let kept { throw kept }
        try drafts.connection.withLock { (drafts: inout Database.Connection) -> Void in
            // Every draft, by type. Only a type registered here has drafts, as each registers before its first draft.
            var pending: [(schema: Database.Schema, rows: [Database.Row])] = []
            for schema: Database.Schema in drafts.schemas.values {
                let rows: [Database.Row] = try drafts.fetch(in: schema.table)
                if !rows.isEmpty { pending.append((schema: schema, rows: rows)) }
            }
            guard !pending.isEmpty else { return }

            // The draft whose merge failed, stamped once the container has rolled back.
            var failed: (table: String, id: Database.Row.ID, failure: Database.Failure)? = nil
            do {
                try container.transaction { (connection: inout Database.Connection) -> Void in
                    for (entry, rows) in pending {
                        let schema: Database.Schema = try connection.schema(for: entry.type)
                        for draft: Database.Row in rows {
                            do {
                                let stored: Database.Row? = try connection.fetch(id: draft.id, in: schema.table)
                                try connection.merge(draft, over: stored, into: schema.table, using: schema)
                            } catch let failure as Database.Failure {
                                failed = (table: schema.table, id: draft.id, failure: failure)
                                throw failure
                            }
                        }
                    }
                }
            } catch {
                if let failed, var draft: Database.Row = try drafts.fetch(id: failed.id, in: failed.table) {
                    draft.failure = failed.failure
                    try drafts.insert(draft, into: failed.table)
                }
                throw error
            }
            for (schema, rows) in pending {
                for draft: Database.Row in rows { _ = try drafts.remove(id: draft.id, from: schema.table) }
            }
        }
    }
}
