#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
public import Foundation
import Synchronization
import Versioning

/// A connection to a SQLite database, in a file or in memory.
///
/// One connection serves one caller at a time; the lock serializes callers, so SQLite's own locking is turned off
/// (`SQLITE_OPEN_NOMUTEX`). The connection closes when ``close()`` is called or the database is deinitialized.
///
/// Statements are compiled once and kept, keyed by their SQL, under the same lock as the connection. A table's shape
/// does not change, so a kept statement stays valid; if a schema does change, SQLite recompiles it on its next step.
///
///     let database: Database = try Database(at: URL.documentsDirectory.appending(path: "Store.sqlite"))
///     let scratch: Database = try Database()   // in memory
public final class Database: Sendable {
    /// An open SQLite connection, nil once closed, the statements compiled on it, keyed by their SQL, and the types
    /// registered on it.
    ///
    /// Reached only through the database's lock, which hands it out `inout` to the database's own functions. Its
    /// methods compile and keep statements, so they are `mutating`.
    struct Connection {
        var handle: OpaquePointer?
        var statements: [String: OpaquePointer] = [:]
        /// The schema of each type registered on this connection, keyed by the type: see ``register(_:)``.
        var schemas: [ObjectIdentifier: Database.Schema] = [:]
        /// The tables written in the transaction under way, whose change counts move when it commits.
        var changed: Set<String> = []
    }

    /// The connection and its statements. Every statement runs while holding it.
    let connection: Mutex<Connection>
    /// How many committed transactions have written each table, keyed by table name: the signal that a table changed.
    ///
    /// A count moves by one after each commit that wrote its table, however many rows it wrote, and never for a
    /// transaction that rolls back or only reads. It has its own lock, taken after the connection's, so a reader of
    /// the counts never waits on a save.
    let changeCounts: Mutex<[String: Int]> = Mutex([:])
    /// The main context, created the first time it is asked for.
    let main: Mutex<Context?> = Mutex(nil)

    /// Opens the database file at `url`, creating it if it does not exist.
    public convenience init(at url: URL) throws {
        try self.init(path: url.path(percentEncoded: false))
    }

    /// Opens a private, empty database in memory, which lasts until it is closed.
    public convenience init() throws {
        try self.init(path: ":memory:")
    }

    private init(path: String) throws {
        var handle: OpaquePointer? = nil
        // URIs only so a context can attach its container read-only (`file:…?mode=ro`); a plain path, as every
        // `init(at:)` passes, never begins with `file:`, so it opens as before.
        let flags: Int32 = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_EXRESCODE | SQLITE_OPEN_URI
        let code: Int32 = sqlite3_open_v2(path, &handle, flags, nil)
        guard code == SQLITE_OK else {
            // SQLite usually returns a handle even on failure, holding the message; it must still be closed.
            let message: String = handle.map { (handle: OpaquePointer) -> String in String(cString: sqlite3_errmsg(handle)) } ?? String(cString: sqlite3_errstr(code))
            sqlite3_close(handle)
            throw DatabaseError(code: code, message: "\(message) (\(path))")
        }
        // A file commits by appending to a write-ahead log, synced to disk only at checkpoints: still safe if the app
        // crashes, and readers no longer wait on the writer. Without it, each commit of SQLite's default rollback
        // journal waits on the disk several times. A database in memory keeps its own journal and ignores both.
        var tuned: Int32 = sqlite3_exec(handle, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL", nil, nil, nil)
        // The collations and functions predicates and sorts call, on every connection, so a context's own queries
        // find them too.
        if tuned == SQLITE_OK { tuned = PredicateSQL.register(on: handle) }
        guard tuned == SQLITE_OK else {
            let message: String = String(cString: sqlite3_errmsg(handle))
            sqlite3_close(handle)
            throw DatabaseError(code: tuned, message: "\(message) (\(path))")
        }
        connection = Mutex(Connection(handle: handle))
    }

    deinit {
        // Nothing else can hold the connection now; a failure here has no one to report to.
        // SQLite refuses to close while statements are unfinalized, so they go first.
        connection.withLock { connection in
            for statement: OpaquePointer in connection.statements.values { sqlite3_finalize(statement) }
            sqlite3_close(connection.handle)
            connection = Connection(handle: nil)
        }
    }

    /// Whether the connection is open.
    public var isOpen: Bool {
        connection.withLock { connection in connection.handle != nil }
    }

    /// Closes the connection. Closing a closed database does nothing.
    public func close() throws {
        try connection.withLock { connection in
            guard let open: OpaquePointer = connection.handle else { return }
            // SQLite refuses to close while statements are unfinalized, so they go first.
            for statement: OpaquePointer in connection.statements.values { sqlite3_finalize(statement) }
            connection.statements = [:]
            let code: Int32 = sqlite3_close(open)
            guard code == SQLITE_OK else {
                throw DatabaseError(code: code, message: String(cString: sqlite3_errmsg(open)))
            }
            connection.handle = nil
        }
    }
}

/// An error SQLite reported: its result code, extended where SQLite has a more specific one, and its message.
public struct DatabaseError: Error, CustomStringConvertible {
    /// The SQLite result code, such as `SQLITE_CANTOPEN` (14).
    public let code: Int32
    public let message: String

    public var description: String { "SQLite error \(code): \(message)" }
}
