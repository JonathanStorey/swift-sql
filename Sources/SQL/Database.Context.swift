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
    /// container in one transaction. Schemas are kept by the container, so every context shares them, whichever
    /// learns a type first.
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
        /// The drafts: a private in-memory database whose schemas come from `container`.
        let drafts: Database
        /// The first error of the database itself, such as a disk error, met by a call that does not throw.
        /// Committing throws it rather than write drafts that may be incomplete.
        let pending: Mutex<(any Error)?> = Mutex(nil)

        /// A new, empty context for `container`, separate from its ``Database/mainContext``.
        init(_ container: Database) throws {
            self.container = container
            self.owner = container
            self.drafts = try Database(inMemoryFor: container)
        }

        /// The main context of `container`, which `container` owns.
        init(mainOf container: Database) throws {
            self.container = container
            self.owner = nil
            self.drafts = try Database(inMemoryFor: container)
        }
    }

    /// The database's own context, created with it: the same context on every access.
    public var mainContext: Context {
        // Set when the database opens; only a context's drafts database has none, and it is never asked.
        main.withLock { $0! }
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
    /// It does not throw. A model that cannot be encoded, or a type whose schema cannot be inferred, is a programmer
    /// error and traps. Stored enums must be raw-value enums that conform to `CaseIterable`, so their schema lists
    /// every case; enums with associated values cannot be stored. An error of the database itself is kept, and thrown by the next commit.
    public func insert<T: Codable & Identifiable>(_ model: T) where T.ID: Codable {
        let table: String = Database.tableName(for: T.self)
        // Encoded before touching either database, so no lock is held while it runs.
        var row: Database.Row
        do {
            row = try Database.Row(model)
            row.schema = try container.schema(for: T.self).id
        } catch let error as DatabaseError {
            // Storing a new schema failed, which is the database's error, not the model's.
            pending.withLock { if $0 == nil { $0 = error } }
            return
        } catch {
            preconditionFailure("""
                \(T.self) cannot be stored: \(error)
                Stored enums must be raw-value enums that conform to CaseIterable, and dictionaries must be keyed by String.
                """)
        }
        do {
            let draft: Database.Row? = try drafts.row(id: row.id, in: table)
            if let draft, draft.failure == nil {
                row.base = draft.base
            } else {
                row.base = try container.row(id: row.id, in: table)?.value
            }
            try drafts.write(row, in: table)
        } catch {
            pending.withLock { if $0 == nil { $0 = error } }
        }
    }
}
