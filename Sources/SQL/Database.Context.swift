import Synchronization

extension Database {
    /// A scratchpad of uncommitted changes to a database, as SwiftData's `ModelContext` is to its container.
    ///
    ///     let context: Database.Context = database.mainContext
    ///
    /// A context starts empty. Its drafts live in a private in-memory database with the same tables as `database`,
    /// so they cost nothing on disk and vanish with the context; committing merges them into `database` in one
    /// transaction. Schemas are kept by `database`, so every context shares them, whichever learns a type first.
    ///
    /// A context is a value: copies share the same drafts. Each context has its own connection, so editing in one
    /// never waits on another, or on a commit.
    public struct Context: Sendable {
        /// The database the context commits to, held strongly: drafts are useless without it.
        public let database: Database
        /// The drafts: a private in-memory database whose schemas come from `database`.
        let drafts: Database

        /// A new, empty context for `database`, separate from its ``Database/mainContext``.
        public init(_ database: Database) throws {
            self.database = database
            self.drafts = try Database(inMemoryFor: database)
        }

        fileprivate init(database: Database, drafts: Database) {
            self.database = database
            self.drafts = drafts
        }
    }

    /// The database's own context, created with it: the same drafts on every access.
    ///
    /// Use it for the app's editing; create a separate `Context(database)` for work that must not mix with it.
    public var mainContext: Context {
        // Always set for a database the app opened; only a context's own drafts database has none.
        Context(database: self, drafts: mainDrafts.withLock { $0! })
    }
}
