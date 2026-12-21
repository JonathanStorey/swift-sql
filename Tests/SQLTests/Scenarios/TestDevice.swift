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
final class TestDevice: Sendable {
    /// One row sent to the server, and the server's answer.
    typealias Upload = (type: String, row: Database.Row, response: TestServer.Response)

    let server: TestServer
    /// The database's file, or nil for a database in memory.
    let url: URL?
    /// The app's database and the sync adapter's own context, kept for the device's life and saved once per page, as
    /// an adapter keeps one. Both are replaced by ``relaunch()``.
    private let launch: Mutex<(database: Database, inbox: Database.Context)>

    /// The app's database, as of the current launch.
    var database: Database { launch.withLock { (launch: inout (database: Database, inbox: Database.Context)) -> Database in launch.database } }
    /// The sync adapter's context, as of the current launch.
    var inbox: Database.Context { launch.withLock { (launch: inout (database: Database, inbox: Database.Context)) -> Database.Context in launch.inbox } }

    /// A new device, with an empty database in memory, that syncs with `server`.
    init(_ server: TestServer) throws {
        self.server = server
        url = nil
        let database: Database = try Database()
        launch = Mutex((database: database, inbox: Database.Context(database)))
    }

    /// A new device whose database is the file at `url`, as an app's is, that syncs with `server`: only a file has a
    /// write-ahead log, so only here do a context's reads not wait on a transaction.
    init(_ server: TestServer, at url: URL) throws {
        self.server = server
        self.url = url
        let database: Database = try Database(at: url)
        launch = Mutex((database: database, inbox: Database.Context(database)))
    }

    /// A new launch of the app, as after the process ends: unsaved drafts in the main context are lost, the adapter's
    /// context starts empty, and no type is registered.
    ///
    /// A file is closed and opened again, so every connection, statement and cache starts fresh. A database in memory
    /// cannot outlive its connection, so it stays open: its registrations are forgotten, its main context's drafts
    /// are rolled back, and the adapter gets a new context.
    func relaunch() throws {
        try launch.withLock { (launch: inout (database: Database, inbox: Database.Context)) throws -> Void in
            if let url {
                try launch.database.close()
                let database: Database = try Database(at: url)
                launch = (database: database, inbox: Database.Context(database))
            } else {
                launch.database.mainContext.rollback()
                launch.database.connection.withLock { (connection: inout Database.Connection) -> Void in
                    connection.schemas = [:]
                    connection.reconciledVersions = [:]
                }
                launch.inbox = Database.Context(launch.database)
            }
        }
    }

    // MARK: Syncing

    /// Pulls, then pushes, as a sync adapter does.
    func sync() throws {
        try pull()
        try push()
    }

    /// Downloads every change since this device's token, and the new token, into the device's server context, saved
    /// as one page. A record that is not JSON throws as it arrives, and the page is rolled back whole.
    func pull() throws {
        let token: Int = try inbox.fetchToken().map { (token: Data) -> Int in TestServer.version(token) } ?? 0
        let page: (changes: [(key: TestServer.Key, record: TestServer.Record)], token: Int) = server.changes(since: token)
        do {
            for change: (key: TestServer.Key, record: TestServer.Record) in page.changes {
                let tag: Data = TestServer.tag(change.record.version)
                if let json: String = change.record.json {
                    try inbox.insert(json: json, id: change.key.id, tag: tag, type: change.key.type)
                } else {
                    try inbox.delete(id: change.key.id, tag: tag, type: change.key.type)
                }
            }
            inbox.insert(token: TestServer.tag(page.token))
            try inbox.save()
        } catch {
            inbox.rollback()
            throw error
        }
    }

    /// Sends every upload, then records the server's answers, and sends again while an answer saved something and
    /// a change still waits: a change made while an upload whose answer was lost was in flight uploads only once
    /// that upload is sent again and answered, as an adapter's loop over its pending uploads sends it.
    func push() throws {
        for _ in 0..<4 {
            let uploads: [Upload] = try upload()
            try confirm(uploads)
            let saved: Bool = uploads.contains { (upload: Upload) -> Bool in
                if case .saved = upload.response { return true } else { return false }
            }
            guard saved, try !waiting().isEmpty else { return }
        }
    }

    /// Sends every pending row to the server, and returns the answers without recording them: the upload in flight.
    func upload() throws -> [Upload] {
        var uploads: [Upload] = []
        for (type, row) in try pending() {
            guard let upload: Database.Row.Upload = row.upload else { continue }
            let response: TestServer.Response = server.save(type: type, id: row.id, json: try upload.json, expecting: upload.expected, key: upload.key)
            uploads.append((type: type, row: row, response: response))
        }
        return uploads
    }

    /// Records the server's answers to `uploads`: a saved row is in sync, a refused one is stamped, and one that met
    /// a conflict waits for the next pull to bring the server's version to merge with. Answering an upload makes it
    /// no longer in flight, so its next send is a new upload.
    func confirm(_ uploads: [Upload]) throws {
        for upload: Upload in uploads {
            switch upload.response {
            case .saved(let tag): try inbox.insert(uploaded: upload.row, tag: tag, type: upload.type)
            case .refused(let failure): try inbox.insert(failure: failure, uploaded: upload.row, type: upload.type)
            case .conflict: try inbox.insert(conflicted: upload.row, type: upload.type)
            }
        }
        try inbox.save()
    }

    /// The uploads to send, unanswered ones first, then oldest change first.
    func pending() throws -> [(type: String, row: Database.Row)] {
        try inbox.fetchPending()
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
        inbox.insert(token: nil)
        try inbox.save()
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
