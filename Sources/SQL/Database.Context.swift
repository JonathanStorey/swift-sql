extension Database {
    /// A scratchpad of uncommitted changes to a database, as SwiftData's `ModelContext` is to its container.
    ///
    ///     let context: Database.Context = try Database.Context(database)
    ///
    /// A context starts empty. Its drafts live in a private in-memory database with the same tables as `database`,
    /// so they cost nothing on disk and vanish with the context; committing merges them into `database` in one
    /// transaction. Schemas are kept by `database`, so every context shares them, whichever learns a type first.
    ///
    /// Each context has its own connection: editing in one never waits on another, or on a commit.
    public final class Context: Sendable {
        /// The database the context commits to. Held strongly: drafts are useless without it.
        public let database: Database
        /// The drafts: a private in-memory database whose schemas come from `database`.
        let drafts: Database

        /// An empty context for `database`.
        public init(_ database: Database) throws {
            self.database = database
            self.drafts = try Database(inMemoryFor: database)
        }
    }
}
