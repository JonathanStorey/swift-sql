import Foundation
import Synchronization
import Versioning

extension Database {
    /// A scratchpad of uncommitted changes to a database, as SwiftData's `ModelContext` is to its container.
    ///
    ///     let context: Database.Context = database.mainContext
    ///
    /// A context starts empty. Its drafts live in a private in-memory database with the same tables as its
    /// container, so they cost nothing on disk and vanish with the context; saving merges them into the
    /// container in one transaction. Every draft is stamped with the id of its type's schema, from
    /// ``Database/schemas``. Schemas themselves are never stored: a commit checks a merged value by decoding it.
    ///
    /// Each context has its own connection, so editing in one never waits on another, or on a commit. Its state
    /// lives behind locks, so it is `Sendable` and runs on whatever thread calls it.
    public final class Context: Sendable {
        /// The database the context commits to.
        ///
        /// Unowned: a database owns its main context, so a strong reference back would be a cycle. A context made
        /// with `init(_:)` keeps its container alive through `owner` instead.
        unowned let container: Database
        /// The container, held strongly, for a context made with `init(_:)`; nil for the main context.
        private let owner: Database?
        /// The drafts: a private in-memory database with a table for each type stored here.
        let drafts: Database
        /// The first error of the database itself, such as a disk error, met by a call that does not throw.
        /// Committing throws it rather than write drafts that may be incomplete.
        let pending: Mutex<(any Error)?> = Mutex(nil)

        /// A new, empty context for `container`, separate from its ``Database/mainContext``.
        init(_ container: Database) throws {
            self.container = container
            self.owner = container
            self.drafts = try Database()
        }

        /// The main context of `container`, which `container` owns.
        init(mainOf container: Database) throws {
            self.container = container
            self.owner = nil
            self.drafts = try Database()
        }
    }

    /// The database's own context: the same context on every access.
    public var mainContext: Context {
        main.withLock { main in
            if let main { return main }
            // Created on first use, so a context's drafts database, which is never asked, makes none of its own.
            do {
                let context: Context = try Context(mainOf: self)
                main = context
                return context
            } catch {
                // Opening an empty database in memory fails only when memory runs out.
                preconditionFailure("The main context's drafts could not be opened: \(error)")
            }
        }
    }
}

extension Database.Context {
    /// Inserts `model` into the context, or replaces the draft with the same id: an upsert, as SwiftData's
    /// `ModelContext.insert(_:)` is for a model with a unique attribute.
    ///
    ///     context.insert(person)
    ///
    /// Nothing reaches the disk until the context commits. The draft's `ours` is the model. The first time the context
    /// touches an id, the disk's value is checked out as the draft's `theirs`, the ancestor commit merges against.
    /// Inserting again keeps that version, unless the draft has a ``Database/Failure``: inserting is then how the app
    /// resolves it, so the failure clears and the disk's value now is checked out instead, the version the resolution
    /// was made against. The draft is stamped with the id of its type's schema from ``Database/schemas``.
    ///
    /// It does not throw. A model that cannot be encoded, or a type whose schema cannot be inferred, is a programmer
    /// error and traps. Stored enums must be raw-value enums that conform to `CaseIterable`, so their schema lists
    /// every case; enums with associated values cannot be stored. An error of the database itself is kept, and
    /// thrown by the next commit.
    public func insert<T: Codable & Identifiable & SendableMetatype>(_ model: T) where T.ID: Codable {
        // Encoded, and the schema found, before touching either database, so no lock is held while they run.
        var row: Database.Row
        let table: String
        do {
            let schema: (id: JSONSchema.ID, table: String, schema: JSONSchema, type: any (Codable & SendableMetatype).Type, merge: DefaultMerge<JSONRepresentation>) = try Database.schemas[type: T.self]
            table = schema.table
            row = try Database.Row(model)
            row.schema = schema.id
        } catch {
            preconditionFailure("""
                \(T.self) cannot be stored: \(error)
                Stored enums must be raw-value enums that conform to CaseIterable, and dictionaries must be keyed by String.
                """)
        }
        // One hold of the drafts' lock for the read and the write, so two calls for the same id cannot both see no
        // draft and check out different versions. The checked-out version is kept unless the draft has a failure;
        // otherwise it is the container's value now. The container is read inside the lock: locks are always taken drafts first,
        // container second, never the reverse.
        do {
            try drafts.connection.withLock { connection in
                let draft: Database.Row? = try connection.fetch(id: row.id, in: table)
                if let draft, draft.failure == nil {
                    row.theirs = draft.theirs
                } else {
                    row.theirs = try container.fetch(id: row.id, in: table)?.value
                }
                try connection.insert(row, into: table)
            }
        } catch {
            pending.withLock { if $0 == nil { $0 = error } }
        }
    }

    /// Deletes the model of `type` with `id`, as SwiftData's `ModelContext.delete(_:)` does: the context keeps a
    /// tombstone, a draft whose `ours` is ``Database/Row/tombstone``, and the deletion reaches the disk when the
    /// context commits.
    ///
    ///     context.delete(Person.self, id: person.id)
    ///
    /// Deleting checks out the disk's value as inserting does, so a commit can tell whether the disk changed since, and stamps
    /// the tombstone with its type's schema. Inserting the same id afterward brings the model back. Like
    /// `insert(_:)`, it does not throw: a type whose schema cannot be inferred traps, and an error of the database
    /// itself is kept for the next commit.
    public func delete<T: Codable & Identifiable & SendableMetatype>(_ type: T.Type, id: T.ID) where T.ID: Codable {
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
        // The same read and write as insert(_:), which explains them; the two must stay in step.
        do {
            try drafts.connection.withLock { connection in
                let draft: Database.Row? = try connection.fetch(id: tombstone.id, in: table)
                if let draft, draft.failure == nil {
                    tombstone.theirs = draft.theirs
                } else {
                    tombstone.theirs = try container.fetch(id: tombstone.id, in: table)?.value
                }
                try connection.insert(tombstone, into: table)
            }
        } catch {
            pending.withLock { if $0 == nil { $0 = error } }
        }
    }

    /// Saves every draft to the container, all or nothing, as SwiftData's `ModelContext.save()` does, and empties the
    /// context.
    ///
    ///     try context.save()
    ///
    /// Saving is one ``Database/transaction(_:)`` on the container, built from the same operation as
    /// ``Database/Connection/insert(_:)`` and ``Database/Connection/delete(_:id:)``: each draft is merged over the
    /// stored row against the version it checked out. So it plays by the same rules as any transaction: a draft that
    /// cannot be saved, such as a delete of a model edited since, throws its ``Database/Failure``, and nothing is
    /// saved. That draft is stamped with the failure, as the context's own bookkeeping: inserting the model again
    /// resolves it, and saving again retries.
    ///
    /// A database error that an earlier `insert(_:)` or `delete(_:id:)` kept is thrown first, before anything is
    /// written, as the drafts may be incomplete; it is thrown once.
    ///
    /// The drafts' lock is held throughout, drafts first and the container second, the one order locks are ever
    /// taken in. So no draft can change between being read and being removed, and inserting waits for a save.
    /// - Throws: The kept error, a ``Database/Failure``, or a database error.
    public func save() throws {
        let kept: (any Error)? = pending.withLock { (pending: inout (any Error)?) -> (any Error)? in
            defer { pending = nil }
            return pending
        }
        if let kept { throw kept }

        try drafts.connection.withLock { (staged: inout Database.Connection) throws -> Void in
            // Read before taking the container's lock, so the transaction holds it no longer than the writes need.
            var saving: [(table: String, drafts: [Database.Row])] = []
            for table: String in try staged.tables() {
                let rows: [Database.Row] = try staged.fetch(in: table)
                if !rows.isEmpty { saving.append((table: table, drafts: rows)) }
            }
            guard !saving.isEmpty else { return }

            // The draft that could not be saved, to stamp once the transaction has rolled back.
            var failed: (table: String, draft: Database.Row, failure: Database.Failure)? = nil
            do {
                try container.transaction { (connection: inout Database.Connection) throws -> Void in
                    for (table, rows) in saving {
                        for draft: Database.Row in rows {
                            do {
                                try connection.merge(draft, over: try connection.fetch(id: draft.id, in: table), into: table)
                            } catch let failure as Database.Failure {
                                failed = (table: table, draft: draft, failure: failure)
                                throw failure
                            }
                        }
                    }
                }
            } catch {
                if let failed {
                    var stamped: Database.Row = failed.draft
                    stamped.failure = failed.failure
                    try staged.insert(stamped, into: failed.table)
                }
                throw error
            }

            // Committed: every draft is on disk, so none is needed any more.
            for (table, rows) in saving {
                for draft: Database.Row in rows { _ = try staged.remove(id: draft.id, from: table) }
            }
        }
    }
}
