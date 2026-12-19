import Foundation
@testable import SQL
import Synchronization
import Testing
import Versioning

/// A device in a scenario: an app's database, the app's own reads and writes of notes, and the sync loop a real
/// adapter runs against a ``TestServer``.
///
///     try phone.edit(note: "n1") { $0.title = "Shopping" }
///     try phone.sync()   // pull, then push
///
/// ``sync()`` is ``pull()`` then ``push()``, and a push is ``upload()`` then ``confirm(_:)``, so a scenario can step
/// between them: edit while an upload is in flight, or upload without pulling to meet a conflict.
final class TestDevice {
    /// One row sent to the server, and the server's answer.
    typealias Upload = (type: String, row: Database.Row, response: TestServer.Response)

    let server: TestServer
    let database: Database

    /// A new device, with an empty database in memory, that syncs with `server`.
    init(_ server: TestServer) throws {
        self.server = server
        database = try Database()
    }

    /// A new device whose database is the file at `url`, as an app's is, that syncs with `server`: only a file has
    /// a reader, so only here do the database's subscript and a context's reads not wait on a transaction.
    init(_ server: TestServer, at url: URL) throws {
        self.server = server
        database = try Database(at: url)
    }

    // MARK: Syncing

    /// Pulls, then pushes, as a sync adapter does.
    func sync() throws {
        try pull()
        try push()
    }

    /// Downloads every change since this device's token, and the new token, into a server context of its own, saved
    /// as one page. A record that is not JSON throws as it arrives, so the context and its page are dropped whole.
    func pull() throws {
        let token: Int = try database.transaction { (connection: inout Database.Connection) throws -> Int in
            guard let token: Data = try connection.fetchToken() else { return 0 }
            return TestServer.version(token)
        }
        let page: (changes: [(key: TestServer.Key, record: TestServer.Record)], token: Int) = server.changes(since: token)
        let context: Database.Context = Database.Context(database)
        for change: (key: TestServer.Key, record: TestServer.Record) in page.changes {
            let tag: Data = TestServer.tag(change.record.version)
            if let json: String = change.record.json {
                try context.insert(json: json, id: change.key.id, tag: tag, type: change.key.type)
            } else {
                try context.delete(id: change.key.id, tag: tag, type: change.key.type)
            }
        }
        context.insert(token: TestServer.tag(page.token))
        try context.save()
    }

    /// Sends every pending row, then records the server's answers.
    func push() throws {
        try confirm(try upload())
    }

    /// Sends every pending row to the server, and returns the answers without recording them: the upload in flight.
    func upload() throws -> [Upload] {
        var uploads: [Upload] = []
        for (type, row) in try pending() {
            // A row with no server version is a new record, whatever its tag names, such as a server's deletion.
            let expected: Data? = row.theirs == nil ? nil : row.tag
            uploads.append((type: type, row: row, response: server.save(type: type, id: row.id, json: try row.json, expecting: expected)))
        }
        return uploads
    }

    /// Records the server's answers to `uploads`: a saved row is in sync, a refused one is stamped, and one that met
    /// a conflict waits for the next pull to bring the server's version to merge with.
    func confirm(_ uploads: [Upload]) throws {
        let context: Database.Context = Database.Context(database)
        for upload: Upload in uploads {
            switch upload.response {
            case .saved(let tag): try context.insert(uploaded: upload.row, tag: tag, type: upload.type)
            case .refused(let failure): try context.insert(failure: failure, id: upload.row.id, type: upload.type)
            case .conflict: break
            }
        }
        try context.save()
    }

    /// The rows waiting to upload, oldest change first.
    func pending() throws -> [(type: String, row: Database.Row)] {
        try database.transaction { (connection: inout Database.Connection) throws -> [(type: String, row: Database.Row)] in
            try connection.fetchPending()
        }
    }

    /// Forgets the change token, so the next pull receives every change again, as after a token the server expired.
    func forgetToken() throws {
        let context: Database.Context = Database.Context(database)
        context.insert(token: nil)
        try context.save()
    }

    /// Forgets every registered type, as a new launch of the app does.
    func relaunch() {
        database.connection.withLock { (connection: inout Database.Connection) -> Void in connection.schemas = [:] }
    }

    /// Registers ``Note``, as an app does at launch.
    func register() throws {
        try database.transaction { (connection: inout Database.Connection) -> Void in try connection.register(Note.self) }
    }

    // MARK: The app

    /// Saves `note`, as the app does.
    func insert(_ note: Note) throws {
        try save(try JSONBEncoder().encode(note), id: note.id)
    }

    /// Deletes the note with `id`, as the app does.
    func delete(note id: String) throws {
        try save(Database.Row.tombstone, id: id)
    }

    /// The note with `id`, as the app reads it.
    func note(_ id: String) throws -> Note? {
        try database.transaction { (connection: inout Database.Connection) throws -> Note? in try connection.read(Note.self, id: id) }
    }

    /// Reads the note with `id`, changes it, and saves it, as an edit in the app does.
    func edit(note id: String, _ change: (inout Note) -> Void) throws {
        guard var note: Note = try self.note(id) else {
            Issue.record("There is no note \(id) to edit.")
            return
        }
        change(&note)
        try insert(note)
    }

    /// Saves `ours`, a note's JSONB or a tombstone, through the writer, made from the value stored now: what a context
    /// does when the app's value is fresh.
    private func save(_ ours: Data, id: String) throws {
        let key: Database.Row.ID = try Database.Row.ID(id: id)
        let checkout: Data? = try database.fetch(id: key, in: "Note")?.value
        let draft: Database.Row = Database.Row(id: key, schema: nil, modified: Date(), ours: ours, theirs: checkout)
        try database.save([(type: Note.self, rows: [draft])])
    }

#if false // Returns in milestone 4, when contexts are rebuilt.
    // MARK: The app, through its context

    /// Keeps `note` as a draft in the main context, as an app's edit before it saves.
    func draft(_ note: Note) {
        database.mainContext.insert(note)
    }

    /// Keeps the deletion of the note with `id` as a draft in the main context.
    func draftDeletion(of id: String) {
        database.mainContext.delete(Note.self, id: id)
    }

    /// The note with `id` as the app reads it through the main context: its draft, or the database's.
    func draft(note id: String) throws -> Note? {
        try database.mainContext.fetch(Note.self, id: id)
    }

    /// Reads the note with `id` through the main context, changes it, and keeps it as a draft.
    func draftEdit(note id: String, _ change: (inout Note) -> Void) throws {
        guard var note: Note = try draft(note: id) else {
            Issue.record("There is no note \(id) to edit.")
            return
        }
        change(&note)
        draft(note)
    }

    /// Saves the main context's drafts into the database.
    func save() throws {
        try database.mainContext.save()
    }

    /// Every draft row of notes in the main context.
    func drafts() throws -> [Database.Row] {
        try database.mainContext.drafts.connection.withLock { (connection: inout Database.Connection) throws -> [Database.Row] in
            try connection.fetch(in: TestServer.table)
        }
    }

#endif

    // MARK: What a scenario checks

    /// The stored row of the note with `id`, settled or not.
    func row(_ id: String) throws -> Database.Row? {
        try database.fetch(id: .string(id), in: TestServer.table)
    }

    /// Every stored row of notes, tombstones included.
    func rows() throws -> [Database.Row] {
        try database.connection.withLock { (connection: inout Database.Connection) throws -> [Database.Row] in
            try connection.fetch(in: TestServer.table)
        }
    }
}
