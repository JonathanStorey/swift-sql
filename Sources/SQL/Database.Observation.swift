#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
package import Foundation
import Observation
import Synchronization
package import Versioning

// What a read depends on, and telling its reader when that changes, through Observation, which ships with Swift on
// every platform: a view's body, `withObservationTracking`, or `Observations` hears it alike.

/// One key's readers, for ``Signals``. Not nested in it, since a key path in a generic type is built on every use.
private final class Signal: Observable, Sendable {
    let registrar: ObservationRegistrar = ObservationRegistrar()
    /// What readers observe, never read for its value: whoever notifies keeps a count of its own.
    var change: Void { () }
}

/// Tells whoever read something, such as a view's body, when it changes, by the key each reads it under.
///
/// Observation needs an `Observable` object to track, and a key path on it. Each key has an object of its own,
/// kept here and never handed out, so ``Database`` and ``Database/Context`` need not claim that all of their
/// properties are observed, and the key path is a constant: one with the key as a subscript's argument takes
/// microseconds to build.
final class Signals<Key: Hashable & Sendable>: Sendable {
    private let signals: Mutex<[Key: Signal]> = Mutex([:])

    /// Makes whoever is reading depend on `key`.
    func observe(_ key: Key) {
        let signal: Signal = signals.withLock { (signals: inout [Key: Signal]) -> Signal in
            if let signal: Signal = signals[key] { return signal }
            let signal: Signal = Signal()
            signals[key] = signal
            return signal
        }
        signal.registrar.access(signal, keyPath: \.change)
    }

    /// Tells whoever read each of `keys` that it changed. Called with no lock held that a reader takes, so an observer
    /// that reads at once does not wait on itself.
    func notify(_ keys: some Collection<Key>) {
        guard !keys.isEmpty else { return }
        // A key nobody ever read has no signal, and no reader to tell.
        let read: [Signal] = signals.withLock { (signals: inout [Key: Signal]) -> [Signal] in
            keys.compactMap { (key: Key) -> Signal? in signals[key] }
        }
        for signal: Signal in read { signal.registrar.withMutation(of: signal, keyPath: \.change) {} }
    }
}

extension Database.Context {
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

    /// Whether the context holds drafts that ``save()`` would write, as `ModelContext.hasChanges`, observed, so a Save
    /// button reading it enables with the first draft and disables after a save or rollback.
    public var hasChanges: Bool {
        observe(.drafts)
        return drafts.connection.withLock { (drafts: inout Database.Connection) -> Bool in !drafts.changed.isEmpty }
    }

    /// Makes whoever is reading depend on `dependency`, and on the commits that move it.
    package func observe(_ dependency: Dependency) {
        changes.observe(dependency)
        switch dependency {
        case .table(let table):
            container.commits.observe(table)
        case .row(let table, _):
            changes.observe(.table(table))
            container.commits.observe(table)
        case .drafts:
            break
        }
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

    /// How many drafts' changes the context has told of, which moves with every one, so a reader that read
    /// several things in turn can tell whether any changed along the way.
    func edits() -> Int {
        drafts.connection.withLock { (drafts: inout Database.Connection) -> Int in drafts.edits }
    }
}

extension Database.Connection {
    /// Moves the version of each of `dependencies`, under the drafts' lock, before ``Database/Context/changes``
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
        commits.notify(tables)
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
