#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Synchronization

extension Database {
    /// Two generations bound both the number and UTF-8 size of remembered names.
    /// Repeated shapes move to the current generation on their next use.
    struct IndexRequests {
        static let capacity = 256
        static let budget = 128 * 1024
        private var current: [String: Bool] = [:]
        private var previous: [String: Bool] = [:]
        private var bytes = 0
        private(set) var truncated = false
        var count: Int { current.count + previous.count }

        mutating func ask(_ name: String) -> Bool? {
            if let answer = current[name] { return answer }
            let size = name.utf8.count
            guard size <= Self.budget else {
                truncated = true
                return nil
            }
            let answer = previous.removeValue(forKey: name)
            if current.count == Self.capacity || bytes + size > Self.budget {
                if !previous.isEmpty { truncated = true }
                previous = current
                current = [:]
                bytes = 0
            }
            current[name] = answer ?? false
            bytes += size
            return answer
        }

        mutating func settle(_ name: String) {
            if current[name] != nil { current[name] = true }
            else if previous[name] != nil { previous[name] = true }
        }

        // Once history is incomplete, an absent request cannot prove that an
        // existing index is unused. Keep it instead of churning the schema.
        var completeHistory: [String]? {
            truncated ? nil : Array(current.keys) + Array(previous.keys)
        }
    }

    /// The most indexes list fetches build on one table. Each index costs every save that writes a row of the table
    /// about a tenth more, so a table keeps the ones its fetches ask for, and one no longer asked for gives way.
    static let indexesPerTable: Int = 6

    /// Builds the index on `columns` of `table` that a list fetch of this shape reads through, the second time a fetch
    /// asks for it within the retained history: so a search run once never costs every later save an index, and the fetches an app
    /// repeats are fast from their second run. The index stays in the file, so later launches start with it.
    ///
    ///     database.index(["(coalesce(ours, theirs) ->> '$.lastName') COLLATE SWIFT ASC", "id"], on: "Person")
    ///     // CREATE INDEX "Person((coalesce(ours, theirs) ->> '$.lastName') COLLATE SWIFT ASC, id)" ON "Person" (…)
    ///
    /// The index is named by its columns, so a fetch finds one an earlier launch built, and one whose columns start
    /// with these, which serves the same shape, as a page's index serves a lookup by its sort. A table keeps at most
    /// ``indexesPerTable`` such indexes: when it has that many, one that no fetch has asked for in this launch is
    /// dropped to make room, and with none, nothing is built. One sorted by a locale's collation, as
    /// `SortDescriptor(\.title)` is by default on Apple platforms, is rebuilt when a launch's locale differs from the
    /// one it was built under (``Database/collationVersion``). A table not written yet is asked about again at the next
    /// fetch.
    ///
    /// The one write outside a save: an index changes no row, so no context's value moves. Built on the writer only
    /// when it is free, as a fetch must not wait on a save or a sync, and asked about again at the next fetch when it is
    /// not. A failure to build, such as on a read-only file, is not the fetch's: the fetch reads without it.
    func index(_ columns: [String], on table: String) {
        guard !columns.isEmpty else { return }
        let name: String = "\(table)(\(columns.joined(separator: ", ")))"
        let asked = indexes.withLock { $0.ask(name) }
        // Built on the second ask only: the first only counts, and a built one needs nothing.
        guard asked == false else { return }
        let settled: Bool? = connection.withLockIfAvailable { (connection: inout Connection) -> Bool in
            guard let handle: OpaquePointer = connection.handle else { return true }
            // The mutex covers only this instance. A different connection may
            // hold the WAL writer lock. Skip optional DDL instead of waiting
            // for that writer, then restore the save timeout under the mutex.
            guard sqlite3_busy_timeout(handle, 0) == SQLITE_OK else { return false }
            defer { sqlite3_busy_timeout(handle, Self.busyTimeoutMilliseconds) }
            // The table's own row and its indexes' names.
            let statement: OpaquePointer
            do { statement = try connection.statement("SELECT name FROM main.sqlite_schema WHERE tbl_name = ?1") }
            catch { return false }
            defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
            guard sqlite3_bind_text(statement, 1, table, -1, transient) == SQLITE_OK else { return false }
            var names: [String] = []
            var step = sqlite3_step(statement)
            while step == SQLITE_ROW {
                names.append(String(cString: sqlite3_column_text(statement, 0)))
                step = sqlite3_step(statement)
            }
            guard step == SQLITE_DONE else { return false }
            // No table yet: asked about again once one is written.
            guard names.contains(table) else { return false }
            /// Whether the index named `built` serves the shape whose index is named `asked`: it is that index, or
            /// starts with its columns, as a page's index serves a lookup of the value it sorts by.
            func serves(_ built: String, _ asked: String) -> Bool {
                built == asked || built.hasPrefix(asked.dropLast() + ", ")
            }
            guard !names.contains(where: { (built: String) -> Bool in serves(built, name) }) else { return true }
            let built: [String] = names.filter { (name: String) -> Bool in name.hasPrefix(table + "(") }
            var replacement: String?
            if built.count >= Database.indexesPerTable {
                // Full: one no fetch has asked for in this launch makes room, as an index an app still reads is asked
                // for every launch, and one it no longer reads, such as after an update changed its fetches, is not.
                guard let asked = indexes.withLock({ $0.completeHistory }) else { return true }
                guard let unused: String = built.first(where: { (built: String) -> Bool in
                    !asked.contains { (asked: String) -> Bool in serves(built, asked) }
                }) else { return true }
                replacement = #"DROP INDEX main."\#(unused.replacingOccurrences(of: "\"", with: "\"\""))""#
            }
            let quoted: String = name.replacingOccurrences(of: "\"", with: "\"\"")
            let create = #"CREATE INDEX IF NOT EXISTS main."\#(quoted)" ON "\#(table)" (\#(columns.joined(separator: ", ")))"#
            guard let drop = replacement else {
                return sqlite3_exec(handle, create, nil, nil, nil) == SQLITE_OK
            }
            // Keep the previous index if either DDL statement or COMMIT fails.
            // A failed optimization stays eligible on the next matching fetch.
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
        if settled == true { indexes.withLock { $0.settle(name) } }
    }
}
