#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Synchronization

extension Database {
    /// The most indexes list fetches build on one table. Each index costs every save that writes a row of the table
    /// about a tenth more, so a table keeps the ones its fetches ask for, and one no longer asked for gives way.
    static let indexesPerTable: Int = 6

    /// Builds the index on `columns` of `table` that a list fetch of this shape reads through, the second time a fetch
    /// asks for it in this launch: so a search run once never costs every later save an index, and the fetches an app
    /// repeats are fast from their second run. The index stays in the file, so later launches start with it.
    ///
    ///     database.index(["(coalesce(ours, theirs) ->> '$.lastName') COLLATE SWIFT ASC", "id"], on: "Person")
    ///     // CREATE INDEX "Person((coalesce(ours, theirs) ->> '$.lastName') COLLATE SWIFT ASC, id)" ON "Person" (…)
    ///
    /// The index is named by its columns, so a fetch finds one an earlier launch built, and one whose columns start
    /// with these, which serves the same shape, as a page's index serves a lookup by its sort. A table keeps at most
    /// ``indexesPerTable`` such indexes: when it has that many, one that no fetch has asked for in this launch is
    /// dropped to make room, and with none, nothing is built. None is built with a locale's collation, whose order
    /// changes with the locale, while the index keeps the old one. A table not written yet is asked about again at
    /// the next fetch.
    ///
    /// The one write outside a save: an index changes no row, so no context's value moves. Built on the writer only
    /// when it is free, as a fetch must not wait on a save or a sync, and asked about again at the next fetch when it is
    /// not. A failure to build, such as on a read-only file, is not the fetch's: the fetch reads without it.
    func index(_ columns: [String], on table: String) {
        guard !columns.isEmpty, !columns.contains(where: { (column: String) -> Bool in column.contains("COLLATE LOCALIZED") }) else { return }
        let name: String = "\(table)(\(columns.joined(separator: ", ")))"
        let asked: Bool? = indexes.withLock { (indexes: inout [String: Bool]) -> Bool? in
            let asked: Bool? = indexes[name]
            if asked == nil { indexes[name] = false }
            return asked
        }
        // Built on the second ask only: the first only counts, and a built one needs nothing.
        guard asked == false else { return }
        let settled: Bool? = connection.withLockIfAvailable { (connection: inout Connection) -> Bool in
            guard let handle: OpaquePointer = connection.handle else { return true }
            // The table's own row and its indexes' names.
            let statement: OpaquePointer
            do { statement = try connection.statement("SELECT name FROM main.sqlite_schema WHERE tbl_name = ?1") }
            catch { return true }
            defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
            guard sqlite3_bind_text(statement, 1, table, -1, transient) == SQLITE_OK else { return true }
            var names: [String] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                names.append(String(cString: sqlite3_column_text(statement, 0)))
            }
            // No table yet: asked about again once one is written.
            guard names.contains(table) else { return false }
            /// Whether the index named `built` serves the shape whose index is named `asked`: it is that index, or
            /// starts with its columns, as a page's index serves a lookup of the value it sorts by.
            func serves(_ built: String, _ asked: String) -> Bool {
                built == asked || built.hasPrefix(asked.dropLast() + ", ")
            }
            guard !names.contains(where: { (built: String) -> Bool in serves(built, name) }) else { return true }
            let built: [String] = names.filter { (name: String) -> Bool in name.hasPrefix(table + "(") }
            if built.count >= Database.indexesPerTable {
                // Full: one no fetch has asked for in this launch makes room, as an index an app still reads is asked
                // for every launch, and one it no longer reads, such as after an update changed its fetches, is not.
                let asked: [String] = indexes.withLock { (indexes: inout [String: Bool]) -> [String] in Array(indexes.keys) }
                guard let unused: String = built.first(where: { (built: String) -> Bool in
                    !asked.contains { (asked: String) -> Bool in serves(built, asked) }
                }) else { return true }
                let dropped: Int32 = sqlite3_exec(handle, #"DROP INDEX main."\#(unused.replacingOccurrences(of: "\"", with: "\"\""))""#, nil, nil, nil)
                guard dropped == SQLITE_OK else { return true }
            }
            let quoted: String = name.replacingOccurrences(of: "\"", with: "\"\"")
            sqlite3_exec(handle, #"CREATE INDEX IF NOT EXISTS main."\#(quoted)" ON "\#(table)" (\#(columns.joined(separator: ", ")))"#, nil, nil, nil)
            return true
        }
        if settled == true { indexes.withLock { (indexes: inout [String: Bool]) -> Void in indexes[name] = true } }
    }
}
