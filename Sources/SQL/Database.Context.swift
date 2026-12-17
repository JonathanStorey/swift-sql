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
    /// draft in the `JSONSchema` table like any other record.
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
        /// The table and schema id of each type stored here, found by the type alone.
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
    /// The table and schema id of each type a context has stored, keyed by the type itself.
    ///
    /// Kept so that inferring a schema, and hashing it for its id, happens once per type rather than on every insert.
    /// It is only a cache: the schema itself is a record like any other, a draft in the `JSONSchema` table that
    /// saving writes to disk. Schemas are inferred only from the app's own types, never registered from outside.
    typealias Schemas = [ObjectIdentifier: (table: String, schema: UUID)]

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
    /// The first time the context stores a type, it infers the type's schema and inserts it too, as a draft in the
    /// `JSONSchema` table keyed by the schema's id, unless the disk has it already. A schema's id is a hash of its
    /// content, so a schema record never changes and never conflicts.
    ///
    /// It does not throw. A model that cannot be encoded, or a type whose schema cannot be inferred, is a programmer
    /// error and traps. Stored enums must be raw-value enums that conform to `CaseIterable`, so their schema lists
    /// every case; enums with associated values cannot be stored. An error of the database itself is kept, and
    /// thrown by the next commit.
    public func insert<T: Codable & Identifiable>(_ model: T) where T.ID: Codable {
        // Encoded, and the schema found, before touching either database, so no lock is held while they run.
        var row: Database.Row
        let table: String
        // The type's schema as a record, the first time this context stores the type; nil after that.
        let schema: Database.Row?
        do {
            row = try Database.Row(model)
            if let recorded: Schemas.Value = schemas.withLock({ $0[ObjectIdentifier(T.self)] }) {
                table = recorded.table
                row.schema = recorded.schema
                schema = nil
            } else {
                // Inferred outside the lock, which guards only the dictionary. Two callers inferring the same type
                // at once write the same record, and writing it twice leaves it as it is.
                let inferred: JSONSchema = try JSONSchema(for: T.self)
                let schemaID: UUID = inferred.id
                table = Database.tableName(for: T.self)
                row.schema = schemaID
                schema = Database.Row(
                    id: try JSONRepresentation(schemaID), schema: nil, modified: row.modified,
                    value: try JSONBEncoder().encode(inferred)
                )
            }
        } catch {
            preconditionFailure("""
                \(T.self) cannot be stored: \(error)
                Stored enums must be raw-value enums that conform to CaseIterable, and dictionaries must be keyed by String.
                """)
        }
        // One hold of the drafts' lock for the reads and the writes, so two calls for the same id cannot both see no
        // draft and check out different bases. The container is read inside the lock: locks are always taken drafts
        // first, container second, never the reverse.
        do {
            try drafts.connection.withLock { connection in
                // A schema record has no base: it is new to the disk, or the disk has it already and no draft is
                // needed. Its id is its content, so a copy another context saved first holds the same value.
                if let schema, try container.fetch(id: schema.id, in: "JSONSchema") == nil {
                    try connection.insert(schema, into: "JSONSchema")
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
            // Recorded once its draft is written, so a failed write tries the schema again next time.
            if schema != nil, let schemaID: UUID = row.schema {
                schemas.withLock { $0[ObjectIdentifier(T.self)] = (table: table, schema: schemaID) }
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
    /// Deleting checks out a base as inserting does, so a commit can tell whether the disk changed since, and stores
    /// the type's schema the first time as inserting does. Inserting the same id afterward brings the model back.
    /// Like `insert(_:)`, it does not throw: a type whose schema cannot be inferred traps, and an error of the
    /// database itself is kept for the next commit.
    public func delete<T: Codable & Identifiable>(_ type: T.Type, id: T.ID) where T.ID: Codable {
        var tombstone: Database.Row
        let table: String
        // The type's schema as a record, the first time this context stores the type; nil after that.
        let schema: Database.Row?
        do {
            tombstone = Database.Row(id: try JSONRepresentation(id), schema: nil, modified: Date(), value: nil)
            if let recorded: Schemas.Value = schemas.withLock({ $0[ObjectIdentifier(T.self)] }) {
                table = recorded.table
                tombstone.schema = recorded.schema
                schema = nil
            } else {
                let inferred: JSONSchema = try JSONSchema(for: T.self)
                let schemaID: UUID = inferred.id
                table = Database.tableName(for: T.self)
                tombstone.schema = schemaID
                schema = Database.Row(
                    id: try JSONRepresentation(schemaID), schema: nil, modified: tombstone.modified,
                    value: try JSONBEncoder().encode(inferred)
                )
            }
        } catch {
            preconditionFailure("""
                \(T.self) cannot be stored: \(error)
                Stored enums must be raw-value enums that conform to CaseIterable, and dictionaries must be keyed by String.
                """)
        }
        // The same reads and writes as insert(_:), which explains them; the two must stay in step.
        do {
            try drafts.connection.withLock { connection in
                if let schema, try container.fetch(id: schema.id, in: "JSONSchema") == nil {
                    try connection.insert(schema, into: "JSONSchema")
                }
                let draft: Database.Row? = try connection.fetch(id: tombstone.id, in: table)
                if let draft, draft.failure == nil {
                    tombstone.base = draft.base
                } else {
                    tombstone.base = try container.fetch(id: tombstone.id, in: table)?.value
                }
                try connection.insert(tombstone, into: table)
            }
            if schema != nil, let schemaID: UUID = tombstone.schema {
                schemas.withLock { $0[ObjectIdentifier(T.self)] = (table: table, schema: schemaID) }
            }
        } catch {
            pending.withLock { if $0 == nil { $0 = error } }
        }
    }
}
