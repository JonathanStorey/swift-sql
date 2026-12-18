import Foundation
import Synchronization
import Versioning

extension Database {
    /// A scratchpad of uncommitted changes to a database, as SwiftData's `ModelContext` is to its container.
    ///
    ///     let context: Database.Context = database.mainContext
    ///
    /// A context starts empty. Its drafts live in a private in-memory database with the same tables as its
    /// container, so they cost nothing on disk and vanish with the context; saving will merge them into the
    /// container in one transaction, built from the same operations as any other. Every draft is stamped with the id of its type's schema, as
    /// its connection registered it. Schemas themselves are never stored: a commit checks a merged value by decoding it.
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
