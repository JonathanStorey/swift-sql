#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Synchronization

/// A connection to a SQLite database.
///
/// `Database` is a plain instance, not an actor and not a singleton. Its API is synchronous and throwing, and every
/// call is serialized through a `Mutex`, so one instance can be shared freely across threads and tasks. The app
/// chooses where the file lives and how the instance is shared (for example, through `EnvironmentValues`).
public final class Database: Sendable {
    /// The SQLite connection handle (`sqlite3 *`).
    ///
    /// The `Mutex` is the only lock: the connection is opened with `SQLITE_OPEN_NOMUTEX`, so SQLite skips its own.
    private let connection: Mutex<OpaquePointer>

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

        // In-memory databases ignore WAL and stay in "memory" mode, which is not an error.
        let walCode: Int32 = sqlite3_exec(handle, "PRAGMA journal_mode = WAL", nil, nil, nil)
        guard walCode == SQLITE_OK else {
            let message: String = String(cString: sqlite3_errmsg(handle))
            sqlite3_close_v2(handle)
            throw SQLError(code: walCode, message: message)
        }

        connection = Mutex(handle)
    }

    /// Opens a private, temporary in-memory database that is discarded when the instance is released.
    public convenience init() throws {
        try self.init(path: ":memory:")
    }

    deinit {
        connection.withLock { handle in
            _ = sqlite3_close_v2(handle)
        }
    }
}

/// An error reported by SQLite.
///
/// Modeled on `URLError` and `CocoaError`: a top-level error type named for its domain.
public struct SQLError: Error, Sendable, Hashable {
    /// The SQLite extended result code (for example, `14` is `SQLITE_CANTOPEN`).
    public let code: Int32

    /// SQLite's description of the failure.
    public let message: String
}
