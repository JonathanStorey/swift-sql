#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
public import Foundation
import Synchronization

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
        /// in `failure`. An upload's confirmation holds what was sent in `ours` instead, with the new `tag`. A later
        /// change to a record replaces the earlier one, and a refusal is stamped on whatever waits.
        ///
        /// Its connection's `schemas` keep each type the app touched here, inferred once and never registered, so
        /// saving knows the type of each table of app drafts.
        let drafts: Database
        /// The change tokens waiting for ``save()``, keyed by zone, `""` for none; a nil token forgets that zone's.
        let tokens: Mutex<[String: Data?]> = Mutex([:])
        /// The container's `data_version` when each table's drafts were last brought up to date for a list fetch,
        /// keyed by table: while it stays the same, no commit has moved a value a draft was made from, and the rows
        /// settled for the query still stand. Read and written only under the drafts' lock.
        private let checked: Mutex<[String: Int64]> = Mutex([:])

        /// A new, empty context for `container`, separate from its ``Database/mainContext``, as
        /// `ModelContext(container)` is: it keeps `container` alive for as long as the context lives.
        ///
        ///     let background: Database.Context = Database.Context(database)
        public convenience init(_ container: Database) {
            self.init(container, owner: container)
        }

        /// The main context of `container`, which `container` owns, so it does not keep `container` alive.
        convenience init(mainOf container: Database) {
            self.init(container, owner: nil)
        }

        /// A context for `container`, holding it strongly through `owner` when the context is not its main one.
        private init(_ container: Database, owner: Database?) {
            self.container = container
            self.owner = owner
            let drafts: Database
            do {
                drafts = try Database(path: ":memory:", readOnlyURI: "")
            } catch {
                // A database in memory fails to open only when memory runs out.
                preconditionFailure("A context could not open its drafts: \(error)")
            }
            drafts.connection.withLock { (drafts: inout Connection) -> Void in
                // Drafts live only as long as the context, so they need no journal to roll back to: each write is one
                // statement, and a save or rollback clears them whole. Only `main`: the container keeps its own. The
                // rows a list fetch settles live in `temp`, kept in memory too.
                _ = sqlite3_exec(drafts.handle, "PRAGMA main.journal_mode=OFF; PRAGMA temp_store=MEMORY", nil, nil, nil)
                // The container, read-only: each read sees its last commit, in a snapshot of the write-ahead log, so
                // it never waits on the container's writer, and the drafts cannot write it by mistake. Every
                // statement on the drafts names `main.`, `temp.` or `container.` for that reason.
                let uri: String = container.readOnlyURI.replacingOccurrences(of: "'", with: "''")
                let attached: Int32 = sqlite3_exec(drafts.handle, "ATTACH DATABASE '\(uri)' AS container", nil, nil, nil)
                // The container is open, so its file or shared memory is there to attach, unless it was deleted.
                precondition(attached == SQLITE_OK, "A context could not attach its container: \(String(cString: sqlite3_errmsg(drafts.handle)))")
            }
            self.drafts = drafts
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
            let context: Context = Context(mainOf: self)
            main = context
            return context
        }
    }
}

extension Database.Context {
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
        try container.save(self)
    }

    /// Drops every draft and token waiting in the context, as `ModelContext.rollback()` does: what a sync adapter
    /// calls when a batch fails partway, so the context can take the next one.
    public func rollback() {
        do {
            try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Void in try drafts.removeAll() }
        } catch {
            // Clearing tables in memory fails only when the drafts are closed or memory runs out.
            preconditionFailure("A context could not clear its drafts: \(error)")
        }
        tokens.withLock { (tokens: inout [String: Data?]) -> Void in tokens = [:] }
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
    /// It never throws, as SwiftData's does not: it writes only the drafts, in memory. A value or id that cannot
    /// encode, a type with no schema, or a closed or failing container is a programmer error and traps.
    public func insert<T: Codable & Identifiable & SendableMetatype>(_ value: T) where T.ID: Encodable {
        let id: Database.Row.ID
        let ours: Data
        do {
            id = try Database.Row.ID(id: value.id)
            ours = try JSONBEncoder().encode(value)
        } catch {
            preconditionFailure("A \(T.self) or its id cannot be stored: \(error)")
        }
        insert(ours: ours, id: id, as: T.self)
    }

    /// Keeps the deletion of the value of `type` with `id` as a draft, a ``Database/Row/tombstone``, to merge into the
    /// container on ``save()``, as ``insert(_:)`` keeps a value.
    ///
    ///     context.delete(Note.self, id: note.id)
    ///
    /// Deleting what the container does not have saves as nothing, as does deleting a value inserted here and never
    /// saved. It never throws, as ``insert(_:)`` does not, and traps as it does.
    public func delete<T: Codable & Identifiable & SendableMetatype>(_ type: T.Type, id: T.ID) where T.ID: Encodable {
        let key: Database.Row.ID
        do {
            key = try Database.Row.ID(id: id)
        } catch {
            preconditionFailure("The id of \(type) cannot be stored: \(error)")
        }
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
    /// A draft is rebased as it is read, when the container's value moved since its `base`, such as by a download:
    /// the draft is merged with the container's value from `base`, as ``save()`` will merge it, the draft winning each
    /// conflict; the merge becomes the draft, and the container's value its new `base`. Only a fetch rebases: an
    /// insert keeps the `base` the app's value came from, the one its last fetch showed. So the app reads its own edits over
    /// the newest values, and a struct it read before still saves as the changes it made. A merge that fails, such as
    /// a deletion here of a value edited there, is stamped on the draft, which keeps its value; ``save()`` meets the
    /// same failure until the app inserts or deletes again, which settles it as the app chooses.
    ///
    /// A type with no schema, or an id that cannot encode, is a programmer error and traps.
    /// - Throws: A database error reading the container or writing the draft, or an error decoding a version being
    ///   merged.
    public func fetch<T: Codable & Identifiable & SendableMetatype>(_ type: T.Type, id: T.ID) throws -> T? where T.ID: Encodable {
        let key: Database.Row.ID
        do {
            key = try Database.Row.ID(id: id)
        } catch {
            preconditionFailure("The id of \(type) cannot be stored: \(error)")
        }
        let decoded = try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> T? in
            // Registering on the drafts settles nothing: a type registers before its first draft is written, and the
            // drafts never run a transaction, whose rollback would forget it.
            let schema: Database.Schema = try drafts.schema(for: type)

            // The container's row, read before the draft so both come from the same moment, settled in memory and
            // never written. Read through the container's file, attached read-only, so it never waits on the
            // container's writer: a sync's transaction on another thread goes on while the app reads.
            var stored: Database.Row? = try drafts.fetch(id: key, in: schema.table, of: "container")
            // A table with no drafts is not read for one.
            guard drafts.changed.contains(schema.table), var draft: Database.Row = try drafts.fetch(id: key, in: schema.table) else {
                // No draft: the container's value, decoded straight away when it is settled.
                return stored?.reconcile(as: type, using: schema)
            }
            try rebase(&draft, onto: stored, as: type, using: schema, drafts: &drafts)
            guard let value: Data = draft.value else { return nil }
            return try? JSONBDecoder().decode(type, from: value)
        }
        // A legacy truncated key or a mismatched server envelope must never return another ID.
        return decoded?.id == id ? decoded : nil
    }

    /// The values of `type` the app sees through this context, those `predicate` selects or all, sorted by `sort`,
    /// at most `limit`: each draft's value where it has one, otherwise the container's, as ``fetch(_:id:)`` reads one.
    /// A deletion, or a value that does not decode, is never returned.
    ///
    ///     let firstPage: [Note] = try context.fetch(Note.self, where: #Predicate { $0.rank > 2 }, sortedBy: [SortDescriptor(\.title)], limit: 50)
    ///
    /// SQLite filters, sorts and limits the drafts and the container's last commit together, in one query, so the
    /// container's rows are never all decoded: only the ones returned. Values that sort the same come in the order
    /// SQLite keeps their ids: numbers by value, a `UUID` by its bytes, other text by its UTF-8 bytes, which is not
    /// always `String`'s order for text beyond ASCII; without `sort`, in no set order. The container is read in one snapshot, through its file attached
    /// read-only, so the query never waits on its writer, as ``fetch(_:id:)`` does not.
    ///
    /// Before the query, as ``fetch(_:id:)`` does for one value, each draft made from a value the container has moved
    /// on from is rebased onto it, and each of the container's rows waiting for a merge is settled in memory. Both
    /// happen only when a commit has reached the container since this context last did it for `type`, so a fetch
    /// over an unchanged container goes straight to the query.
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
        return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> [T] in
            // One snapshot of the container for the drafts' rebase and the query, so both read the same commit.
            try drafts.snapshot { (drafts: inout Database.Connection) throws -> [T] in
                let table: String = try update(type, drafts: &drafts)
                return try drafts.fetch(type, in: table, where: condition, orderedBy: order, limit: limit)
            }
        }
    }

    /// How many values of `type` the app sees through this context, those `predicate` selects or all, as
    /// ``fetch(_:where:sortedBy:limit:)`` would list them, as SwiftData's `fetchCount(_:)` counts: SQLite counts, and
    /// nothing is decoded, so a badge's count reads no value. A stored value that would not decode is counted.
    ///
    ///     let open: Int = try context.fetchCount(Note.self, where: #Predicate { !$0.isDone })
    ///
    /// The second count of a shape in a launch builds the index it reads through, as a list fetch does: the values it
    /// tests for equality, then the first value it orders. A list fetch's index that begins with those serves it.
    /// - Throws: A ``DatabaseError`` when SQLite cannot run `predicate` exactly as Swift does, before anything is
    ///   read; a database error reading; or an error decoding a version being merged.
    public func fetchCount<T: Codable & Identifiable & SendableMetatype>(_ type: T.Type, where predicate: Predicate<T>? = nil) throws -> Int where T.ID: Encodable {
        // As in `fetch(_:where:sortedBy:limit:)`.
        let condition: PredicateSQL? = try predicate.map { (predicate: Predicate<T>) throws -> PredicateSQL in try PredicateSQL(predicate, on: Database.Connection.document) }
        container.index((condition?.equalities ?? []) + (condition?.orderings.prefix(1) ?? []), on: Database.tableName(for: type))
        return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Int in
            try drafts.snapshot { (drafts: inout Database.Connection) throws -> Int in
                let table: String = try update(type, drafts: &drafts)
                return try drafts.count(in: table, where: condition)
            }
        }
    }

    /// Brings the drafts of `type` up to date for a list fetch or a count, in the snapshot under way on `drafts`, the
    /// context's connection, whose lock the caller holds, and returns the type's table.
    ///
    /// Each of the container's rows waiting for a merge is settled in memory, and each draft made from a value the
    /// container has moved on from is rebased onto it, as ``fetch(_:id:)`` does for one, only when a commit has
    /// reached the container since this context last did it for `type`: otherwise nothing is read.
    private func update<T: Codable & SendableMetatype>(_ type: T.Type, drafts: inout Database.Connection) throws -> String {
        // As in `fetch(_:id:)`.
        let schema: Database.Schema = try drafts.schema(for: type)
        let table: String = schema.table
        let version: Int64 = try drafts.dataVersion(of: "container")
        guard checked.withLock({ (checked: inout [String: Int64]) -> Int64? in checked[table] }) != version else { return table }
        // The container's rows waiting to merge, settled as a fetch by id settles them, so the query reads what
        // `fetch(_:id:)` returns. None, unless a download reached a type not registered yet.
        try drafts.settle(table, as: type, using: schema)
        // The drafts made from a value the container has since moved on from, rebased as `fetch(_:id:)` rebases one,
        // so a predicate and a sort read the app's edits over the newest values. A table with no drafts has none.
        if drafts.changed.contains(table) {
            for var draft: Database.Row in try drafts.fetchStale(in: table) {
                let stored: Database.Row? = try drafts.fetch(id: draft.id, in: table, of: "container")
                try rebase(&draft, onto: stored, as: type, using: schema, drafts: &drafts)
            }
        }
        checked.withLock { (checked: inout [String: Int64]) -> Void in checked[table] = version }
        return table
    }

    /// Rebases `draft` onto `stored`, the container's row for its id, read with it, when the container's value has
    /// moved on from the draft's `base`, such as by a download: the draft is merged with the container's value from
    /// `base`, as ``save()`` will merge it, the draft winning each conflict; the merge becomes the draft, and the
    /// container's value its new `base`, written to the drafts. A merge that fails is stamped on the draft, which keeps
    /// its value. A draft still made from the container's value is left as it is.
    ///
    /// The one rebase behind ``fetch(_:id:)``, ``fetch(_:where:sortedBy:limit:)`` and ``fetchCount(_:where:)``, on
    /// `drafts`, the context's connection, whose lock the caller holds.
    private func rebase<T: Codable & SendableMetatype>(
        _ draft: inout Database.Row, onto stored: Database.Row?, as type: T.Type, using schema: Database.Schema, drafts: inout Database.Connection
    ) throws {
        // A merge the server left waiting is settled in memory first, so `base` is compared with what the app saw.
        var stored: Database.Row? = stored
        if stored?.needsMerge == true { stored?.reconcile(as: type, using: schema) }
        let current: Data? = stored?.value
        guard current != draft.base else { return }
        do {
            // With no row, the container's value is gone, and an empty row stands for it.
            let under: Database.Row = stored ?? Database.Row(id: draft.id, schema: nil, modified: draft.modified)
            // Nil is nothing to write: the draft changes nothing the container does not already hold.
            let merged: Database.Row? = try under.merging(draft, using: schema)
            draft.ours = (merged != nil ? merged?.value : current) ?? Database.Row.tombstone
            draft.base = current
            draft.failure = nil
        } catch let failure as Database.Failure {
            draft.failure = failure
        }
        try drafts.insert(draft, into: schema.table)
    }

    /// Keeps `ours`, a value of `type` or a ``Database/Row/tombstone``, as the draft for `id`: the one write behind
    /// ``insert(_:)`` and ``delete(_:id:)``. The first touch of `id` keeps the container's value as `base`.
    private func insert<T: Codable & SendableMetatype>(ours: Data, id: Database.Row.ID, as type: T.Type) {
        drafts.connection.withLock { (drafts: inout Database.Connection) -> Void in
            do {
                // As in `fetch(_:id:)`.
                let schema: Database.Schema = try drafts.schema(for: type)
                let now: Date = Date()
                // A draft already kept: only its value changes, in one statement. A table with no drafts holds none.
                if drafts.changed.contains(schema.table), try drafts.update(ours: ours, modified: now, id: id, in: schema.table) { return }
                // The first touch, or the app's answer to a failed save: made from the value it now sees, so it is
                // the app's choice that saves, as deleting again over a conflict must. The container's bytes, not a
                // decoded copy, so fields the type lacks are kept; settled in memory only when a merge waits there,
                // as a registered type's rows never do.
                var stored: Database.Row? = try drafts.fetch(id: id, in: schema.table, of: "container")
                if stored?.needsMerge == true { stored?.reconcile(as: type, using: schema) }
                let draft: Database.Row = Database.Row(id: id, schema: schema.id, modified: now, ours: ours, base: stored?.value)
                try drafts.insert(draft, into: schema.table)
            } catch {
                // The drafts live in memory, and the container is read without a lock to wait on: only a closed or
                // failing database, or running out of memory, fails them.
                preconditionFailure("A context could not keep a draft: \(error)")
            }
        }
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
        try validate(type)
        let draft: Database.Row = Database.Row(id: id, schema: nil, modified: Date(), theirs: try JSONBEncoder().encode(parsing: json), tag: tag)
        try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Void in try drafts.insert(draft, into: type) }
    }

    /// Receives the server's deletion of the record with `id` in `type`'s table, with the server's `tag`. On save a
    /// row with no edit here, or one deleted here too, is removed, and an edit made here merges against the deletion,
    /// which stamps ``Database/Failure/deletedOnServer`` so the app can restore it or let it go.
    /// - Throws: A ``DatabaseError`` for a table name that is empty, holds a double quote, or begins with `sqlite_` or `_`.
    func delete(id: Database.Row.ID, tag: Data, type: String) throws {
        try validate(type)
        let draft: Database.Row = Database.Row(id: id, schema: nil, modified: Date(), tag: tag)
        try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Void in try drafts.insert(draft, into: type) }
    }

    /// Receives the server's answer that it saved `row`, as ``fetchPending(type:limit:)`` returned it, under `tag`.
    /// The draft holds what was sent in `ours`, the one server draft that does. On save the row is in sync, unless the
    /// app changed it again while the upload ran: that change was made from what was sent, so it waits to upload
    /// with nothing to merge.
    /// - Throws: A ``DatabaseError`` for a table name that is empty, holds a double quote, or begins with `sqlite_` or `_`.
    func insert(uploaded row: Database.Row, tag: Data, type: String) throws {
        try validate(type)
        let draft: Database.Row = Database.Row(id: row.id, schema: nil, modified: Date(), ours: row.value ?? Database.Row.tombstone, tag: tag)
        try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Void in try drafts.insert(draft, into: type) }
    }

    /// Receives the server's refusal of the row with `id`, as `failure`, stamped on any change to it already waiting.
    /// On save the stored row is stamped, so it stops uploading until the app resolves it; a missing row is left alone.
    /// - Throws: A ``DatabaseError`` for a table name that is empty, holds a double quote, or begins with `sqlite_` or `_`.
    func insert(failure: Database.Failure, id: Database.Row.ID, type: String) throws {
        try validate(type)
        try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Void in
            var draft: Database.Row = try drafts.fetch(id: id, in: type) ?? Database.Row(id: id, schema: nil, modified: Date())
            draft.failure = failure
            try drafts.insert(draft, into: type)
        }
    }

    /// Receives `token`, the server's bookmark in its feed of changes for `zone`, or its loss when nil, as when
    /// CloudKit answers `changeTokenExpired`. On save it is kept in the same transaction as the changes it ends; nil
    /// `zone` is a feed of the whole database, the same as `""`.
    func insert(token: Data?, zone: String? = nil) {
        // `.some`, so a nil token is kept as a forgetting rather than removing the key.
        tokens.withLock { (tokens: inout [String: Data?]) -> Void in tokens[zone ?? ""] = .some(token) }
    }
}
