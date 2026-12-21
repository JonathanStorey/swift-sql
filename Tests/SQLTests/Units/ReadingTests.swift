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

    @Test func closingInvalidatesMainAndIndependentContexts() throws {
        let database = try Database()
        let main = database.mainContext
        let editor = Database.Context(database)
        main.insert(Note(id: "n1", title: "Saved"))
        try main.save()
        editor.insert(Note(id: "n2", title: "Draft"))
        try database.close()
        try database.close()
        for context in [main, editor] {
            #expect(throws: DatabaseError.self) { try context.fetch(Note.self, id: "n2") }
            #expect(throws: DatabaseError.self) { try context.fetch(Note.self) }
            #expect(throws: DatabaseError.self) { try context.fetch(Note.self, limit: 0) }
            #expect(throws: DatabaseError.self) { try context.fetchCount(Note.self) }
            #expect(throws: DatabaseError.self) { try context.fetchPending() }
            #expect(throws: DatabaseError.self) { try context.fetchToken() }
            #expect(throws: DatabaseError.self) { try context.save() }
        }
    }

    @Test func readableLimitsAcrossDraftsAndTiedRows() throws {
        let server = TestServer()
        let phone = try TestDevice(server)
        try phone.register()
        for id in ["a", "b", "c"] {
            server.write(#"{"id":"\#(id)","title":"A","body":42,"likes":0}"#, id: id)
        }
        for id in ["d", "e", "f"] {
            server.write(#"{"id":"\#(id)","title":"B","body":"","likes":0}"#, id: id)
        }
        try phone.pull()
        phone.draftDeletion(of: "e")
        phone.draft(Note(id: "g", title: "B"))
        phone.draft(Note(id: "d", title: "C"))
        let context = phone.database.mainContext
        let order = [SortDescriptor(\Note.title)]
        #expect(try context.fetchCount(Note.self) == 6)
        for limit in [0, 1, 2, 3, 6, 10, 2] {
            let page = try context.fetch(Note.self, sortedBy: order, limit: limit)
            #expect(page.map(\.id) == Array(["f", "g", "d"].prefix(limit)))
            #expect(try context.fetch(Note.self, limit: limit).count == min(limit, 3))
        }
        let invalid = #Predicate<Note> { $0.title == "A" }
        #expect(try context.fetchCount(Note.self, where: invalid) == 3)
        #expect(try context.fetch(Note.self, where: invalid, sortedBy: order, limit: 1).isEmpty)
    }
}

// MARK: Lifetime regressions (API-004)

extension ReadingTests {
    /// API-004: a context reading an attached container rejects reads once the database is closed.
    @Test func existingContextRejectsReadsAfterDatabaseClose() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        context.insert(Note(id: "n1", title: "saved"))
        try context.save()
        try database.close()
        let error: DatabaseError? = #expect(throws: DatabaseError.self) { _ = try context.fetch(Note.self, id: "n1") }
        #expect(error?.code == DatabaseError.closed.code)
    }
}
