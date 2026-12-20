import Dispatch
import Foundation
@testable import SQL
import Synchronization
import Testing
import Versioning

/// A context's reads of its container: the last commit, read-only, through the container's file attached to the
/// context's drafts, so they never write and never wait on the container's writer.
@Suite struct ReadingTests {
    /// Runs `body` with a database in a new file, then removes the file.
    static func onDisk(_ body: (Database) throws -> Void) throws {
        let path: String = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString) it's.sqlite").path(percentEncoded: false)
        defer {
            for suffix: String in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
        }
        try body(try Database(at: URL(filePath: path)))
    }

    /// Checks that a context on `database` reads what was committed, and nil for nothing or a deletion.
    static func readsValues(_ database: Database) throws {
        let context: Database.Context = Database.Context(database)
        let note: Note = Note(id: "n1", title: "Title")
        #expect(try context.fetch(Note.self, id: "n1") == nil)
        database.mainContext.insert(note)
        try database.mainContext.save()
        #expect(try context.fetch(Note.self, id: "n1") == note)
        #expect(try context.fetch(Note.self, id: "n2") == nil)
        database.mainContext.delete(Note.self, id: "n1")
        try database.mainContext.save()
        #expect(try context.fetch(Note.self, id: "n1") == nil)
    }

    @Test func readsInMemory() throws {
        try ReadingTests.readsValues(try Database())
    }

    @Test func readsAFile() throws {
        // The file's name has a space and a quote, which the attached URI must escape.
        try ReadingTests.onDisk { (database: Database) throws -> Void in
            try ReadingTests.readsValues(database)
        }
    }

    @Test func aFileSeesOnlyCommits() throws {
        try ReadingTests.onDisk { (database: Database) throws -> Void in
            let context: Database.Context = Database.Context(database)
            let note: Note = Note(id: "n1", title: "Title")
            database.mainContext.insert(note)
            try database.mainContext.save()
            try database.transaction { (connection: inout Database.Connection) -> Void in
                // A sync's download of another device's edit, not committed yet.
                try connection.insert(try Database.Row(synced: Note(id: "n1", title: "Edited"), tag: Data([1])), into: "Note")
                // Holding the writer's lock: a read that needed it could not finish.
                #expect(try context.fetch(Note.self, id: "n1") == note)
                // So does the first touch, whose base is the last commit.
                var drafted: Note = note
                drafted.body = "Drafted"
                context.insert(drafted)
            }
            #expect(try context.drafts.fetch(id: .string("n1"), in: "Note")?.base == (try JSONBEncoder().encode(note)))
            // The draft stays isolated until save merges the committed title.
            #expect(try context.fetch(Note.self, id: "n1") == Note(id: "n1", title: "Title", body: "Drafted"))
            try context.save()
            #expect(try context.fetch(Note.self, id: "n1") == Note(id: "n1", title: "Edited", body: "Drafted"))
        }
    }

    @Test func readsWhileAnotherThreadHoldsATransaction() throws {
        try ReadingTests.onDisk { (database: Database) throws -> Void in
            let context: Database.Context = Database.Context(database)
            let note: Note = Note(id: "n1", title: "Title")
            database.mainContext.insert(note)
            try database.mainContext.save()
            let inside: DispatchSemaphore = DispatchSemaphore(value: 0)
            let release: DispatchSemaphore = DispatchSemaphore(value: 0)
            let finished: DispatchSemaphore = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                try? database.transaction { (connection: inout Database.Connection) -> Void in
                    try connection.insert(try Database.Row(synced: Note(id: "n1", title: "Edited"), tag: Data([1])), into: "Note")
                    inside.signal()
                    _ = release.wait(timeout: .now() + 5)
                }
                finished.signal()
            }
            #expect(inside.wait(timeout: .now() + 5) == .success)
            var read: Note? = nil
            let elapsed: Duration = try ContinuousClock().measure { read = try context.fetch(Note.self, id: "n1") }
            #expect(read == note)
            #expect(elapsed < .seconds(1))
            release.signal()
            #expect(finished.wait(timeout: .now() + 5) == .success)
            #expect(try context.fetch(Note.self, id: "n1")?.title == "Edited")
        }
    }

    @Test func settlesADownloadInMemoryWithoutWriting() throws {
        try ReadingTests.onDisk { (database: Database) throws -> Void in
            // Downloaded before Note was registered: stored with no schema.
            let inbox: Database.Context = Database.Context(database)
            try inbox.insert(json: #"{"id":"n1","title":"Title","body":"","likes":0}"#, id: .string("n1"), tag: TestServer.tag(1), type: TestServer.table)
            try inbox.save()
            let context: Database.Context = Database.Context(database)
            #expect(try context.fetch(Note.self, id: "n1") == Note(id: "n1", title: "Title"))
            #expect(try database.fetch(id: .string("n1"), in: TestServer.table)?.schema == nil)
            #expect(database.connection.withLock { (connection: inout Database.Connection) -> Bool in connection.schemas.isEmpty })
        }
    }

    @Test func aClosedDatabaseIsStillReadButNeverSaved() throws {
        // In memory as in a file: the context reads the container's last commit through its own attachment, which
        // outlives the container's connection, and only saving needs that connection.
        let database: Database = try Database()
        let note: Note = Note(id: "n1", title: "Title")
        database.mainContext.insert(note)
        try database.mainContext.save()
        let context: Database.Context = Database.Context(database)
        try database.close()
        #expect(try context.fetch(Note.self, id: "n1") == note)
        #expect(try context.fetch(Note.self) == [note])
        context.insert(Note(id: "n2", title: "Two"))
        #expect(throws: DatabaseError.self) { try context.save() }
    }
}
