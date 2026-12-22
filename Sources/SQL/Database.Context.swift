#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
public import Foundation
import Observation
import Synchronization
import Versioning

extension Database {
    /// A scratchpad of uncommitted changes to a database, as SwiftData's `ModelContext` is to its container.
    ///
    ///     let context: Database.Context = database.mainContext
    ///     context.insert(note)
    ///     let read: Note? = try context.fetch(Note.self, id: note.id)
    ///     try context.save()
    ///
    /// A context keeps its changes as drafts, rows of the same shape as the database's, one table per type, in a
    /// private database in memory, until ``save()`` merges them all into the container in one transaction. The
    /// container's last commit is read under them through its file, attached read-only to the drafts, so a context
    /// never writes the container before it saves and never waits on its writer to read, and one query reads both.
    ///
    /// An app's draft holds its value in `ours`, or ``Database/Row/tombstone`` for a deletion, and in `base` the
    /// container's value it was made from, read when the app first inserted or deleted that id here; nil when the
    /// container had none. A sync adapter receives the server's changes through a context of its own: each
    /// download, deletion, upload confirmation and refusal is written to the drafts as it arrives, with the
    /// server's `tag`, and the change token is kept beside them.
    ///
    ///     let inbox: Database.Context = Database.Context(database)
    ///     for record in page { try inbox.insert(json: record.json, id: record.id, tag: record.tag, type: record.type) }
    ///     inbox.insert(token: page.token)
    ///     try inbox.save()
    ///
    /// Keep the app's changes and the server's in separate contexts: both are kept by id, so a server's change to
    /// a record replaces an app's draft of it in the same context.
    ///
    /// Like `ModelContext`, a context made with ``init(_:)`` keeps its database alive, while the
    /// ``Database/mainContext`` does not: keep the database itself for as long as its main context is used.
    public final class Context: Sendable {
        /// The database the context commits to.
        ///
        /// Unowned: a database owns its main context, so a strong reference back would be a cycle. A context made
        /// with ``init(_:)`` keeps its container alive through `owner` instead.
        unowned let container: Database
        /// The container, held strongly, for a context made with ``init(_:)``; nil for the main context.
        private let owner: Database?
        /// The changes waiting for ``save()``: rows of the same shape as the database's, one table per type, in a
        /// private database in memory, written the moment they arrive and read by ``Database/save(_:)``. The
        /// container's file is attached to it read-only, as `container`.
        ///
        /// An app's draft holds its value in `ours` and the container's value it was made from in `base`, with no
        /// `tag`. A server's change holds its version in `theirs`, nil for a deletion, with its `tag`, and any refusal
        /// in `failure`. The server's answer to an upload holds that ``Database/Row/upload``, with the new `tag` when
        /// it saved, a `failure` when it refused, and neither when the version it named was no longer live. A later
        /// change to a record replaces the earlier one.
        ///
        /// Its connection's `schemas` keep each type the app touched here, inferred once and never registered, so
        /// saving knows the type of each table of app drafts.
        let drafts: Database
        /// The change token waiting for ``save()``: nil when none waits, and `.some(nil)` to forget the saved one.
        let token: Mutex<Data??> = Mutex(nil)
        /// The `@Asset` files a server's downloads name, waiting for ``save()`` to copy them into the container's
        /// folder under its write lock: each file's bytes, mapped, by the name its rows hold.
        let files: Mutex<[String: Data]> = Mutex([:])
        /// For the context a server syncs through, the number of the last ``Database/Session/transaction(_:)``,
        /// held while one runs, so they take turns; and the number of the one running, 0 when none, which its
        /// ``Database/Batch`` checks on every write, so a batch kept past its transaction traps; and the thread running
        /// it, 0 when none, so one begun inside another on that thread throws rather than waiting on itself.
        let transactions: Mutex<UInt64> = Mutex(0)
        let running: Atomic<UInt64> = Atomic(0)
        let runningThread: Atomic<UInt> = Atomic(0)
        /// Tells whoever read through the context, such as a view, that what it read changed: see ``Dependency``.
        let registrar: ObservationRegistrar = ObservationRegistrar()
        /// The key path each dependency is observed through, built once.
        let paths: Mutex<[Dependency: any KeyPath<Database.Context, Int> & Sendable]> = Mutex([:])
        /// A new, empty context for `container`, separate from its ``Database/mainContext``, as
        /// `ModelContext(container)` is: it keeps `container` alive for as long as the context lives.
        ///
        ///     let background: Database.Context = Database.Context(database)
        public convenience init(_ container: Database) {
            self.init(container, owner: container)
        }

        /// A context `container` owns, its main context or the one its server syncs through, so it does not keep
        /// `container` alive.
        convenience init(ownedBy container: Database) {
            self.init(container, owner: nil)
        }

        /// A context for `container`, holding it strongly through `owner` when the context is not its main one.
        private init(_ container: Database, owner: Database?) {
            self.container = container
            self.owner = owner
            do {
                drafts = try Database(path: ":memory:", readOnlyURI: "")
                try drafts.connection.withLock { (drafts: inout Connection) throws -> Void in
                    guard let handle: OpaquePointer = drafts.handle else { throw DatabaseError.closed }
                    drafts.isDrafts = true
                    drafts.assetsDirectory = container.assetsDirectory
                    // Drafts live only as long as the context, so they need no journal to roll back to: each write is
                    // one statement, and a save or rollback clears them whole. Only `main`: the container keeps its
                    // own. The rows a list fetch settles live in `temp`, kept in memory too.
                    sqlite3_exec(handle, "PRAGMA main.journal_mode=OFF; PRAGMA temp_store=MEMORY", nil, nil, nil)
                    // The container, read-only: each read sees its last commit, in a snapshot of the write-ahead log,
                    // so it never waits on the container's writer, and the drafts cannot write it by mistake. Every
                    // statement on the drafts names `main.`, `temp.` or `container.` for that reason.
                    let uri: String = container.readOnlyURI.replacingOccurrences(of: "'", with: "''")
                    let attached: Int32 = sqlite3_exec(handle, "ATTACH DATABASE '\(uri)' AS container", nil, nil, nil)
                    guard attached == SQLITE_OK else { throw DatabaseError(code: attached, handle: handle) }
                }
            } catch {
                preconditionFailure("A context could not open its drafts: \(error)")
            }
        }
    }

    /// The database's own context: the same context on every access, as `ModelContainer.mainContext` is.
    ///
    ///     let context: Database.Context = database.mainContext
    ///
    /// The database owns it, and it does not keep the database alive, so `try Database().mainContext` is a context
    /// whose database is already gone, and using it traps. Keep the database, as an app does for its whole launch;
    /// for a context that keeps its own database alive, such as in a test or background work, use
    /// ``Context/init(_:)``.
    public var mainContext: Context {
        main.withLock { (main: inout Context?) -> Context in
            if let main { return main }
            // Created on first use.
            let context: Context = Context(ownedBy: self)
            main = context
            return context
        }
    }
}

extension Database.Context {
    /// Throws ``DatabaseError/closed`` once the container is closed, checked before every operation that reads it.
    func requireOpen() throws {
        guard container.isOpen else { throw DatabaseError.closed }
    }

    /// Throws unless `table` is safe to write between double quotes in SQL and is not one SQLite or this database
    /// reserves (`sqlite_…` and `_…`), for a name that comes from outside the app, such as from a server.
    func validate(_ table: String) throws {
        // Byte by byte, as this runs for every record a server sends.
        let bytes: String.UTF8View = table.utf8
        // "sqlite_" in any case: each letter matches itself or, with the 0x20 bit cleared, its capital.
        let reserved: Bool = bytes.count >= 7 && zip(bytes, "sqlite_".utf8).allSatisfy { (pair: (byte: UInt8, lower: UInt8)) -> Bool in
            pair.byte == pair.lower || (pair.lower >= 0x61 && pair.byte == pair.lower & ~0x20)
        }
        guard let first: UInt8 = bytes.first, first != 0x5F, !reserved, !bytes.contains(0x22), !bytes.contains(0) else {
            throw DatabaseError(code: SQLITE_MISUSE, message: "\"\(table)\" is not a valid table name.")
        }
    }

    // MARK: Saving

    /// Merges every draft and token waiting in the context into its container in one transaction, then clears them.
    /// Saving a context with nothing waiting does nothing.
    ///
    ///     try context.save()
    ///
    /// An app's draft is merged over the container's row from its `base`, the draft winning each conflict, so an edit
    /// made here and a change that reached the container since, such as a download, both survive; a draft that
    /// changes nothing writes nothing. Its type is registered on the container first. The server's changes merge as
    /// ``Database/save(_:)`` describes.
    ///
    /// The save is all or nothing: if any draft fails, nothing is written, the error is thrown, and every draft still
    /// waits, so the caller can retry or drop the context. An app's draft whose merge fails, such as a deletion here
    /// of a value changed since, is stamped with the ``Database/Failure``, for the app to resolve by inserting or
    /// deleting again.
    public func save() throws {
        try requireOpen()
        let hadChanges: Bool = drafts.connection.withLock { (drafts: inout Database.Connection) -> Bool in !drafts.changed.isEmpty }
        try container.save(self)
        // What the drafts showed is now committed, which tells their readers; only whether any wait is new.
        if hadChanges {
            drafts.connection.withLock { (drafts: inout Database.Connection) -> Void in drafts.move([.drafts]) }
            notify([.drafts])
        }
    }

    /// Brings the server's changes, and sends the database's, through its ``Database/sync()``: what a list's
    /// pull to refresh calls. A sync already running is joined.
    ///
    ///     List(notes) { … }
    ///         .refreshable { try? await context.refresh() }
    ///
    /// Drafts are neither saved nor dropped: a context reads the database's last commit under them, so it shows what
    /// arrived at once, and each draft merges with it when it saves.
    /// - Throws: What ``Database/sync()`` throws.
    public func refresh() async throws {
        try requireOpen()
        try await container.sync()
    }

    /// Drops every draft and token waiting in the context, as `ModelContext.rollback()` does: what a sync adapter
    /// calls when a batch fails partway, so the context can take the next one.
    ///
    /// The drafts are in memory, so this works on a closed database too.
    public func rollback() {
        let dropped: [Dependency] = drafts.connection.withLock { (drafts: inout Database.Connection) -> [Dependency] in
            // Each table that held drafts shows the container's values again.
            let dropped: [Dependency] = drafts.changed.isEmpty ? [] : drafts.changed.map(Dependency.table) + [.drafts]
            drafts.removeAll()
            drafts.move(dropped)
            token.withLock { (token: inout Data??) -> Void in token = nil }
            files.withLock { (files: inout [String: Data]) -> Void in files = [:] }
            return dropped
        }
        notify(dropped)
    }

    // MARK: The app's changes

    /// Keeps `value` as a draft, to merge into the container on ``save()``, replacing any draft with its id.
    ///
    ///     context.insert(note)
    ///
    /// The first insert or delete of an id here reads the container's value for it and keeps it as the draft's
    /// `base`, so saving knows what the app changed. That read only reads, from the container's last commit through
    /// its file attached read-only, so it never writes and never waits on a sync's transaction on another thread; a
    /// merge the server left waiting there is settled in memory first, so the draft starts from what ``fetch(_:id:)``
    /// shows. Later inserts change only the draft's value. Over a failure a save stamped on the draft, an insert is
    /// the app's answer to it: the draft is made from the container's value again, so the app's choice saves.
    ///
    /// A value fetched before the first insert carries no revision. Inserting it replaces all its
    /// encoded fields, including changes another context committed between that fetch and insert.
    ///
    /// It never throws, as SwiftData's does not: it writes only the drafts, in memory. A value or id that cannot
    /// encode, a type with no schema, or a closed or failing container is a programmer error and traps.
    public func insert<T: Codable & Identifiable & SendableMetatype>(_ value: T) where T.ID: Encodable {
        precondition(container.isOpen, "The database is closed.")
        let ours: Data
        do {
            ours = try JSONBEncoder().encode(value)
        } catch {
            preconditionFailure("A \(T.self) cannot be stored: \(error)")
        }
        insert(ours: ours, id: Database.Row.ID(key: value.id, of: T.self), as: T.self)
    }

    /// Keeps the deletion of the value of `type` with `id` as a draft, a ``Database/Row/tombstone``, to merge into the
    /// container on ``save()``, as ``insert(_:)`` keeps a value.
    ///
    ///     context.delete(Note.self, id: note.id)
    ///
    /// Deleting what the container does not have saves as nothing, as does deleting a value inserted here and never
    /// saved. It never throws, as ``insert(_:)`` does not, and traps as it does.
    public func delete<T: Codable & Identifiable & SendableMetatype>(_ type: T.Type, id: T.ID) where T.ID: Encodable {
        precondition(container.isOpen, "The database is closed.")
        let key: Database.Row.ID = Database.Row.ID(key: id, of: type)
        insert(ours: Database.Row.tombstone, id: key, as: type)
    }

    /// The value of `type` with `id` as the app sees it through this context: its draft when it has one, otherwise
    /// the container's, or nil when absent, deleted, undecodable, or decoded with a different ID.
    ///
    ///     let note: Note? = try context.fetch(Note.self, id: id)
    ///
    /// The container's row is read as ``insert(_:)`` reads it, from its last commit without waiting or writing, and
    /// settled as `type` in memory.
    ///
    /// Fetching never checks out a record. Once inserted or deleted, that ID shows only its draft
    /// until save or rollback. Other IDs continue to follow the container's latest commit.
    ///
    /// A type with no schema, or an id that cannot encode, is a programmer error and traps.
    /// - Throws: A database error reading the container or draft.
    public func fetch<T: Codable & Identifiable & SendableMetatype>(_ type: T.Type, id: T.ID) throws -> T? where T.ID: Encodable {
        try requireOpen()
        let key: Database.Row.ID = Database.Row.ID(key: id, of: type)
        observe(.row(Database.tableName(for: type), id: key))
        let decoded: T? = try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> T? in
            let schema: Database.Schema = drafts.draftSchema(for: type)

            if drafts.changed.contains(schema.table), let draft = try drafts.fetch(id: key, in: schema.table) {
                return try? draft.decode(type)
            }
            // Only committed rows can have a pending server merge. Settle a copy without taking
            // the writer lock or checking the result out as an edit.
            guard let stored: Database.Row = try drafts.fetch(id: key, in: schema.table, of: "container") else { return nil }
            return stored.read(type, using: schema)
        }
        // A mismatched server envelope must never return another ID.
        return decoded?.id == id ? decoded : nil
    }

    /// Why the value of `type` with `id` is stuck, as the app sees it through this context, or nil when it is not: the
    /// failure a save stamped on its draft, otherwise the container's, such as ``Database/Failure/deletedOnServer``
    /// after the server deleted a value edited here, or a refusal of its upload.
    ///
    ///     if let failure: Database.Failure = try context.failure(of: Note.self, id: note.id) { /* show it beside the note */ }
    ///
    /// The app resolves one by inserting or deleting the value again, which saves its choice. The container's row is
    /// read as ``fetch(_:id:)`` reads it, from its last commit, with a merge the server left waiting settled in
    /// memory, so a merge that would fail shows its failure before anything saves it.
    ///
    /// A type with no schema, or an id that cannot encode, is a programmer error and traps.
    /// - Throws: A database error reading the container or draft.
    public func failure<T: Codable & Identifiable & SendableMetatype>(of type: T.Type, id: T.ID) throws -> Database.Failure? where T.ID: Encodable {
        try requireOpen()
        let key: Database.Row.ID = Database.Row.ID(key: id, of: type)
        observe(.row(Database.tableName(for: type), id: key))
        return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Database.Failure? in
            let schema: Database.Schema = drafts.draftSchema(for: type)
            if drafts.changed.contains(schema.table), let failure: Database.Failure = try drafts.fetch(id: key, in: schema.table)?.failure {
                return failure
            }
            return try drafts.fetch(id: key, in: schema.table, of: "container")?.resolved(using: schema).failure
        }
    }

    /// The values of `type` the app sees through this context, those `predicate` selects or all, sorted by `sort`,
    /// at most `limit`: each draft's value where it has one, otherwise the container's, as ``fetch(_:id:)`` reads one.
    /// A deletion, or a value that does not decode, is never returned.
    ///
    ///     let firstPage: [Note] = try context.fetch(Note.self, where: #Predicate { $0.rank > 2 }, sortedBy: [SortDescriptor(\.title)], limit: 50)
    ///
    /// SQLite filters and sorts drafts together with the last commit. Unreadable rows
    /// are skipped and do not consume the limit. Values that sort the same come in the order
    /// SQLite keeps their ids: numbers by value, a `UUID` by its bytes, other text by its UTF-8 bytes, which is not
    /// always `String`'s order for text beyond ASCII; without `sort`, in no set order. The container is read in one snapshot, through its file attached
    /// read-only, so the query never waits on its writer, as ``fetch(_:id:)`` does not.
    ///
    /// Lists and counts reuse pending server merges in memory until the container commits. Drafts take priority.
    ///
    /// The second fetch of a shape in a launch, the same stored values tested for equality, the same sort, and with
    /// no sort the same ordered value, builds the container an index for it first, when the writer is free: the
    /// values tested, then the sort. From then on, in this launch and later ones, SQLite searches the index for the
    /// rows the predicate selects, and reads a sorted page in order, stopping at `limit`. A table keeps at most six,
    /// and one no fetch has asked for in a launch gives way to a new shape.
    /// - Throws: A ``DatabaseError`` when SQLite cannot run `predicate` or a descriptor of `sort` exactly as Swift
    ///   does, such as one that reads a computed property or sorts by an enum, or when `limit` is negative, before
    ///   anything is read; a database error reading; or an error decoding a version being merged.
    public func fetch<T: Codable & Identifiable & SendableMetatype>(
        _ type: T.Type, where predicate: Predicate<T>? = nil, sortedBy sort: [SortDescriptor<T>] = [], limit: Int? = nil
    ) throws -> [T] where T.ID: Encodable {
        try requireOpen()
        // SQLite reads a negative limit as none, where `prefix(_:)` traps: neither is what a caller meant.
        if let limit, limit < 0 {
            throw DatabaseError(code: SQLITE_MISUSE, message: "A fetch of \(T.self) asked for a negative limit, \(limit).")
        }
        // Translated before the drafts' lock, so a predicate SQLite cannot run throws without waiting.
        let condition: PredicateSQL? = try predicate.map { (predicate: Predicate<T>) throws -> PredicateSQL in try PredicateSQL(predicate, on: Database.Connection.document) }
        let order: [String] = try sort.map { (descriptor: SortDescriptor<T>) throws -> String in
            guard let term: String = descriptor.sql(on: Database.Connection.document) else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "A SortDescriptor<\(T.self)> sorts by a value SQLite cannot order as Swift does, such as a computed property or an enum.")
            }
            return term
        }
        // The index this shape reads through: the values it tests for equality, then its sort and the id that breaks
        // its ties, so SQLite reads the page in order and stops at its limit, or without a sort the first value it
        // orders. Built by the container on the second fetch of the shape, before the drafts' lock, as the container's
        // lock is never taken under it.
        var columns: [String] = condition?.equalities ?? []
        if !order.isEmpty {
            // Ascending is an index's own order, so a lookup of the same value finds this index by its name.
            columns += order.map { (term: String) -> String in term.hasSuffix(" ASC") ? String(term.dropLast(4)) : term } + ["id"]
        } else if let ordering: String = condition?.orderings.first {
            columns.append(ordering)
        }
        container.index(columns, on: Database.tableName(for: type))
        // What the list depends on: its table, the keys its predicate and sort read, and every related table.
        var keys: Set<String>? = condition.map { (condition: PredicateSQL) -> Set<String>? in condition.keys } ?? []
        for descriptor: SortDescriptor<T> in sort {
            guard let keyPath = descriptor.keyPath, case .key(let key)? = JSONRepresentation.Path(keyPath: keyPath)?.first else {
                keys = nil
                break
            }
            keys?.insert(key)
        }
        observe(.table(Database.tableName(for: type)))
        for related in condition?.related ?? [] { observe(.table(Database.tableName(for: related))) }
        return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> [T] in
            // One snapshot of the container for server merges and the query, so both read the same commit.
            try drafts.snapshot { (drafts: inout Database.Connection) throws -> [T] in
                for related in condition?.related ?? [] { drafts.watch(nil, in: try update(related, drafts: &drafts)) }
                let table: String = try update(type, drafts: &drafts)
                drafts.watch(keys, in: table)
                return try drafts.fetch(type, in: table, where: condition, orderedBy: order, limit: limit)
            }
        }
    }

    /// Counts matching rows in SQL without decoding them. Unreadable rows count,
    /// so this can exceed the number of values returned by an unlimited fetch.
    ///
    ///     let open: Int = try context.fetchCount(Note.self, where: #Predicate { !$0.isDone })
    ///
    /// The second count of a shape in a launch builds the index it reads through, as a list fetch does: the values it
    /// tests for equality, then the first value it orders. A list fetch's index that begins with those serves it.
    /// - Throws: A ``DatabaseError`` when SQLite cannot run `predicate` exactly as Swift does, before anything is
    ///   read; a database error reading; or an error decoding a version being merged.
    public func fetchCount<T: Codable & Identifiable & SendableMetatype>(_ type: T.Type, where predicate: Predicate<T>? = nil) throws -> Int where T.ID: Encodable {
        try requireOpen()
        // As in `fetch(_:where:sortedBy:limit:)`.
        let condition: PredicateSQL? = try predicate.map { (predicate: Predicate<T>) throws -> PredicateSQL in try PredicateSQL(predicate, on: Database.Connection.document) }
        container.index((condition?.equalities ?? []) + (condition?.orderings.prefix(1) ?? []), on: Database.tableName(for: type))
        // As in `fetch(_:where:sortedBy:limit:)`.
        let keys: Set<String>? = condition.map { (condition: PredicateSQL) -> Set<String>? in condition.keys } ?? []
        observe(.table(Database.tableName(for: type)))
        for related in condition?.related ?? [] { observe(.table(Database.tableName(for: related))) }
        return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Int in
            try drafts.snapshot { (drafts: inout Database.Connection) throws -> Int in
                for related in condition?.related ?? [] { drafts.watch(nil, in: try update(related, drafts: &drafts)) }
                let table: String = try update(type, drafts: &drafts)
                drafts.watch(keys, in: table)
                return try drafts.count(in: table, where: condition)
            }
        }
    }

    /// The table of `type`, with the container's rows waiting to merge settled for a list fetch, again only when the
    /// container committed since: the drafts are read by the query itself, so they never call for settling.
    func update<T: Codable & SendableMetatype>(_ type: T.Type, drafts: inout Database.Connection) throws -> String {
        let schema: Database.Schema = drafts.draftSchema(for: type)
        let table: String = schema.table
        let version: Int64 = try drafts.dataVersion(of: "container")
        if drafts.checked[table] != version {
            try drafts.settle(schema)
            drafts.checked[table] = version
        }
        return table
    }

    /// Keeps `ours`, a value of `type` or a ``Database/Row/tombstone``, as the draft for `id`: the one write behind
    /// ``insert(_:)`` and ``delete(_:id:)``. The first touch of `id` keeps the container's value as `base`.
    private func insert<T: Codable & SendableMetatype>(ours: Data, id: Database.Row.ID, as type: T.Type) {
        let changes: [Dependency] = drafts.connection.withLock { (drafts: inout Database.Connection) -> [Dependency] in
            do {
                // As in `fetch(_:id:)`.
                let schema: Database.Schema = drafts.draftSchema(for: type)
                let table: String = schema.table
                let now: Date = Date()
                let new: Data? = ours == Database.Row.tombstone ? nil : ours
                // Who hears of the draft: readers of the value, of whether anything is unsaved when this is the first
                // draft, and of the table's lists when it changes what they return.
                var changes: [Dependency] = drafts.changed.isEmpty ? [.row(table, id: id), .drafts] : [.row(table, id: id)]
                // A draft already kept: only its value changes, in one statement. A table with no drafts holds none.
                if drafts.changed.contains(table) {
                    // What it showed, read only when a list here may change with it.
                    let old: Data?? = drafts.watched[table] == nil ? .none : .some(try drafts.fetch(id: id, in: table)?.value)
                    if try drafts.update(ours: ours, modified: now, id: id, in: table) {
                        if let old, try drafts.changesLists(of: table, from: old, to: new) { changes.append(.table(table)) }
                        drafts.move(changes)
                        return changes
                    }
                }
                // Capture resolved bytes, including any fields the app's decoder did not consume.
                let stored: Database.Row? = try drafts.fetch(id: id, in: table, of: "container")?.resolved(using: schema)
                let draft: Database.Row = Database.Row(id: id, schema: stored?.value == nil ? nil : stored?.schema, modified: now, ours: ours, base: stored?.value)
                try drafts.insert(draft, into: table)
                if try drafts.changesLists(of: table, from: stored?.value, to: new) { changes.append(.table(table)) }
                drafts.move(changes)
                return changes
            } catch {
                // The drafts live in memory, and the container is read without a lock to wait on: only a closed or
                // failing database, or running out of memory, fails them.
                preconditionFailure("A context could not keep a draft: \(error)")
            }
        }
        notify(changes)
    }

    // MARK: Receiving from a server

    /// Receives the server's version of the record with `id` in `type`'s table, as JSON, with the server's `tag`,
    /// such as an ETag or `CKRecord` system fields, sent back with the next upload. It is written to the drafts now,
    /// as JSONB converted without a type so no field is dropped, in `theirs`. On save it merges with any edit made
    /// here, now if its type is registered, otherwise once it is.
    ///
    ///     try context.insert(json: text, id: .string(recordName), tag: systemFields, type: "Person")
    ///
    /// `type` is a type's name as ``Database/tableName(for:)`` writes it, and `id` the value's id as JSON, the form
    /// rows keep: `.number("42")` for an `Int`, `.string(…)` for a `UUID`.
    /// - Throws: `DecodingError` when `json` is not JSON, or a ``DatabaseError`` for a table name that is empty,
    ///   holds a double quote, or begins with `sqlite_` or `_`.
    func insert(json: String, id: Database.Row.ID, tag: Data, type: String) throws {
        try requireOpen()
        try validate(type)
        let draft: Database.Row = Database.Row(id: id, schema: nil, modified: Date(), theirs: try JSONBEncoder().encode(parsing: json), tag: tag)
        try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Void in
            try drafts.insert(draft, into: type)
            drafts.downloaded.insert(type)
        }
    }

    /// Receives the server's deletion of the record with `id` in `type`'s table, with the server's `tag`. On save a
    /// row with no edit here, or one deleted here too, is removed, and an edit made here merges against the deletion,
    /// which stamps ``Database/Failure/deletedOnServer`` so the app can restore it or let it go.
    /// - Throws: A ``DatabaseError`` for a table name that is empty, holds a double quote, or begins with `sqlite_` or `_`.
    func delete(id: Database.Row.ID, tag: Data, type: String) throws {
        try requireOpen()
        try validate(type)
        let draft: Database.Row = Database.Row(id: id, schema: nil, modified: Date(), tag: tag)
        try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Void in
            try drafts.insert(draft, into: type)
            drafts.downloaded.insert(type)
        }
    }

    /// Receives the server's answer that it saved `row`'s upload, as ``fetchPending(type:limit:)`` handed it out,
    /// as the version `tag` names. On save the row is in sync, unless the app changed it again while the upload ran:
    /// that change was made from what was sent, so it waits to upload with nothing to merge. A server version that
    /// arrived while the upload was in flight came after what was sent, so it merges with that change from what was
    /// sent.
    ///
    /// An answer to an upload no longer in flight, such as the answer to a send repeated after a lost one, was
    /// already received, and changes nothing.
    /// - Throws: A ``DatabaseError`` for a table name that is empty, holds a double quote, or begins with `sqlite_` or `_`.
    func insert(uploaded row: Database.Row, tag: Data, type: String) throws {
        try answer(row, tag: tag, type: type)
    }

    /// Receives the server's refusal of `row`'s upload, as ``fetchPending(type:limit:)`` handed it out, as `failure`.
    /// On save the stored row is stamped, so it stops uploading until the app resolves it, unless the app changed it
    /// since it was sent: that change was not refused, and uploads next. A missing row is left alone.
    /// - Throws: A ``DatabaseError`` for a table name that is empty, holds a double quote, or begins with `sqlite_` or `_`.
    func insert(failure: Database.Failure, uploaded row: Database.Row, type: String) throws {
        try answer(row, failure: failure, type: type)
    }

    /// Receives the server's answer that it did not save `row`'s upload, as ``fetchPending(type:limit:)`` handed it
    /// out, because the version the upload named is no longer its live one. On save the upload is no longer in
    /// flight: a server version that arrived meanwhile merges with the change now, and otherwise the next pull
    /// brings the version to merge with, before the change uploads again.
    /// - Throws: A ``DatabaseError`` for a table name that is empty, holds a double quote, or begins with `sqlite_` or `_`.
    func insert(conflicted row: Database.Row, type: String) throws {
        try answer(row, type: type)
    }

    /// Keeps the server's answer to `row`'s upload as a draft holding the upload: saved under `tag`, refused with
    /// `failure`, or neither for a conflict. It replaces any change to the record already waiting in this context,
    /// so save a page of downloads before receiving answers in the same context.
    private func answer(_ row: Database.Row, tag: Data? = nil, failure: Database.Failure? = nil, type: String) throws {
        try requireOpen()
        try validate(type)
        guard let upload: Database.Row.Upload = row.upload else {
            preconditionFailure("Answer an upload that fetchPending(type:limit:) handed out.")
        }
        let draft: Database.Row = Database.Row(id: row.id, schema: nil, modified: Date(), failure: failure, tag: tag, upload: upload)
        try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Void in
            // The answer would replace a download of the record waiting here, and the download would be lost while the
            // token saved with it moves past it.
            if drafts.downloaded.contains(type), let waiting: Database.Row = try drafts.fetch(id: row.id, in: type), waiting.upload == nil {
                throw DatabaseError(code: SQLITE_MISUSE, message: "An answer to the upload of \(row.id) in \(type) would replace its download in the same transaction: save the page of downloads first.")
            }
            try drafts.insert(draft, into: type)
        }
    }

    /// Receives `token`, the server's bookmark in its feed of changes, or its loss when nil, as when CloudKit answers
    /// `changeTokenExpired`. On save it is kept in the same transaction as the changes it ends.
    /// On a closed database it is kept until the save throws.
    func insert(token: Data?) {
        // `.some`, so a nil token is kept as a forgetting rather than as nothing waiting.
        self.token.withLock { (waiting: inout Data??) -> Void in waiting = .some(token) }
    }
}
