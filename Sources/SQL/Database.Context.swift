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
    /// container in one transaction. Each context infers the schema of each type it stores once, and stores it as a
    /// draft in the `JSONSchema` table like any other record; the drafts are the only place it is kept.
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
    /// Nothing reaches the disk until the context commits. The first time the context touches an id, the disk's
    /// value is checked out as the draft's `base`, the ancestor commit merges against. Inserting again keeps that
    /// base, unless the draft has a ``Database/Failure``: inserting is then how the app resolves it, so the failure
    /// clears and the base becomes the disk's value now, the version the resolution was made against.
    ///
    /// The draft is stamped with the id of its type's schema, found in the drafts' `JSONSchema` table by the type's
    /// name. The first time, the schema is inferred and stored there, a record like any other, which committing
    /// writes to disk. A schema's id is a hash of its content, so a schema record never changes and never conflicts.
    ///
    /// It does not throw. A model that cannot be encoded, or a type whose schema cannot be inferred, is a programmer
    /// error and traps. Stored enums must be raw-value enums that conform to `CaseIterable`, so their schema lists
    /// every case; enums with associated values cannot be stored. An error of the database itself is kept, and
    /// thrown by the next commit.
    public func insert<T: Codable & Identifiable>(_ model: T) where T.ID: Codable {
        // Encoded before touching either database, so no lock is held while it runs.
        var row: Database.Row
        do {
            row = try Database.Row(model)
        } catch {
            preconditionFailure("\(T.self) cannot be encoded: \(error)")
        }
        let table: String = Database.tableName(for: T.self)
        // One hold of the drafts' lock for the reads and the writes, so two calls for the same id cannot both see no
        // draft and check out different bases, and two calls for a new type cannot both store its schema. The
        // container is read inside the lock: locks are always taken drafts first, container second, never the reverse.
        do {
            try drafts.connection.withLock { connection in
                if let schema: JSONSchema.ID = try connection.fetch(JSONSchema.self, title: String(describing: T.self)) {
                    row.schema = schema
                } else {
                    // The type's first draft: inferred once, inside the lock, and stored with no base, as it is new
                    // or the disk holds the same bytes. Inference reads only the type, so it cannot fail later.
                    let schema: JSONSchema
                    do {
                        schema = try JSONSchema(for: T.self)
                    } catch {
                        preconditionFailure("""
                            \(T.self) cannot be stored: \(error)
                            Stored enums must be raw-value enums that conform to CaseIterable, and dictionaries must be keyed by String.
                            """)
                    }
                    let id: JSONSchema.ID = schema.id
                    row.schema = id
                    let record: Database.Row = Database.Row(
                        id: try JSONRepresentation(id), schema: nil, modified: row.modified,
                        value: try JSONBEncoder().encode(schema)
                    )
                    try connection.insert(record, into: "JSONSchema")
                }
                // The base is kept unless the draft has a failure; otherwise it is the container's value now.
                let draft: Database.Row? = try connection.fetch(id: row.id, in: table)
                if let draft, draft.failure == nil {
                    row.base = draft.base
                } else {
                    row.base = try container.fetch(id: row.id, in: table)?.value
                }
                try connection.insert(row, into: table)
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
    /// Deleting checks out a base, and finds or stores the type's schema, as inserting does, so a commit can tell
    /// whether the disk changed since. Inserting the same id afterward brings the model back. Like `insert(_:)`, it
    /// does not throw: a type whose schema cannot be inferred traps, and an error of the database itself is kept for
    /// the next commit.
    public func delete<T: Codable & Identifiable>(_ type: T.Type, id: T.ID) where T.ID: Codable {
        var tombstone: Database.Row
        do {
            tombstone = Database.Row(id: try JSONRepresentation(id), schema: nil, modified: Date(), value: nil)
        } catch {
            preconditionFailure("\(T.self).ID cannot be encoded: \(error)")
        }
        let table: String = Database.tableName(for: type)
        // The same reads and writes as insert(_:), which explains them; the two must stay in step.
        do {
            try drafts.connection.withLock { connection in
                if let schema: JSONSchema.ID = try connection.fetch(JSONSchema.self, title: String(describing: type)) {
                    tombstone.schema = schema
                } else {
                    let schema: JSONSchema
                    do {
                        schema = try JSONSchema(for: type)
                    } catch {
                        preconditionFailure("""
                            \(T.self) cannot be stored: \(error)
                            Stored enums must be raw-value enums that conform to CaseIterable, and dictionaries must be keyed by String.
                            """)
                    }
                    let schemaID: JSONSchema.ID = schema.id
                    tombstone.schema = schemaID
                    let record: Database.Row = Database.Row(
                        id: try JSONRepresentation(schemaID), schema: nil, modified: tombstone.modified,
                        value: try JSONBEncoder().encode(schema)
                    )
                    try connection.insert(record, into: "JSONSchema")
                }
                let draft: Database.Row? = try connection.fetch(id: tombstone.id, in: table)
                if let draft, draft.failure == nil {
                    tombstone.base = draft.base
                } else {
                    tombstone.base = try container.fetch(id: tombstone.id, in: table)?.value
                }
                try connection.insert(tombstone, into: table)
            }
        } catch {
            pending.withLock { if $0 == nil { $0 = error } }
        }
    }
}
