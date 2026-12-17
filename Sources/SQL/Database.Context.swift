import Foundation
import Synchronization
import Versioning

extension Database {
    /// A scratchpad of uncommitted changes to a database, as SwiftData's `ModelContext` is to its container.
    ///
    ///     let context: Database.Context = database.mainContext
    ///
    /// A context starts empty. Its drafts live in a private in-memory database with the same tables as its
    /// container, so they cost nothing on disk and vanish with the context; committing merges them into the
    /// container in one transaction. Each context infers the schema of each type it stores once, and keeps it for its
    /// lifetime.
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
        /// The schema of each type stored here, with its table and id, found by the type alone.
        let schemas: Mutex<Schemas> = Mutex([:])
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
    /// The schema of each type a context stores, keyed by the type itself, with the table that holds it and the
    /// schema's id.
    ///
    /// The id is computed once, as `JSONSchema.id` writes and hashes the whole schema on every access, and every
    /// insert stamps a row with it. Schemas are inferred only from the app's own types, never registered from
    /// outside. Each is also stored in the drafts, and committing will store it on disk beside the rows it wrote.
    typealias Schemas = [ObjectIdentifier: (table: String, schema: JSONSchema, id: UUID)]

    /// The schema of `type`, inferred by `JSONSchema(for:)` the first time it is asked for, and kept.
    ///
    /// The first time, it is also stored in the drafts' `_schemas`, so the drafts database holds the schema of every
    /// row it holds, and saving needs nothing else. An error storing it is kept for the next commit, like any
    /// database error met by a call that does not throw.
    /// - Throws: `DecodingError` when the type has no schema.
    func schema<T: Decodable>(for type: T.Type) throws -> Schemas.Value {
        let key: ObjectIdentifier = ObjectIdentifier(type)
        if let recorded: Schemas.Value = schemas.withLock({ $0[key] }) { return recorded }
        // Inferred outside the lock, which guards only the dictionary. Two callers inferring the same type at once
        // record equal schemas, and storing one twice leaves it as it is.
        let schema: JSONSchema = try JSONSchema(for: type)
        let recorded: Schemas.Value = (table: Database.tableName(for: type), schema: schema, id: schema.id)
        schemas.withLock { $0[key] = recorded }
        do {
            try drafts.insert(schema, id: recorded.id, for: recorded.table)
        } catch {
            pending.withLock { if $0 == nil { $0 = error } }
        }
        return recorded
    }

    /// Inserts `model` into the context, or replaces the draft with the same id: an upsert, as SwiftData's
    /// `ModelContext.insert(_:)` is for a model with a unique attribute.
    ///
    ///     context.insert(person)
    ///
    /// Nothing reaches the disk until the context commits. The first time the context touches an id, the disk's
    /// value is checked out as the draft's `base`, the ancestor commit merges against. Inserting again keeps that
    /// base, unless the draft has a ``Database/Failure``: inserting is then how the app resolves it, so the failure
    /// clears and the base becomes the disk's value now, the version the resolution was made against.
    ///
    /// It does not throw. A model that cannot be encoded, or a type whose schema cannot be inferred, is a programmer
    /// error and traps. Stored enums must be raw-value enums that conform to `CaseIterable`, so their schema lists
    /// every case; enums with associated values cannot be stored. An error of the database itself is kept, and thrown by the next commit.
    public func insert<T: Codable & Identifiable>(_ model: T) where T.ID: Codable {
        // Encoded before touching either database, so no lock is held while it runs.
        var row: Database.Row
        let table: String
        do {
            let recorded: Schemas.Value = try schema(for: T.self)
            table = recorded.table
            row = try Database.Row(model)
            row.schema = recorded.id
        } catch {
            preconditionFailure("""
                \(T.self) cannot be stored: \(error)
                Stored enums must be raw-value enums that conform to CaseIterable, and dictionaries must be keyed by String.
                """)
        }
        // One hold of the drafts' lock for the read and the write, so two calls for the same id cannot both see no
        // draft and check out different bases. The base is kept unless the draft has a failure; otherwise it is the
        // container's value now. The container is read inside the lock: locks are always taken drafts first,
        // container second, never the reverse.
        do {
            try drafts.connection.withLock { connection in
                let draft: Database.Row? = try Database.fetch(id: row.id, in: table, using: &connection)
                if let draft, draft.failure == nil {
                    row.base = draft.base
                } else {
                    row.base = try container.fetch(id: row.id, in: table)?.value
                }
                try Database.insert(row, into: table, using: &connection)
            }
        } catch {
            pending.withLock { if $0 == nil { $0 = error } }
        }
    }

    /// Deletes the model of `type` with `id`, as SwiftData's `ModelContext.delete(_:)` does: the context keeps a
    /// tombstone, a draft whose value is nil, and the deletion reaches the disk when the context commits.
    ///
    ///     context.delete(Person.self, id: person.id)
    ///
    /// Deleting checks out a base as inserting does, so a commit can tell whether the disk changed since. Inserting
    /// the same id afterward brings the model back. Like `insert(_:)`, it does not throw: a type whose schema
    /// cannot be inferred traps, and an error of the database itself is kept for the next commit.
    public func delete<T: Codable & Identifiable>(_ type: T.Type, id: T.ID) where T.ID: Codable {
        var tombstone: Database.Row
        let table: String
        do {
            let recorded: Schemas.Value = try schema(for: type)
            table = recorded.table
            tombstone = Database.Row(id: try JSONRepresentation(id), schema: recorded.id, modified: Date(), value: nil)
        } catch {
            preconditionFailure("""
                \(T.self) cannot be stored: \(error)
                Stored enums must be raw-value enums that conform to CaseIterable, and dictionaries must be keyed by String.
                """)
        }
        // The same read and write as insert(_:), which explains them; the two must stay in step.
        do {
            try drafts.connection.withLock { connection in
                let draft: Database.Row? = try Database.fetch(id: tombstone.id, in: table, using: &connection)
                if let draft, draft.failure == nil {
                    tombstone.base = draft.base
                } else {
                    tombstone.base = try container.fetch(id: tombstone.id, in: table)?.value
                }
                try Database.insert(tombstone, into: table, using: &connection)
            }
        } catch {
            pending.withLock { if $0 == nil { $0 = error } }
        }
    }
}
