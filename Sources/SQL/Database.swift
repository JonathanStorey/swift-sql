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
    /// Reached only through the database's lock, which hands it out `inout`: to the database's own functions and to
    /// ``transaction(_:)``, where an app reads and writes values with ``fetch(_:id:)`` and ``insert(_:)``. Its methods
    /// compile and keep statements, so they are `mutating`. Its fields stay internal.
    public struct Connection {
        var handle: OpaquePointer?
        var statements: [String: OpaquePointer] = [:]
        /// The schema of each type registered on this connection, keyed by the type: see ``register(_:)``. A
        /// reader keeps each type it reads here too, inferred but never reconciled, as it cannot write.
        var schemas: [ObjectIdentifier: Database.Schema] = [:]
        /// Whether this is the database's reader, opened read-only: it settles rows in memory and never registers.
        var isReader: Bool = false
    }

    /// The connection and its statements. Every statement runs while holding it.
    let connection: Mutex<Connection>
    /// A second, read-only connection to the same file, for the database's subscript: in WAL mode it reads the last
    /// committed snapshot without waiting on the writer, so a read on one thread never waits for a sync on another.
    /// A database in memory cannot share its data with a second connection, so its handle is nil and reads go
    /// through ``connection``.
    let reader: Mutex<Connection>
    /// Whether reads go through ``connection``, as in a database in memory, which has no reader.
    let readsFromWriter: Bool
    /// The main context, created the first time it is asked for. A context's drafts database never is.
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
        let flags: Int32 = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_EXRESCODE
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
        let tuned: Int32 = sqlite3_exec(handle, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL", nil, nil, nil)
        guard tuned == SQLITE_OK else {
            let message: String = String(cString: sqlite3_errmsg(handle))
            sqlite3_close(handle)
            throw DatabaseError(code: tuned, message: "\(message) (\(path))")
        }
        // The reader opens after the writer, which created the file and turned on its write-ahead log, and before
        // the writer's handle is handed to its lock, after which this init may no longer touch it.
        readsFromWriter = path == ":memory:"
        var readHandle: OpaquePointer? = nil
        if !readsFromWriter {
            let readFlags: Int32 = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_EXRESCODE
            let opened: Int32 = sqlite3_open_v2(path, &readHandle, readFlags, nil)
            guard opened == SQLITE_OK else {
                let message: String = readHandle.map { (handle: OpaquePointer) -> String in String(cString: sqlite3_errmsg(handle)) } ?? String(cString: sqlite3_errstr(opened))
                sqlite3_close(readHandle)
                sqlite3_close(handle)
                throw DatabaseError(code: opened, message: "\(message) (\(path))")
            }
            // A read waits out a brief lock, such as SQLite recovering its log after a crash, rather than failing.
            sqlite3_busy_timeout(readHandle, 5_000)
        }
        connection = Mutex(Connection(handle: handle))
        reader = Mutex(Connection(handle: readHandle, isReader: true))
    }

    deinit {
        // Nothing else can hold the connections now; a failure here has no one to report to.
        // SQLite refuses to close while statements are unfinalized, so they go first.
        connection.withLock { connection in
            for statement: OpaquePointer in connection.statements.values { sqlite3_finalize(statement) }
            sqlite3_close(connection.handle)
            connection = Connection(handle: nil)
        }
        reader.withLock { reader in
            for statement: OpaquePointer in reader.statements.values { sqlite3_finalize(statement) }
            sqlite3_close(reader.handle)
            reader = Connection(handle: nil, isReader: true)
        }
    }

    /// Whether the connection is open.
    public var isOpen: Bool {
        connection.withLock { connection in connection.handle != nil }
    }

    /// Closes the connections. Closing a closed database does nothing.
    public func close() throws {
        try reader.withLock { reader in
            guard let open: OpaquePointer = reader.handle else { return }
            for statement: OpaquePointer in reader.statements.values { sqlite3_finalize(statement) }
            reader.statements = [:]
            let code: Int32 = sqlite3_close(open)
            guard code == SQLITE_OK else {
                throw DatabaseError(code: code, message: String(cString: sqlite3_errmsg(open)))
            }
            reader.handle = nil
        }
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
