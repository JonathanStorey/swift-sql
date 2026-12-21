#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Synchronization

extension Database {
    /// What list fetches asked of the container's indexes in this launch, kept in memory only: `asked`, each index
    /// by name, `false` once one fetch asked for it and `true` once it is built, was already there, or will not be;
    /// `wanted`, the ones asked for twice that the next commit builds, with their table and columns.
    typealias IndexRequests = (asked: [String: Bool], wanted: [String: (table: String, columns: [String])])

    /// The most index names a launch remembers. A predicate that reads a dictionary by a captured key spells that key
    /// in its index's name, so names are bounded: past this many, a new name is neither remembered nor built, and no
    /// index gives way to another, as the names no longer say which ones this launch asked for.
    static let indexRequestLimit: Int = 1_024

    /// The most indexes list fetches build on one table. Each index costs every save that writes a row of the table
    /// about a tenth more, so a table keeps the ones its fetches ask for, and one no longer asked for gives way.
    static let indexesPerTable: Int = 6

    /// Asks for the index on `columns` of `table` that a list fetch of this shape reads through. The second time a
    /// fetch asks, the next commit builds it (``buildWantedIndexes(_:)``): so a search run
    /// once never costs every later save an index, a fetch never waits on a build, and the fetches an app repeats read
    /// through their index from the first one after that commit. The index stays in the file, so later launches start
    /// with it.
    ///
    ///     database.index(["(coalesce(ours, theirs) ->> '$.lastName') COLLATE SWIFT ASC", "id"], on: "Person")
    ///     // At the next commit: CREATE INDEX "Person((coalesce(ours, theirs) ->> '$.lastName') COLLATE SWIFT ASC, id)" ON "Person" (…)
    ///
    /// The index is named by its columns, so a fetch finds one an earlier launch built, and one whose columns start
    /// with these, which serves the same shape, as a page's index serves a lookup by its sort. A table keeps at most
    /// ``indexesPerTable`` such indexes: when it has that many, one that no fetch has asked for in this launch is
    /// dropped to make room, and with none, nothing is built. One sorted by a locale's collation, as
    /// `SortDescriptor(\.title)` is by default on Apple platforms, is rebuilt when a launch's locale differs from the
    /// one it was built under (``Database/collationVersion``).
    func index(_ columns: [String], on table: String) {
        guard !columns.isEmpty else { return }
        let name: String = "\(table)(\(columns.joined(separator: ", ")))"
        indexes.withLock { (requests: inout IndexRequests) -> Void in
            // The second ask only: the first only counts, and a built one needs nothing. A database that is only read
            // never commits, so what it waits for is bounded too.
            switch requests.asked[name] {
            case nil where requests.asked.count < Database.indexRequestLimit: requests.asked[name] = false
            case false? where requests.wanted.count < 64: requests.wanted[name] = (table: table, columns: columns)
            default: break
            }
        }
    }

    /// Builds the indexes fetches asked for twice, after a commit on `connection`, the writer, whose lock the caller
    /// holds: an index costs about as much as a page scan per thousand rows, 13–156 ms on 10,000, and a save already
    /// writes. An index changes no row, so no context's value moves. One that fails, such as on a read-only file, or
    /// while another process writes, is wanted again by the next commit; one on a table not written yet waits for
    /// the next fetch to ask again.
    func buildWantedIndexes(_ connection: inout Connection) {
        let wanted: [String: (table: String, columns: [String])] = indexes.withLock { (requests: inout IndexRequests) -> [String: (table: String, columns: [String])] in
            defer { requests.wanted.removeAll() }
            return requests.wanted
        }
        guard !wanted.isEmpty, let handle: OpaquePointer = connection.handle else { return }
        // Another process may hold the file's write lock. An index can wait for the next commit, so it is skipped
        // rather than waited for, and the save's timeout comes back after.
        guard sqlite3_busy_timeout(handle, 0) == SQLITE_OK else { return }
        defer { sqlite3_busy_timeout(handle, Self.busyTimeoutMilliseconds) }
        for (name, request): (String, (table: String, columns: [String])) in wanted {
            switch build(name, on: request.table, columns: request.columns, &connection, handle: handle) {
            case true?: indexes.withLock { (requests: inout IndexRequests) -> Void in requests.asked[name] = true }
            case false?: indexes.withLock { (requests: inout IndexRequests) -> Void in requests.wanted[name] = request }
            case nil: break
            }
        }
    }

    /// Creates the index `name` on `columns` of `table`, making room for it at the cap: `true` once it or one serving
    /// its shape exists, or at a cap no index can leave; `false` when it failed and may be tried again; `nil` when
    /// the table does not exist yet.
    private func build(_ name: String, on table: String, columns: [String], _ connection: inout Connection, handle: OpaquePointer) -> Bool? {
        // The table's own row and its indexes' names.
        let statement: OpaquePointer
        do { statement = try connection.statement("SELECT name FROM main.sqlite_schema WHERE tbl_name = ?1") }
        catch { return false }
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        guard sqlite3_bind_text(statement, 1, table, -1, Database.Connection.transient) == SQLITE_OK else { return false }
        var names: [String] = []
        var step: Int32 = sqlite3_step(statement)
        while step == SQLITE_ROW {
            names.append(String(cString: sqlite3_column_text(statement, 0)))
            step = sqlite3_step(statement)
        }
        guard step == SQLITE_DONE else { return false }
        guard names.contains(table) else { return nil }
        /// Whether the index named `built` serves the shape whose index is named `asked`: it is that index, or
        /// starts with its columns, as a page's index serves a lookup of the value it sorts by.
        func serves(_ built: String, _ asked: String) -> Bool {
            built == asked || built.hasPrefix(asked.dropLast() + ", ")
        }
        guard !names.contains(where: { (built: String) -> Bool in serves(built, name) }) else { return true }
        let built: [String] = names.filter { (name: String) -> Bool in name.hasPrefix(table + "(") }
        var replacement: String? = nil
        if built.count >= Database.indexesPerTable {
            // Full: one no fetch has asked for in this launch makes room, as an index an app still reads is asked
            // for every launch, and one it no longer reads, such as after an update changed its fetches, is not.
            let asked: [String: Bool] = indexes.withLock { (requests: inout IndexRequests) -> [String: Bool] in requests.asked }
            guard asked.count < Database.indexRequestLimit else { return true }
            guard let unused: String = built.first(where: { (built: String) -> Bool in
                !asked.keys.contains { (asked: String) -> Bool in serves(built, asked) }
            }) else { return true }
            replacement = #"DROP INDEX main."\#(unused.replacingOccurrences(of: "\"", with: "\"\""))""#
        }
        let quoted: String = name.replacingOccurrences(of: "\"", with: "\"\"")
        let create: String = #"CREATE INDEX IF NOT EXISTS main."\#(quoted)" ON "\#(table)" (\#(columns.joined(separator: ", ")))"#
        guard let drop: String = replacement else {
            return sqlite3_exec(handle, create, nil, nil, nil) == SQLITE_OK
        }
        // One transaction, so a failure keeps the index being replaced.
        guard sqlite3_exec(handle, "BEGIN", nil, nil, nil) == SQLITE_OK else { return false }
        defer {
            if sqlite3_get_autocommit(handle) == 0 {
                sqlite3_exec(handle, "ROLLBACK", nil, nil, nil)
            }
        }
        return sqlite3_exec(handle, drop, nil, nil, nil) == SQLITE_OK
            && sqlite3_exec(handle, create, nil, nil, nil) == SQLITE_OK
            && sqlite3_exec(handle, "COMMIT", nil, nil, nil) == SQLITE_OK
    }
}
