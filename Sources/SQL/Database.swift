#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
public import Foundation
import Observation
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
    static let busyTimeoutMilliseconds: Int32 = 5_000
    /// The most statements a connection keeps before a list fetch compiles a new one: see
    /// ``Connection/statement(listing:)``.
    static let statementLimit: Int = 256

    /// An open SQLite connection, nil once closed, the statements compiled on it, keyed by their SQL, and the types
    /// registered on it.
    ///
    /// Reached only through the database's lock, which hands it out `inout` to the database's own functions. Its
    /// methods compile and keep statements, so they are `mutating`.
    struct Connection {
        var handle: OpaquePointer?
        /// The folder this connection's database copies `@Asset` files into, which a decoded asset resolves its name
        /// against: on a context's drafts, the container's.
        var assetsDirectory: URL?
        var isDrafts: Bool = false
        var statements: [String: OpaquePointer] = [:]
        /// The schema of each type registered on this connection, keyed by the type: see ``register(_:)``.
        var schemas: [ObjectIdentifier: Database.Schema] = [:]
        /// On a database's own connection, its file's `data_version` when each registered type last reconciled its
        /// table, so registering again reconciles only after another connection, such as an app extension's, wrote.
        var reconciledVersions: [ObjectIdentifier: Int64] = [:]
        /// The tables written since this was last emptied. On a database's own connection, the tables the transaction
        /// under way wrote, whose change counts move when it commits. On a context's drafts, the tables holding
        /// drafts, emptied when the drafts are cleared, so saving and listing read no table that holds none.
        var changed: Set<String> = []
        /// On a context's drafts, the tables holding a server's download, emptied with the drafts, so an answer to an
        /// upload looks for a download it would replace only where one may be.
        var downloaded: Set<String> = []
        /// Targets released by a deleteOrphans property in this context, checked at save.
        var released: [Relationship.Endpoint: any Relationship.Model.Type] = [:]
        /// On a context's drafts, the tables whose rows waiting to merge in the container are settled for a list
        /// fetch, in `temp."<table>.settled"`.
        var settled: Set<String> = []
        /// To-one slots claimed by unsaved links.
        var exclusive: [Relationship.Reference.Path: UUID] = [:]
        /// On a context's drafts, the container's `data_version` when each table's rows were last settled, so a list
        /// fetch settles again only after the container commits.
        var checked: [String: Int64] = [:]
        /// On a context's drafts, the top-level keys a list fetch's predicate and sort read in each table, or nil for
        /// a list that reads the whole value, so an edit changing one of them tells the table's lists: see
        /// ``Database/Context/Dependency/table(_:)``.
        var watched: [String: Set<String>?] = [:]
        /// On a context's drafts, how many times each of its dependencies changed, which a view keeps beside what it
        /// read, so it reads again only what moved.
        var versions: [Database.Context.Dependency: Int] = [:]
        /// On a context's drafts, how many times any of `versions` moved.
        var edits: Int = 0

        /// Finalizes every kept statement and closes the connection, which is then closed for good.
        mutating func close() {
            for statement: OpaquePointer in statements.values { sqlite3_finalize(statement) }
            sqlite3_close_v2(handle)
            self = Connection(handle: nil)
        }
    }

    /// The connection and its statements. Every statement runs while holding it.
    let connection: Mutex<Connection>
    /// How many committed transactions have written each table, keyed by table name: the signal that a table changed.
    ///
    /// A count moves by one after each commit that wrote its table, however many rows it wrote, and never for a
    /// transaction that rolls back or only reads. It has its own lock, taken after the connection's, so a reader of
    /// the counts never waits on a save.
    let changeCounts: Mutex<[String: Int]> = Mutex([:])
    /// The indexes list fetches asked for in this launch, and the ones the next commit builds: see ``index(_:on:)``.
    let indexes: Mutex<IndexRequests> = Mutex((asked: [:], wanted: [:]))
    /// The main context, created the first time it is asked for.
    let main: Mutex<Context?> = Mutex(nil)
    /// Tells whoever read a table, such as a view, that a transaction committed to it: see ``changeCounts``.
    let registrar: ObservationRegistrar = ObservationRegistrar()
    /// The file's `data_version` when ``noticeOtherConnectionsCommits()`` last looked, nil before.
    let otherCommits: Mutex<Int64?> = Mutex(nil)
    /// The key path each table's commits are observed through, built once: see ``observeCommits(to:)``.
    let commitPaths: Mutex<[String: any KeyPath<Database, Int> & Sendable]> = Mutex([:])
    /// The URI a context attaches this database by, read-only: its file's, or its shared database in memory's.
    let readOnlyURI: String
    /// The folder a save copies `@Asset` files into: `Notes.sqlite.assets` beside `Notes.sqlite`, or a temporary
    /// folder for a database in memory, removed with it, as `URL.temporaryDirectory` names the process's own.
    let assetsDirectory: URL
    /// Whether ``assetsDirectory`` is a database in memory's temporary folder, removed when the database is released.
    private let removesAssetsDirectory: Bool
    /// The server ``sync()`` syncs with.
    let server: any SyncableServer
    /// The runs of ``sync()``: the last one made, which the next waits for; the one waiting to start, which a call
    /// joins rather than adding another; whether ``SyncableServer/start(session:)`` has returned; how many runs were
    /// made; and the number of the one under way, 0 when none.
    typealias Runs = (last: Task<Void, any Error>?, waiting: Task<Void, any Error>?, started: Bool, made: UInt64, running: UInt64)
    let runs: Mutex<Runs> = Mutex((last: nil, waiting: nil, started: false, made: 0, running: 0))
    /// The context the server's changes and answers are saved through, created the first time ``sync()`` runs.
    let inbox: Mutex<Context?> = Mutex(nil)

    /// Opens the database file at `url`, creating it if it does not exist, to sync with `server`.
    ///
    ///     let database: Database = try Database(at: url, server: MyServer())
    public convenience init(at url: URL, server: any SyncableServer = Local()) throws {
        let path: String = url.path(percentEncoded: false)
        // A URI's path is percent-encoded, so a `?` or `#` in a file's name stays part of it.
        let encoded: String = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        try self.init(path: path, readOnlyURI: "file:\(encoded)?mode=ro", server: server)
    }

    /// Opens an empty database in memory, to sync with `server`, which lasts until it and every context made for it
    /// are gone.
    ///
    /// It is shared under a name no other database has, through SQLite's `memdb`, which shares a database in memory
    /// among the process's connections when its name begins with `/`: so a context attaches it as it attaches a
    /// file, and reads it in the same queries as its drafts. Unlike a file, it has no write-ahead log, so a context's
    /// read waits while a transaction writes it.
    public convenience init(server: any SyncableServer = Local()) throws {
        let name: String = "/\(UUID().uuidString)"
        try self.init(path: "file:\(name)?vfs=memdb", readOnlyURI: "file:\(name)?vfs=memdb&mode=ro", server: server)
    }

    /// Opens the database at `path`, a file's path or a `file:` URI, which a context attaches by `readOnlyURI`; a
    /// context's own drafts open at `":memory:"`, private to their connection, with no URI to attach them by.
    init(path: String, readOnlyURI: String, server: any SyncableServer = Local()) throws {
        self.readOnlyURI = readOnlyURI
        self.server = server
        var handle: OpaquePointer? = nil
        // URIs so a database in memory can be shared and a context can attach its container read-only; a plain path,
        // as every `init(at:)` passes, never begins with `file:`, so it opens as a path.
        let flags: Int32 = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_EXRESCODE | SQLITE_OPEN_URI
        let code: Int32 = sqlite3_open_v2(path, &handle, flags, nil)
        guard code == SQLITE_OK else {
            // SQLite usually returns a handle even on failure, holding the message; it must still be closed.
            let message: String = handle.map { (handle: OpaquePointer) -> String in String(cString: sqlite3_errmsg(handle)) } ?? String(cString: sqlite3_errstr(code))
            sqlite3_close(handle)
            throw DatabaseError(code: code, message: "\(message) (\(path))")
        }
        // A lock another connection holds is waited for rather than failed: a context's read of a container in memory
        // while a transaction writes it, or a write while another process writes the file. Set first, as switching a
        // new file to its write-ahead log takes a lock too, when the app and its extension open it at once.
        var tuned: Int32 = sqlite3_busy_timeout(handle, Self.busyTimeoutMilliseconds)
        // A file commits by appending to a write-ahead log, synced to disk only at checkpoints: still safe if the app
        // crashes, and readers no longer wait on the writer. Without it, each commit of SQLite's default rollback
        // journal waits on the disk several times. A database in memory keeps its own journal and ignores both.
        //
        // A transaction's changed pages wait in memory until they pass `cache_spill` pages, then go to the log. Apple's
        // SQLite waits for 20,000 pages, about 80 MB, so a save of a large download held 86 MB more than the same save
        // on Linux, where SQLite's default spills past its 2 MB cache, about 500 pages. Both now spill there: a save
        // streams its rows to the file, at a cost on Apple platforms of under 10% in time.
        if tuned == SQLITE_OK { tuned = sqlite3_exec(handle, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA cache_spill=500", nil, nil, nil) }
        // The collations and functions predicates and sorts call, on every connection, so a context's own queries
        // find them too.
        if tuned == SQLITE_OK { tuned = PredicateSQL.register(on: handle) }
        if tuned == SQLITE_OK { tuned = Connection.registerAssetFunctions(on: handle) }
        // An index on text keeps rows in the order its collation gave when it was built: Swift's own `String` order,
        // Foundation's lexical one, which an OS update can change, as a new Unicode version changes how some text
        // normalizes, and on Apple platforms the localized ones, which also change with the user's locale. The index
        // would then hand back pages in the old order. So the file keeps the version its indexes were built under, and
        // an open under another rebuilds every index on those collations. A file in use by another process may refuse,
        // and then the next open tries again. Drafts in memory have no indexes.
        if tuned == SQLITE_OK, path != ":memory:" {
            var statement: OpaquePointer? = nil
            var built: Int32 = 0
            if sqlite3_prepare_v2(handle, "PRAGMA user_version", -1, &statement, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW {
                built = sqlite3_column_int(statement, 0)
            }
            sqlite3_finalize(statement)
            if built != Database.collationVersion {
                #if canImport(Darwin)
                let collations: String = "REINDEX SWIFT; REINDEX LEXICAL; REINDEX LOCALIZED; REINDEX LOCALIZED_STANDARD"
                #else
                let collations: String = "REINDEX SWIFT; REINDEX LEXICAL"
                #endif
                sqlite3_exec(handle, "\(collations); PRAGMA user_version = \(Database.collationVersion)", nil, nil, nil)
            }
        }
        guard tuned == SQLITE_OK else {
            let message: String = String(cString: sqlite3_errmsg(handle))
            sqlite3_close(handle)
            throw DatabaseError(code: tuned, message: "\(message) (\(path))")
        }
        // A file's path is absolute; a database in memory opens by its `file:` URI.
        removesAssetsDirectory = !path.hasPrefix("/")
        assetsDirectory = removesAssetsDirectory
            ? URL.temporaryDirectory.appending(path: UUID().uuidString + ".assets", directoryHint: .isDirectory)
            : URL(filePath: path + ".assets", directoryHint: .isDirectory)
        var opened: Connection = Connection(handle: handle, assetsDirectory: assetsDirectory)
        if !removesAssetsDirectory { opened.removeUnusedAssets() }
        connection = Mutex(opened)
    }

    /// The version of the order the text collations give, which ``init(path:readOnlyURI:)`` keeps in a file's
    /// `user_version`: a 32-bit FNV-1a hash of the operating system's version, which names its build, so every update
    /// counts as a change, of this library's own collation code, numbered before it, and on Apple platforms of the
    /// locale the localized collations follow, as the process launched with it.
    ///
    /// A locale changed while the app runs leaves localized indexes in the old order until the next open. iOS ends
    /// apps when the language changes, and such an index only orders a page: no filter reads through it.
    static let collationVersion: Int32 = {
        var hash: UInt32 = 2_166_136_261
        #if canImport(Darwin)
        let locale: String = " \(Locale.current.identifier) \(Locale.current.collation.identifier)"
        #else
        let locale: String = ""
        #endif
        for byte: UInt8 in "2 \(ProcessInfo.processInfo.operatingSystemVersionString)\(locale)".utf8 {
            hash = (hash ^ UInt32(byte)) &* 16_777_619
        }
        // Never 0, a new file's own `user_version`, so a new file is stamped as it opens.
        return Int32(bitPattern: hash == 0 ? 1 : hash)
    }()

    deinit {
        if removesAssetsDirectory { try? FileManager.default.removeItem(at: assetsDirectory) }
        connection.withLock { (connection: inout Connection) -> Void in connection.close() }
    }

    /// Whether ``close()`` closed the connection, read without its lock, as a context checks it before every read
    /// and must never wait on a save.
    private let closed: Atomic<Bool> = Atomic(false)

    /// Whether the connection is open.
    public var isOpen: Bool {
        !closed.load(ordering: .acquiring)
    }

    /// Closes the writer and invalidates associated contexts. Closing twice is harmless.
    /// Reads already in progress may finish. Contexts release their attached readers
    /// when destroyed. Use a new database and new contexts to reopen the file.
    public func close() throws {
        try connection.withLock { (connection: inout Connection) throws -> Void in
            guard let open: OpaquePointer = connection.handle else { return }
            // SQLite refuses to close while statements are unfinalized, so they go first.
            for statement: OpaquePointer in connection.statements.values { sqlite3_finalize(statement) }
            connection.statements = [:]
            let code: Int32 = sqlite3_close(open)
            guard code == SQLITE_OK else {
                throw DatabaseError(code: code, message: String(cString: sqlite3_errmsg(open)))
            }
            connection.handle = nil
            closed.store(true, ordering: .releasing)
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
