#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
public import Foundation
public import Versioning
import Synchronization

/// A sync service a ``Database`` syncs with: CloudKit, an HTTP service, or a test's server in memory.
///
///     let database: Database = try Database(at: url, server: MyServer())
///     try await database.sync()   // fetchChanges(into:), then sendChanges(from:)
///
/// The server owns the network, and the database owns storage, merging and drafts. A server sees only
/// ``Database/Snapshot``s, a record's JSON text and its tag, never the database's rows. It saves what it fetches
/// through ``Database/Session/transaction(_:)``, a page at a time, and answers each upload it sends there too.
///
/// A server must keep each upload's ``Database/Snapshot/upload`` key with the version it saves, and answer a save
/// whose key it already took with that version's tag, saving nothing again: so an upload sent again after a lost
/// answer is answered as the first send was.
///
/// A server never merges: it inserts the server's version, and the database merges it with the app's change, in the
/// same transaction for a registered type, or as its type registers. So a server needs no list of the app's types,
/// and syncs types this version of the app cannot read as plain JSON.
///
/// A server must not call ``Database/sync()`` from its own methods, which would wait on itself: it throws, and so does
/// a task those methods make while the sync that made it runs. A detached task is not seen and waits forever.
public protocol SyncableServer: Sendable {
    /// Starts a server that syncs on its own schedule, such as one on `CKSyncEngine`: the first ``Database/sync()``
    /// calls it, and again only after it throws.
    func start(session: Database.Session) async throws
    /// Brings the server's changes here: for each page since ``Database/Session/token()``, one
    /// ``Database/Session/transaction(_:)`` that inserts the page's snapshots and then its token.
    func fetchChanges(into session: Database.Session) async throws
    /// Uploads ``Database/Session/pending(limit:)`` and inserts each answer in a ``Database/Session/transaction(_:)``.
    func sendChanges(from session: Database.Session) async throws
}

extension SyncableServer {
    /// Nothing: most servers sync only when asked.
    public func start(session: Database.Session) async throws {}
}

/// The server of a database that never syncs, the default.
public struct Local: SyncableServer {
    public init() {}
    public func fetchChanges(into session: Database.Session) async throws {}
    public func sendChanges(from session: Database.Session) async throws {}
}

extension Database {
    /// One record as a server sends or receives it: its type, id and JSON, and the server's tag for its version.
    ///
    ///     try batch.insert(Database.Snapshot(type: "Note", id: .string(recordName), json: text, tag: systemFields))
    ///
    /// A snapshot from ``Session/pending(limit:)`` is an upload: ``upload`` is its key, ``tag`` the version it was
    /// made from, ``theirs`` the server's version as stored here, and ``assets`` the files its fields name.
    public struct Snapshot: Sendable, Hashable {
        /// The record type, the table name ``Database/tableName(for:)`` gives a Swift type.
        public let type: String
        /// The value's id as JSON: `.string("n1")` for a `String` or `UUID`, `.number("42")` for an `Int`.
        public let id: JSONRepresentation
        /// The record as compact JSON text, or nil for a deletion.
        public let json: String?
        /// The server's version this record is, or for an upload the version it was made from: nil to create.
        public let tag: Data?
        /// Each `@Asset` field and the name of its file, for an upload: ``Session/url(forAsset:)`` is the file to send.
        /// Read from the top-level strings that are asset names, so a type the app has not registered has them too.
        public let assets: [String: String]
        /// The upload this snapshot is, as ``Session/pending(limit:)`` handed it out; nil for a server's record.
        let pending: Row.Upload?
        /// The server's version as stored here, JSONB, for an upload.
        let stored: Data?

        /// The server's record with `id` in `type`, as JSON, or its deletion when `json` is nil, saved as the version
        /// `tag` names.
        public init(type: String, id: JSONRepresentation, json: String?, tag: Data?) {
            self.type = type
            self.id = id
            self.json = json
            self.tag = tag
            assets = [:]
            pending = nil
            stored = nil
        }

        /// The upload of the row with `id` in `type`, as ``Session/pending(limit:)`` hands it out, with `theirs`, the
        /// server's version stored with it.
        /// - Throws: `DecodingError` when what was sent is not valid JSONB.
        init(type: String, id: JSONRepresentation, upload: Row.Upload, theirs: Data?) throws {
            var assets: [String: String] = [:]
            var json: String? = nil
            if upload.sent != Row.tombstone {
                let document: JSONRepresentation = try JSONBDecoder().decode(JSONRepresentation.self, from: upload.sent)
                if case .object(let fields) = document {
                    for (key, value): (String, JSONRepresentation) in fields {
                        if case .string(let name) = value, name.isAssetName { assets[key] = name }
                    }
                }
                json = document.description
            }
            self.type = type
            self.id = id
            self.json = json
            tag = upload.expected
            self.assets = assets
            pending = upload
            stored = theirs
        }

        /// For an upload, the key the server keeps with the version it saves and echoes back, so a send repeated
        /// after a lost answer saves nothing twice; nil for a server's record.
        public var upload: UUID? { pending?.key }

        /// For an upload, the server's version as stored here, compact JSON text, to compute a patch against with
        /// swift-versioning's `JSONRepresentation.difference(from:)`; nil when the server has none, and for a
        /// server's record. It is the version ``tag`` names, unless a download arrived while the upload waited.
        public var theirs: String? {
            guard let stored else { return nil }
            return try? JSONBDecoder().decode(JSONRepresentation.self, from: stored).description
        }
    }

    /// What a server works through during ``Database/sync()``: the uploads to send, the token to fetch from, the
    /// files assets name, and the transactions it saves into.
    ///
    /// A session keeps its database open, so a server that keeps one, as one that syncs on its own schedule does,
    /// keeps the database until it lets the session go.
    public struct Session: Sendable {
        /// The database, kept alive for as long as the session is.
        let database: Database
        /// The database's own context for the server's changes.
        let context: Context

        /// The uploads to send, at most `limit`, or all for nil: every upload whose answer never came first, exactly
        /// as it was handed out, then each change of its own, oldest first, given a new upload key as it is handed out.
        ///
        /// A row with a failure, or a server version still to merge with a change made here, is not handed out.
        /// - Throws: A database error.
        public func pending(limit: Int? = nil) throws -> [Snapshot] {
            try context.fetchPending(limit: limit).map { (pending: (type: String, row: Row)) throws -> Snapshot in
                guard let upload: Row.Upload = pending.row.upload else { preconditionFailure("fetchPending(type:limit:) hands out an upload.") }
                return try Snapshot(type: pending.type, id: pending.row.id, upload: upload, theirs: pending.row.theirs)
            }
        }

        /// The token last saved, nil when there is none, so a fetch starts from the beginning.
        /// - Throws: A database error.
        public func token() throws -> Data? {
            try context.fetchToken()
        }

        /// The file that `name`, an ``Snapshot/assets`` value, names: what to upload, such as a `CKAsset(fileURL:)`.
        /// A file another device made may not have arrived yet.
        public func url(forAsset name: String) -> URL {
            database.assetsDirectory.appending(path: name)
        }

        /// Runs `body`, then saves what it inserted in one transaction, the token with the page it ends; or, when
        /// `body` or the save throws, saves nothing and throws. Transactions on one database take turns, and the
        /// batch works only inside its own: one kept past it traps, and a transaction inside another throws.
        ///
        ///     try session.transaction { (batch: Database.Batch) throws -> Void in
        ///         for record in page { try batch.insert(record) }
        ///         batch.insert(token: page.token)
        ///     }
        public func transaction(_ body: (Batch) throws -> Void) throws {
            // The body is synchronous, so a transaction inside another runs on its thread, while one from another
            // thread, such as a task made inside it, waits its turn.
            #if canImport(Darwin)
            let thread: UInt = UInt(bitPattern: pthread_self())
            #else
            let thread: UInt = UInt(pthread_self())
            #endif
            guard context.runningThread.load(ordering: .acquiring) != thread else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "A transaction was begun inside another on the same session, which would wait on itself.")
            }
            try context.transactions.withLock { (last: inout UInt64) throws -> Void in
                last &+= 1
                context.running.store(last, ordering: .releasing)
                context.runningThread.store(thread, ordering: .releasing)
                defer {
                    context.runningThread.store(0, ordering: .releasing)
                    context.running.store(0, ordering: .releasing)
                }
                do {
                    try body(Batch(context: context, number: last))
                    try context.save()
                } catch {
                    context.rollback()
                    throw error
                }
            }
        }
    }

    /// The writes of one ``Session/transaction(_:)``: the server's records, its answers to uploads, and its token.
    /// A later write to a record replaces an earlier one in the same transaction.
    public struct Batch {
        let context: Context
        /// The number of the batch's transaction, which must still be running.
        let number: UInt64

        /// Traps when the batch is used outside its transaction.
        private func checkRunning() {
            precondition(context.running.load(ordering: .acquiring) == number, "A Batch was used outside its transaction.")
        }

        /// The server's record, or its deletion when `snapshot.json` is nil, as the version `snapshot.tag` names.
        /// It merges with a change made here as the transaction saves, or once its type registers.
        /// - Throws: `DecodingError` when the JSON is not JSON, or a ``DatabaseError`` for a type that is empty,
        ///   holds a double quote, or begins with `sqlite_` or `_`.
        public func insert(_ snapshot: Snapshot) throws {
            checkRunning()
            let tag: Data = snapshot.tag ?? Data()
            if let json: String = snapshot.json {
                try context.insert(json: json, id: snapshot.id, tag: tag, type: snapshot.type)
            } else {
                try context.delete(id: snapshot.id, tag: tag, type: snapshot.type)
            }
        }

        /// The server's record, as ``insert(_:)`` keeps it, with the files of its `@Asset` fields downloaded: each
        /// field `assets` names is set to the name of its file, which the save copies into the database's folder,
        /// under its write lock. A file the service owns, such as a `CKAsset`'s, can go once the transaction ends.
        /// - Throws: An error reading a file, or as ``insert(_:)`` throws.
        public func insert(_ snapshot: Snapshot, assets: [String: URL]) throws {
            checkRunning()
            guard let json: String = snapshot.json, !assets.isEmpty else { return try insert(snapshot) }
            guard case .object(var fields) = try JSONRepresentation(parsing: json) else { return try insert(snapshot) }
            for (key, url): (String, URL) in assets {
                let data: Data = try Data(contentsOf: url, options: .alwaysMapped)
                let name: String = data.assetName
                context.files.withLock { (files: inout [String: Data]) -> Void in files[name] = data }
                if let index: Int = fields.firstIndex(where: { $0.key == key }) {
                    fields[index].value = .string(name)
                } else {
                    fields.append((key: key, value: .string(name)))
                }
            }
            try insert(Snapshot(type: snapshot.type, id: snapshot.id, json: JSONRepresentation.object(fields).description, tag: snapshot.tag))
        }

        /// The server saved `snapshot`, an upload, as the version `tag` names.
        /// - Throws: A ``DatabaseError`` for a type that is not a valid table name, or when this transaction already
        ///   holds a download of the record, which the answer would replace: save downloads and answers apart.
        public func insert(_ snapshot: Snapshot, tag: Data) throws {
            checkRunning()
            try context.insert(uploaded: row(snapshot), tag: tag, type: snapshot.type)
        }

        /// The server refused `snapshot`, an upload, for `failure`: the row is stamped and waits for the app.
        /// - Throws: A ``DatabaseError`` for a type that is not a valid table name.
        public func insert(_ snapshot: Snapshot, failure: Database.Failure) throws {
            checkRunning()
            try context.insert(failure: failure, uploaded: row(snapshot), type: snapshot.type)
        }

        /// The server did not save `snapshot`, an upload, because its ``Snapshot/tag`` is no longer the live version:
        /// the next fetch brings that version, it merges with the change, and the change is pending again.
        /// - Throws: A ``DatabaseError`` for a type that is not a valid table name.
        public func insert(conflicted snapshot: Snapshot) throws {
            checkRunning()
            try context.insert(conflicted: row(snapshot), type: snapshot.type)
        }

        /// The server's bookmark in its feed of changes, saved with this transaction's records; nil forgets it, so the
        /// next fetch starts from the beginning.
        public func insert(token: Data?) {
            checkRunning()
            context.insert(token: token)
        }

        /// The row an answer to `snapshot` names: its id and the upload handed out.
        private func row(_ snapshot: Snapshot) -> Row {
            guard let upload: Row.Upload = snapshot.pending else { preconditionFailure("Answer a snapshot pending(limit:) handed out.") }
            return Row(id: snapshot.id, schema: nil, modified: Date(), upload: upload)
        }
    }

    /// The session ``sync()`` hands the server, over the database's own context for the server's changes.
    var session: Session {
        let context: Context = inbox.withLock { (inbox: inout Context?) -> Context in
            if let inbox { return inbox }
            let context: Context = Context(ownedBy: self)
            inbox = context
            return context
        }
        return Session(database: self, context: context)
    }

    /// The database whose ``sync()`` the current task runs, and the number of that run, so a server that calls it
    /// from its own methods throws rather than waiting on itself, while a task they made calls it once the run ends.
    @TaskLocal static var syncing: (database: ObjectIdentifier, run: UInt64)? = nil

    /// Fetches the server's changes, then sends this database's, through its ``SyncableServer``.
    ///
    ///     try await database.sync()
    ///
    /// Calls made while a sync runs share the next one, so ten calls at once sync at most twice, and every call
    /// returns after a sync that began after it was made. The first sync starts the server, and so does the next
    /// after a start throws.
    /// - Throws: What the server threw, or a ``DatabaseError`` when called from the server's own methods. Cancelling
    ///   a caller does not cancel a run that others share.
    public func sync() async throws {
        let run: Task<Void, any Error> = try runs.withLock { (runs: inout Runs) throws -> Task<Void, any Error> in
            if let syncing: (database: ObjectIdentifier, run: UInt64) = Database.syncing, syncing.database == ObjectIdentifier(self), syncing.run == runs.running {
                throw DatabaseError(code: SQLITE_MISUSE, message: "A server called sync() on the database it is syncing, which would wait on itself.")
            }
            if let waiting: Task<Void, any Error> = runs.waiting { return waiting }
            runs.made += 1
            let number: UInt64 = runs.made
            let previous: Task<Void, any Error>? = runs.last
            let run: Task<Void, any Error> = Task { [self] () async throws -> Void in
                _ = await previous?.result
                let starts: Bool = self.runs.withLock { (runs: inout Runs) -> Bool in
                    // Under way: a call from now on waits for the next run.
                    runs.waiting = nil
                    runs.running = number
                    return !runs.started
                }
                defer { self.runs.withLock { (runs: inout Runs) -> Void in runs.running = 0 } }
                let session: Session = self.session
                try await Database.$syncing.withValue((database: ObjectIdentifier(self), run: number)) { () async throws -> Void in
                    if starts {
                        try await server.start(session: session)
                        self.runs.withLock { (runs: inout Runs) -> Void in runs.started = true }
                    }
                    try await server.fetchChanges(into: session)
                    try await server.sendChanges(from: session)
                }
            }
            runs.last = run
            runs.waiting = run
            return run
        }
        try await run.value
    }
}
