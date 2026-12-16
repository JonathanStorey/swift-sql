#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Synchronization

/// A connection to a SQLite database.
///
/// `Database` is a plain instance, not an actor and not a singleton. Its API is synchronous and throwing, and every
/// call is serialized through a `Mutex`, so one instance can be shared freely across threads and tasks. The app
/// chooses where the file lives and how the instance is shared (for example, through `EnvironmentValues`).
///
/// Writes are described as ``Operation`` values and run with ``perform(_:)``, always
/// inside one transaction.
public final class Database: Sendable {
    /// Everything that must only be touched while holding the lock.
    ///
    /// The `Mutex` is the only lock: the connection is opened with `SQLITE_OPEN_NOMUTEX`, so SQLite skips its own.
    private let state: Mutex<State>

    /// Opens the database file at `path`, creating it if it does not exist.
    ///
    /// The connection uses write-ahead logging (WAL), which lets readers proceed while a write is in progress.
    /// Pass `":memory:"` for a private in-memory database, or use ``init()``.
    ///
    /// - Throws: ``SQLError`` if the file cannot be opened or created.
    public init(path: String) throws {
        let flags: Int32 = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_EXRESCODE
        var handle: OpaquePointer? = nil
        let code: Int32 = sqlite3_open_v2(path, &handle, flags, nil)

        // SQLite allocates a handle even when opening fails (unless out of memory), and it must be closed.
        guard code == SQLITE_OK, let handle else {
            let message: String = handle.map { String(cString: sqlite3_errmsg($0)) } ?? String(cString: sqlite3_errstr(code))
            sqlite3_close_v2(handle)
            throw SQLError(code: code, message: message)
        }

        // From here on, `State.deinit` closes the connection if anything throws.
        let state: State = State(connection: handle)
        // When another connection (another `Database`, process, widget or extension) holds the write lock, SQLite
        // retries for up to 5 seconds before failing with SQLITE_BUSY, instead of failing at once.
        sqlite3_busy_timeout(handle, 5_000)
        // In-memory databases ignore WAL and stay in "memory" mode, which is not an error.
        try state.execute("PRAGMA journal_mode = WAL")
        self.state = Mutex(state)
    }

    /// Opens a private, temporary in-memory database that is discarded when the instance is released.
    public convenience init() throws {
        try self.init(path: ":memory:")
    }
}

// MARK: - Operations

extension Database {
    /// A write, described as a value so it can be built anywhere, batched, and run later by ``Database/perform(_:)``.
    ///
    /// Modeled on `CollectionDifference.Change`: a closed set of changes, each carrying what it needs.
    public enum Operation: Sendable {
        /// Inserts `value` as one row of `table`, creating the table (and its indexes) the first time it is seen.
        ///
        /// `table` defaults to the value's type name, so `.insert(user)` writes to `User`.
        case insert(any Encodable & Sendable, into: String? = nil)
    }

    /// Runs `operations` in order, inside one transaction.
    ///
    /// Either every operation is applied or, if any throws, none are. One transaction is also the fast path:
    /// outside a transaction SQLite commits (and syncs to disk) after every statement.
    ///
    /// Concurrent calls wait for each other: transactions never interleave, but the order in which waiting callers
    /// run is not guaranteed. To order writes, put them in one call.
    ///
    /// - Throws: ``SQLError`` from SQLite, or `EncodingError` from encoding a value. Nothing is written either way.
    public func perform(_ operations: some Sequence<Operation>) throws {
        // Everything the caller supplies runs here, before the lock: iterating the sequence (which may be lazy) and
        // each value's `encode(to:)`. Code under the lock is only this file's, so a caller can never re-enter the
        // lock (a crash on Apple platforms, a deadlock on Linux), and the lock is held only for SQLite's own work.
        let probeStart: ContinuousClock.Instant = .now
        let encoder: RowEncoder = RowEncoder()
        // `String(describing:)` costs about a microsecond, so each type's name is computed once per call.
        var typeNames: [ObjectIdentifier: String] = [:]
        let rows: [(table: String, row: Row)] = try operations.map { (operation: Operation) -> (table: String, row: Row) in
            switch operation {
            case .insert(let value, let table):
                let row: Row = try encoder.encode(value)
                if let table: String = table { return (table, row) }
                let identifier: ObjectIdentifier = ObjectIdentifier(type(of: value))
                if let name: String = typeNames[identifier] { return (name, row) }
                let name: String = String(describing: type(of: value))
                typeNames[identifier] = name
                return (name, row)
            }
        }

        let probeEncoded: ContinuousClock.Instant = .now
        var probeInsert: Duration = .zero
        var probeCommit: Duration = .zero
        defer {
            if ProcessInfo.processInfo.environment["BENCHMARK"] != nil, rows.count > 1000 {
                let n: Int = rows.count
                print("PROBE encode \(((probeEncoded - probeStart) / n) / .nanoseconds(1)) ns/row, insert \((probeInsert / n) / .nanoseconds(1)) ns/row, commit \((probeCommit / n) / .nanoseconds(1)) ns/row, total \(((ContinuousClock.now - probeStart) / n) / .nanoseconds(1)) ns/row")
            }
        }
        try state.withLock { state in
            // Tables created by this transaction are forgotten again if it rolls back.
            let tables: Set<String> = state.tables
            // IMMEDIATE takes the write lock now, instead of upgrading from a read lock mid-transaction (which can fail
            // with SQLITE_BUSY when another connection is writing). The busy timeout makes it wait for that connection.
            try state.execute("BEGIN IMMEDIATE")
            do {
                let a: ContinuousClock.Instant = .now
                for (table, row) in rows {
                    try state.insert(row, into: table)
                }
                let b: ContinuousClock.Instant = .now
                try state.execute("COMMIT")
                probeInsert = b - a
                probeCommit = .now - b
            } catch {
                // Some failures (SQLITE_FULL, SQLITE_IOERR, SQLITE_NOMEM) already rolled back; then this is a no-op.
                _ = sqlite3_exec(state.connection, "ROLLBACK", nil, nil, nil)
                state.tables = tables
                // Drop the statements of tables that no longer exist.
                for (table, insert) in state.inserts where !tables.contains(table) {
                    sqlite3_finalize(insert.statement)
                    state.inserts[table] = nil
                }
                throw error
            }
        }
    }

    /// Runs one operation in its own transaction: `try database.perform(.insert(user))`.
    public func perform(_ operation: Operation) throws {
        try perform(CollectionOfOne(operation))
    }
}

// MARK: - State

extension Database {
    /// The connection and its caches. Non-copyable, so there is exactly one owner, and its `deinit` closes the
    /// connection when the `Database` goes away.
    private struct State: ~Copyable {
        /// The SQLite connection handle (`sqlite3 *`).
        let connection: OpaquePointer

        /// One prepared INSERT per table, reused for every row with the same columns.
        var inserts: [String: Insert] = [:]

        /// Tables known to exist, so `CREATE TABLE IF NOT EXISTS` runs once per table per connection.
        var tables: Set<String> = []

        /// Stores JSON as binary JSONB when SQLite supports it (3.45+), otherwise as minified text.
        /// Apple ships 3.43 on iOS 18 and macOS 15. Either form reads back through `json(column)`.
        let storesJSONB: Bool = sqlite3_libversion_number() >= 3_045_000

        init(connection: OpaquePointer) {
            self.connection = connection
        }

        deinit {
            for insert: Insert in inserts.values {
                sqlite3_finalize(insert.statement)
            }
            sqlite3_close_v2(connection)
        }

        /// A prepared INSERT (`sqlite3_stmt *`) for one table, and the columns it was built for.
        struct Insert {
            let statement: OpaquePointer
            let names: [String]
            /// Columns bound through `jsonb(?)` or `json(?)` instead of a plain `?`.
            let json: [Bool]
        }

        /// Runs SQL that takes no parameters and returns no rows (`BEGIN`, `COMMIT`, `CREATE …`, `PRAGMA …`).
        func execute(_ sql: String) throws {
            let code: Int32 = sqlite3_exec(connection, sql, nil, nil, nil)
            guard code == SQLITE_OK else { throw SQLError(code: code, connection: connection) }
        }

        /// Inserts an encoded row into `table`, creating the table on first sight.
        mutating func insert(_ row: Row, into table: String) throws {
            if !tables.contains(table) {
                // Column definitions come straight from the encoded row: affinity and constraints per column.
                let definitions: [String] = row.columns.map { (column: Row.Column) -> String in
                    var definition: String = column.name.sqlIdentifier
                    if let affinity: Row.Column.Affinity = column.affinity { definition += " \(affinity.rawValue)" }
                    if column.options.contains(.primaryKey) { definition += " PRIMARY KEY" }
                    if column.options.contains(.notNull) { definition += " NOT NULL" }
                    if column.options.contains(.unique) { definition += " UNIQUE" }
                    return definition
                }
                try execute("CREATE TABLE IF NOT EXISTS \(table.sqlIdentifier) (\(definitions.joined(separator: ", ")))")
                // Indexes are named "<table>_<column>".
                for column: Row.Column in row.columns where column.options.contains(.indexed) {
                    let index: String = "\(table)_\(column.name)".sqlIdentifier
                    try execute("CREATE INDEX IF NOT EXISTS \(index) ON \(table.sqlIdentifier) (\(column.name.sqlIdentifier))")
                }
                tables.insert(table)
            }

            // Reuse the table's statement while rows keep its columns. Building and hashing the SQL for every row
            // cost more than SQLite's own work, so the check is by column name, without any SQL.
            let cached: Insert? = inserts[table]
            var isReusable: Bool = cached.map { $0.names.elementsEqual(row.columns.lazy.map(\.name)) } ?? false
            if isReusable, let cached: Insert = cached {
                // A column that held NULL when the statement was built (an optional nested value) may now hold JSON.
                for (offset, value) in row.values.enumerated() where !cached.json[offset] {
                    if case .json = value { isReusable = false; break }
                }
            }

            let statement: OpaquePointer
            if isReusable, let cached: Insert = cached {
                statement = cached.statement
            } else {
                // JSON columns go through jsonb(?) or json(?), which validate it and (for jsonb) convert it to binary.
                // NULL passes through either unchanged, so a column stays a JSON column once it has held JSON.
                let names: [String] = row.columns.map(\.name)
                var json: [Bool] = row.values.map { (value: Row.Value) -> Bool in
                    if case .json = value { true } else { false }
                }
                if let cached: Insert = cached, cached.names == names {
                    json = zip(json, cached.json).map { $0 || $1 }
                }
                let function: String = storesJSONB ? "jsonb(?)" : "json(?)"
                let columns: String = names.map(\.sqlIdentifier).joined(separator: ", ")
                let placeholders: String = json.map { $0 ? function : "?" }.joined(separator: ", ")
                let sql: String = "INSERT INTO \(table.sqlIdentifier) (\(columns)) VALUES (\(placeholders))"

                // SQLITE_PREPARE_PERSISTENT tells SQLite the statement will be reused many times.
                var prepared: OpaquePointer? = nil
                let code: Int32 = sqlite3_prepare_v3(connection, sql, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &prepared, nil)
                guard code == SQLITE_OK, let prepared else { throw SQLError(code: code, connection: connection) }
                if let cached: Insert = cached { sqlite3_finalize(cached.statement) }
                inserts[table] = Insert(statement: prepared, names: names, json: json)
                statement = prepared
            }
            // Leave the statement ready for its next use, whether or not this one succeeds.
            defer { sqlite3_reset(statement) }

            // SQLITE_TRANSIENT: SQLite copies text and blobs, since Swift's buffers only live for the bind call.
            let transient: sqlite3_destructor_type = unsafeBitCast(OpaquePointer(bitPattern: -1), to: sqlite3_destructor_type.self)
            for (offset, value) in row.values.enumerated() {
                let position: Int32 = Int32(offset + 1)  // Parameters are 1-based.
                switch value {
                case .null:
                    sqlite3_bind_null(statement, position)
                case .integer(let integer):
                    sqlite3_bind_int64(statement, position, integer)
                case .real(let real):
                    sqlite3_bind_double(statement, position, real)
                case .text(let text), .json(let text):
                    sqlite3_bind_text(statement, position, text, -1, transient)
                case .blob(let bytes):
                    // An empty array has no base address, which SQLite would read as NULL.
                    if bytes.isEmpty {
                        sqlite3_bind_zeroblob(statement, position, 0)
                    } else {
                        bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Void in
                            sqlite3_bind_blob(statement, position, buffer.baseAddress, Int32(buffer.count), transient)
                        }
                    }
                case .date(let date):
                    // Seconds since 2001-01-01, the same number `Date` stores, so it round-trips exactly.
                    sqlite3_bind_double(statement, position, date.timeIntervalSinceReferenceDate)
                }
            }

            let code: Int32 = sqlite3_step(statement)
            guard code == SQLITE_DONE else { throw SQLError(code: code, connection: connection) }
        }
    }
}

// MARK: - SQLError

/// An error reported by SQLite.
///
/// Modeled on `URLError` and `CocoaError`: a top-level error type named for its domain.
public struct SQLError: Error, Sendable, Hashable {
    /// The SQLite extended result code (for example, `14` is `SQLITE_CANTOPEN` and `1555` is
    /// `SQLITE_CONSTRAINT_PRIMARYKEY`). The primary code is `code & 0xFF`.
    public let code: Int32

    /// SQLite's description of the failure.
    public let message: String
}

extension SQLError {
    /// The error SQLite just reported on `connection`. Read it before anything else runs on the connection.
    fileprivate init(code: Int32, connection: OpaquePointer) {
        self.init(code: code, message: String(cString: sqlite3_errmsg(connection)))
    }
}

extension String {
    /// The string as a quoted SQL identifier: `User` becomes `"User"`, and embedded quotes are doubled.
    fileprivate var sqlIdentifier: String {
        // `replacing(_:with:)` is slow (about 1 µs), and identifiers almost never contain a quote.
        utf8.contains(UInt8(ascii: "\"")) ? "\"\(replacing("\"", with: "\"\""))\"" : "\"\(self)\""
    }
}
