import Foundation
@testable import SQL
import Synchronization
import Testing
import Versioning

/// A device in a scenario: an app's database, the app's own reads and writes of notes, synced with a ``TestServer``
/// through the database's own ``Database/sync()``.
///
///     try phone.edit(note: "n1") { $0.title = "Shopping" }
///     try await phone.sync()   // fetch, then send
///
/// ``sync()`` is ``Database/sync()``: ``pull()`` then ``push()``, each the server's side of it. A push is ``upload()``
/// then ``confirm(_:)``, so a scenario can step between them: edit while an upload is in flight, or upload without
/// pulling to meet a conflict.
final class TestDevice: Sendable {
    /// One upload sent to the server, and the server's answer.
    typealias Upload = (snapshot: Database.Snapshot, response: TestServer.Response)

    let server: TestServer
    /// The database's file, or nil for a database in memory.
    let url: URL?
    /// The app's database, replaced by ``relaunch()``.
    private let launch: Mutex<Database>

    /// The app's database, as of the current launch.
    var database: Database { launch.withLock { (database: inout Database) -> Database in database } }
    /// The session the database syncs through, over its own context for the server's changes.
    var session: Database.Session { database.session }
    /// The context the server's changes are saved through, as of the current launch.
    var inbox: Database.Context { session.context }

    /// A new device, with an empty database in memory, that syncs with `server`.
    init(_ server: TestServer) throws {
        self.server = server
        url = nil
        launch = Mutex(try Database(server: server))
    }

    /// A new device whose database is the file at `url`, as an app's is, that syncs with `server`: only a file has a
    /// write-ahead log, so only here do a context's reads not wait on a transaction.
    init(_ server: TestServer, at url: URL) throws {
        self.server = server
        self.url = url
        launch = Mutex(try Database(at: url, server: server))
    }

    /// A new launch of the app, as after the process ends: unsaved drafts in the main context are lost, the server's
    /// context starts empty, and no type is registered.
    ///
    /// A file is closed and opened again, so every connection, statement and cache starts fresh. A database in memory
    /// cannot outlive its connection, so it stays open: its registrations are forgotten, and its contexts' drafts are
    /// rolled back.
    func relaunch() throws {
        try launch.withLock { (database: inout Database) throws -> Void in
            if let url {
                try database.close()
                database = try Database(at: url, server: server)
            } else {
                database.mainContext.rollback()
                database.session.context.rollback()
                database.connection.withLock { (connection: inout Database.Connection) -> Void in
                    connection.schemas = [:]
                    connection.reconciledVersions = [:]
                }
            }
        }
    }

    // MARK: Syncing

    /// Fetches, then sends, through the database's server.
    func sync() async throws {
        try await database.sync()
    }

    /// Downloads every change since this device's token, and the new token, saved as one page. A record that is not
    /// JSON throws as it arrives, and the page is rolled back whole.
    func pull() async throws {
        try await server.fetchChanges(into: session)
    }

    /// Sends every upload and records the answers, as the server's side of a sync does.
    func push() async throws {
        try await server.sendChanges(from: session)
    }

    /// Sends every pending upload to the server, and returns the answers without recording them: the uploads in
    /// flight.
    func upload() throws -> [Upload] {
        try session.pending().map { (snapshot: Database.Snapshot) -> Upload in (snapshot: snapshot, response: server.send(snapshot, from: session)) }
    }

    /// Records the server's answers to `uploads`: a saved row is in sync, a refused one is stamped, and one that met
    /// a conflict waits for the next pull to bring the server's version to merge with. Answering an upload makes it
    /// no longer in flight, so its next send is a new upload.
    func confirm(_ uploads: [Upload]) throws {
        try server.answer(uploads, in: session)
    }

    /// The uploads to send, unanswered ones first, then oldest change first.
    func pending() throws -> [Database.Snapshot] {
        try session.pending()
    }

    /// The rows the next push would send, read without handing out an upload: every unanswered upload, and every
    /// change of its own with no failure and no merge waiting.
    func waiting() throws -> [(type: String, row: Database.Row)] {
        try database.connection.withLock { (connection: inout Database.Connection) throws -> [(type: String, row: Database.Row)] in
            var waiting: [(type: String, row: Database.Row)] = []
            for table: String in try connection.tables() {
                for row: Database.Row in try connection.fetch(in: table)
                where row.upload != nil || (row.ours != nil && row.failure == nil && row.base == nil) {
                    waiting.append((type: table, row: row))
                }
            }
            return waiting
        }
    }

    /// Forgets the change token, so the next pull receives every change again, as after a token the server expired.
    func forgetToken() throws {
        try session.transaction { (batch: Database.Batch) -> Void in batch.insert(token: nil) }
    }

    /// Registers ``Note``, as an app does at launch.
    func register() throws {
        try database.register(Note.self)
    }

    // MARK: The app

    /// Saves `note`, as the app does: kept in the main context and saved at once.
    func insert(_ note: Note) throws {
        database.mainContext.insert(note)
        try database.mainContext.save()
    }

    /// Deletes the note with `id`, as the app does.
    func delete(note id: String) throws {
        database.mainContext.delete(Note.self, id: id)
        try database.mainContext.save()
    }

    /// The note with `id`, as the app reads it, through the main context: its draft when it has one, otherwise the
    /// database's last commit, settled in memory and never written.
    func note(_ id: String) throws -> Note? {
        try database.mainContext.fetch(Note.self, id: id)
    }

    /// The notes as the app lists them, through the main context: by title, then id, up to `limit`, drafts included.
    func notes(limit: Int? = nil) throws -> [Note] {
        try database.mainContext.fetch(Note.self, sortedBy: [SortDescriptor(\Note.title), SortDescriptor(\Note.id)], limit: limit)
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

    // MARK: The app, drafting in its main context before it saves

    /// Keeps `note` as a draft in the main context, as an app's edit before it saves.
    func draft(_ note: Note) {
        database.mainContext.insert(note)
    }

    /// Keeps the deletion of the note with `id` as a draft in the main context.
    func draftDeletion(of id: String) {
        database.mainContext.delete(Note.self, id: id)
    }

    /// Reads the note with `id` through the main context, changes it, and keeps it as a draft.
    func draftEdit(note id: String, _ change: (inout Note) -> Void) throws {
        guard var note: Note = try self.note(id) else {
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
