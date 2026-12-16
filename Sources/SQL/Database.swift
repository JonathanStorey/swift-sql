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
///     let database: Database = try Database(at: URL.documentsDirectory.appending(path: "Store.sqlite"))
///     let scratch: Database = try Database()   // in memory
public final class Database: Sendable {
    /// The SQLite connection, or nil once closed.
    private let connection: Mutex<OpaquePointer?>
    /// The schema of each table, kept apart from the connection so inferring one never blocks the database.
    let registered: Mutex<Schemas> = Mutex([:])
    /// For a context's drafts: the database that owns the schemas. Nil for that database itself.
    ///
    /// Unowned, as the container owns its main context's drafts; drafts of any other context are reached only
    /// through a `Context`, which holds the container strongly. Either way the container outlives its drafts.
    unowned let container: Database?
    /// The main context's drafts, created with the database. Nil for a context's drafts, which have no context
    /// of their own.
    let mainDrafts: Mutex<Database?> = Mutex(nil)

    /// Opens the database file at `url`, creating it if it does not exist.
    public convenience init(at url: URL) throws {
        try self.init(path: url.path(percentEncoded: false))
    }

    /// Opens a private, empty database in memory, which lasts until it is closed.
    public convenience init() throws {
        try self.init(path: ":memory:")
    }

    /// Opens a private, empty database in memory to hold a context's drafts, taking its schemas from `container`.
    convenience init(inMemoryFor container: Database) throws {
        try self.init(path: ":memory:", container: container)
    }

    private init(path: String, container: Database? = nil) throws {
        var handle: OpaquePointer? = nil
        let flags: Int32 = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_EXRESCODE
        let code: Int32 = sqlite3_open_v2(path, &handle, flags, nil)
        guard code == SQLITE_OK else {
            // SQLite usually returns a handle even on failure, holding the message; it must still be closed.
            let message: String = handle.map { (handle: OpaquePointer) -> String in String(cString: sqlite3_errmsg(handle)) } ?? String(cString: sqlite3_errstr(code))
            sqlite3_close(handle)
            throw DatabaseError(code: code, message: "\(message) (\(path))")
        }
        connection = Mutex(handle)
        self.container = container
        if container == nil {
            let drafts: Database = try Database(inMemoryFor: self)
            mainDrafts.withLock { $0 = drafts }
        }
    }

    deinit {
        // Nothing else can hold the connection now; a failure here has no one to report to.
        connection.withLock { handle in
            sqlite3_close(handle)
            handle = nil
        }
    }

    /// Whether the connection is open.
    public var isOpen: Bool {
        connection.withLock { handle in handle != nil }
    }

    /// Closes the connection. Closing a closed database does nothing.
    public func close() throws {
        try connection.withLock { handle in
            guard let open: OpaquePointer = handle else { return }
            let code: Int32 = sqlite3_close(open)
            guard code == SQLITE_OK else {
                throw DatabaseError(code: code, message: String(cString: sqlite3_errmsg(open)))
            }
            handle = nil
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
