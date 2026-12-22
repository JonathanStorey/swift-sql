#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
package import Foundation
public import Observation
import Synchronization
package import Versioning

// What a read depends on, and telling its reader when that changes, through Observation, which ships with Swift on
// every platform: a view's body, `withObservationTracking`, or `Observations` hears it alike.

extension Database: Observable {
    /// The key path each table's commits are observed through, never read for its value: ``changeCounts`` keeps it.
    subscript(committed table: String) -> Int { 0 }

    /// Makes whoever is reading depend on the commits to `table`.
    func observeCommits(to table: String) {
        registrar.access(self, keyPath: commitPaths.withLock { (paths: inout [String: any KeyPath<Database, Int> & Sendable]) -> any KeyPath<Database, Int> & Sendable in
            if let path: any KeyPath<Database, Int> & Sendable = paths[table] { return path }
            // A key path with a subscript's argument is built afresh each time, which costs microseconds: kept.
            let path: any KeyPath<Database, Int> & Sendable = \.[committed: table]
            paths[table] = path
            return path
        })
    }

    /// Tells whoever read each of `tables` that a transaction committed to it. Called after the connection's lock is
    /// released, so an observer that reads the database at once does not wait on itself.
    func notifyCommits(to tables: Set<String>) {
        guard !tables.isEmpty else { return }
        // A table nobody ever read has no key path kept, and no reader to tell.
        let paths: [any KeyPath<Database, Int> & Sendable] = commitPaths.withLock { (paths: inout [String: any KeyPath<Database, Int> & Sendable]) -> [any KeyPath<Database, Int> & Sendable] in
            tables.compactMap { (table: String) -> (any KeyPath<Database, Int> & Sendable)? in paths[table] }
        }
        for path: any KeyPath<Database, Int> & Sendable in paths {
            registrar.withMutation(of: self, keyPath: path) {}
        }
    }
}

extension Database.Context: Observable {
    /// What a read through a context depends on, which a view observes and keeps the version of, so it reads again
    /// only what moved.
    package enum Dependency: Hashable, Sendable {
        /// Which values a table holds, and every value a list's predicate or sort read: a draft that adds or removes
        /// a value, or changes a key some list fetch here read, a rollback of the table's drafts, or a commit to it.
        case table(String)
        /// One value, by its table and id: any draft of it here, and anything `table` covers, which may replace it.
        case row(String, id: JSONRepresentation)
        /// Whether the context holds anything unsaved: see ``hasChanges``.
        case drafts
    }

    /// The key path each dependency is observed through, never read for its value: the drafts' `versions` keep it.
    subscript(changes dependency: Dependency) -> Int { 0 }

    /// Whether the context holds drafts that ``save()`` would write, as `ModelContext.hasChanges`, observed, so a Save
    /// button reading it enables with the first draft and disables after a save or rollback.
    public var hasChanges: Bool {
        observe(.drafts)
        return drafts.connection.withLock { (drafts: inout Database.Connection) -> Bool in !drafts.changed.isEmpty }
    }

    /// Makes whoever is reading depend on `dependency`, and on the commits that move it.
    package func observe(_ dependency: Dependency) {
        switch dependency {
        case .table(let table):
            registrar.access(self, keyPath: path(of: dependency))
            container.observeCommits(to: table)
        case .row(let table, _):
            // Both key paths under one lock, as a single fetch reads them on every call.
            let (row, all): (any KeyPath<Database.Context, Int> & Sendable, any KeyPath<Database.Context, Int> & Sendable) = paths.withLock { (paths: inout [Dependency: any KeyPath<Database.Context, Int> & Sendable]) in
                (Self.path(of: dependency, in: &paths), Self.path(of: .table(table), in: &paths))
            }
            registrar.access(self, keyPath: row)
            registrar.access(self, keyPath: all)
            container.observeCommits(to: table)
        case .drafts:
            registrar.access(self, keyPath: path(of: dependency))
        }
    }

    /// The key path `dependency` is observed through. One with a subscript's argument is built afresh each time,
    /// which costs microseconds, so each is kept: a key path is equal to another built from the same argument, so
    /// one built afresh to tell readers reaches them.
    private func path(of dependency: Dependency) -> any KeyPath<Database.Context, Int> & Sendable {
        paths.withLock { (paths: inout [Dependency: any KeyPath<Database.Context, Int> & Sendable]) -> any KeyPath<Database.Context, Int> & Sendable in
            Self.path(of: dependency, in: &paths)
        }
    }

    private static func path(of dependency: Dependency, in paths: inout [Dependency: any KeyPath<Database.Context, Int> & Sendable]) -> any KeyPath<Database.Context, Int> & Sendable {
        if let path: any KeyPath<Database.Context, Int> & Sendable = paths[dependency] { return path }
        let path: any KeyPath<Database.Context, Int> & Sendable = \.[changes: dependency]
        paths[dependency] = path
        return path
    }

    /// How many times each of `dependencies` has changed, in order, which a reader keeps beside what it read: a
    /// count that moved means read again.
    package func versions(of dependencies: [Dependency]) -> [Int] {
        let own: [Int] = drafts.connection.withLock { (drafts: inout Database.Connection) -> [Int] in
            dependencies.map { (dependency: Dependency) -> Int in
                guard case .row(let table, _) = dependency else { return drafts.versions[dependency, default: 0] }
                return drafts.versions[dependency, default: 0] + drafts.versions[.table(table), default: 0]
            }
        }
        let commits: [Int] = container.changeCounts.withLock { (counts: inout [String: Int]) -> [Int] in
            dependencies.map { (dependency: Dependency) -> Int in
                switch dependency {
                case .table(let table), .row(let table, _): counts[table, default: 0]
                case .drafts: 0
                }
            }
        }
        return zip(own, commits).map { (pair: (own: Int, commits: Int)) -> Int in pair.own + pair.commits }
    }

    /// Tells whoever read each of `dependencies`, whose versions the caller moved under the drafts' lock, that it
    /// changed. Called after that lock is released, so an observer that reads the context at once does not wait on
    /// itself.
    func notify(_ dependencies: [Dependency]) {
        guard !dependencies.isEmpty else { return }
        // A dependency nobody ever observed has no key path kept, and no reader to tell.
        let kept: [any KeyPath<Database.Context, Int> & Sendable] = paths.withLock { (paths: inout [Dependency: any KeyPath<Database.Context, Int> & Sendable]) -> [any KeyPath<Database.Context, Int> & Sendable] in
            dependencies.compactMap { (dependency: Dependency) -> (any KeyPath<Database.Context, Int> & Sendable)? in paths[dependency] }
        }
        for path: any KeyPath<Database.Context, Int> & Sendable in kept {
            registrar.withMutation(of: self, keyPath: path) {}
        }
    }

    /// How many drafts' changes the context has told of, which moves with every one, so a reader that read
    /// several things in turn can tell whether any changed along the way.
    func edits() -> Int {
        drafts.connection.withLock { (drafts: inout Database.Connection) -> Int in drafts.edits }
    }
}

extension Database.Connection {
    /// Moves the version of each of `dependencies`, under the drafts' lock, before ``Database/Context/notify(_:)``
    /// tells their readers.
    mutating func move(_ dependencies: [Database.Context.Dependency]) {
        for dependency: Database.Context.Dependency in dependencies { versions[dependency, default: 0] += 1 }
        edits += 1
    }

    /// Keeps `keys`, the top-level keys a list fetch of `table` read, or nil for one that read the whole value, so a
    /// later edit that changes one tells the table's lists.
    mutating func watch(_ keys: Set<String>?, in table: String) {
        guard let keys else { return watched[table] = .some(nil) }
        switch watched[table] {
        case .none: watched[table] = keys
        case .some(.none): break
        case .some(.some(let kept)): if !kept.isSuperset(of: keys) { watched[table] = kept.union(keys) }
        }
    }

    /// Whether replacing `old` with `new`, the values a row of `table` shows before and after a draft, nil for none,
    /// changes what a list fetch of the table returns: a value added or removed, or a change to a key one read. A
    /// table no list read has none.
    mutating func changesLists(of table: String, from old: Data?, to new: Data?) throws -> Bool {
        guard let watched: Set<String>? = watched[table] else { return false }
        guard let old, let new else { return (old == nil) != (new == nil) }
        guard old != new else { return false }
        // A list that read the whole value, or a key SQLite's paths cannot quote, changes with any change.
        guard let keys: Set<String> = watched else { return true }
        var terms: [String] = []
        for key: String in keys.sorted() {
            guard let location: String = JSONRepresentation.Path([.key(key)]).sqlLiteral else { return true }
            terms.append("(?1 -> \(location)) IS NOT (?2 -> \(location))")
        }
        guard !terms.isEmpty else { return false }
        let statement: OpaquePointer = try statement("SELECT " + terms.joined(separator: " OR "))
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        _ = Self.bind(old, to: statement, at: 1)
        _ = Self.bind(new, to: statement, at: 2)
        guard sqlite3_step(statement) == SQLITE_ROW else { return true }
        return sqlite3_column_int(statement, 0) != 0
    }
}

extension Database.Context {
    /// What a list of `type` that `predicate` selects depends on as a list: its table, and each table the predicate
    /// reads through a relationship.
    /// - Throws: A ``DatabaseError`` when SQLite cannot run `predicate`, as ``fetch(_:where:sortedBy:limit:)`` throws.
    func dependencies<T: Codable & Identifiable & SendableMetatype>(of type: T.Type, where predicate: Predicate<T>?) throws -> [Dependency] {
        let related: [any Relationship.Model.Type] = try predicate.map { (predicate: Predicate<T>) throws -> [any Relationship.Model.Type] in
            try PredicateSQL(predicate, on: Database.Connection.document).related
        } ?? []
        return [.table(Database.tableName(for: type))] + related.map { (type: any Relationship.Model.Type) -> Dependency in .table(Database.tableName(for: type)) }
    }
}

extension Database {
    /// Tells whoever read any table that another connection may have written it, when one committed to the file
    /// since the last call, such as an app extension or a widget: what an app calls as it becomes active. The first
    /// call only notes where the file stands.
    package func noticeOtherConnectionsCommits() {
        let tables: Set<String> = connection.withLock { (connection: inout Connection) -> Set<String> in
            guard let version: Int64 = try? connection.dataVersion(of: "main") else { return [] }
            let previous: Int64? = otherCommits.withLock { (seen: inout Int64?) -> Int64? in
                defer { seen = version }
                return seen
            }
            guard let previous, previous != version, let tables: [String] = try? connection.tables() else { return [] }
            changeCounts.withLock { (counts: inout [String: Int]) -> Void in
                for table: String in tables { counts[table, default: 0] += 1 }
            }
            return Set(tables)
        }
        if !tables.isEmpty { notifyCommits(to: tables) }
    }
}

extension Database.Context {
    /// What a list fetch of `type` with `predicate` and `sort` runs, as text: its table, its condition and each
    /// constant it binds, and each sort's SQL, equal for two that read the same values in the same order, so a view
    /// that makes its query again on every update keeps what it read. Nil when SQLite cannot run it.
    package func key<T: Codable & Identifiable & SendableMetatype>(of type: T.Type, where predicate: Predicate<T>?, sortedBy sort: [SortDescriptor<T>]) -> [String]? {
        guard let condition: PredicateSQL? = try? predicate.map({ (predicate: Predicate<T>) throws -> PredicateSQL in try PredicateSQL(predicate, on: Database.Connection.document) }) else {
            return nil
        }
        var key: [String] = [Database.tableName(for: type), condition?.condition ?? ""]
        key += condition?.arguments.map { (argument: any Sendable) -> String in String(describing: argument) } ?? []
        for descriptor: SortDescriptor<T> in sort {
            guard let term: String = descriptor.sql(on: Database.Connection.document) else { return nil }
            key.append(term)
        }
        return key
    }
}
