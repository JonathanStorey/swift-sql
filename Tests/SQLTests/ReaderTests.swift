import Dispatch
import Foundation
@testable import SQL
import Testing

/// The database's subscript, which reads on its read-only connection: the last commit, never waiting on the writer.
@Suite struct ReaderTests {
    /// Runs `body` with a database in a new file, then removes the file.
    static func onDisk(_ body: (Database) throws -> Void) throws {
        let path: String = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).sqlite").path(percentEncoded: false)
        defer {
            for suffix: String in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
        }
        try body(try Database(at: URL(filePath: path)))
    }

    /// Checks that `database` reads what was written, and nil for nothing or a deletion.
    static func readsValues(_ database: Database) throws {
        let note: Note = Note(id: "n1", title: "Title")
        #expect(try database[Note.self, id: "n1"] == nil)
        try database.transaction { (connection: inout Database.Connection) -> Void in try connection.insert(note) }
        #expect(try database[Note.self, id: "n1"] == note)
        #expect(try database[Note.self, id: "n2"] == nil)
        try database.transaction { (connection: inout Database.Connection) -> Void in try connection.delete(Note.self, id: "n1") }
        #expect(try database[Note.self, id: "n1"] == nil)
    }

    @Test func readsInMemory() throws {
        try ReaderTests.readsValues(try Database())
    }

    @Test func readsAFile() throws {
        try ReaderTests.onDisk { (database: Database) throws -> Void in
            try ReaderTests.readsValues(database)
        }
    }

    @Test func aFileSeesOnlyCommits() throws {
        try ReaderTests.onDisk { (database: Database) throws -> Void in
            let note: Note = Note(id: "n1", title: "Title")
            try database.transaction { (connection: inout Database.Connection) -> Void in try connection.insert(note) }
            try database.transaction { (connection: inout Database.Connection) -> Void in
                try connection.insert(Note(id: "n1", title: "Edited"))
                // Holding the writer's lock: a read that needed it could not finish.
                #expect(try database[Note.self, id: "n1"] == note)
            }
            #expect(try database[Note.self, id: "n1"]?.title == "Edited")
        }
    }

    @Test func readsWhileAnotherThreadHoldsATransaction() throws {
        try ReaderTests.onDisk { (database: Database) throws -> Void in
            let note: Note = Note(id: "n1", title: "Title")
            try database.transaction { (connection: inout Database.Connection) -> Void in try connection.insert(note) }
            let inside: DispatchSemaphore = DispatchSemaphore(value: 0)
            let release: DispatchSemaphore = DispatchSemaphore(value: 0)
            let finished: DispatchSemaphore = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                try? database.transaction { (connection: inout Database.Connection) -> Void in
                    try connection.insert(Note(id: "n1", title: "Edited"))
                    inside.signal()
                    _ = release.wait(timeout: .now() + 5)
                }
                finished.signal()
            }
            #expect(inside.wait(timeout: .now() + 5) == .success)
            var read: Note? = nil
            let elapsed: Duration = try ContinuousClock().measure { read = try database[Note.self, id: "n1"] }
            #expect(read == note)
            #expect(elapsed < .seconds(1))
            release.signal()
            #expect(finished.wait(timeout: .now() + 5) == .success)
            #expect(try database[Note.self, id: "n1"]?.title == "Edited")
        }
    }

    @Test func settlesADownloadInMemoryWithoutWriting() throws {
        try ReaderTests.onDisk { (database: Database) throws -> Void in
            // Downloaded before Note was registered: stored with no schema.
            try database.transaction { (connection: inout Database.Connection) -> Void in
                try connection.insert(json: #"{"id":"n1","title":"Title","body":"","likes":0}"#, id: .string("n1"), tag: TestServer.tag(1), type: TestServer.table)
            }
            #expect(try database[Note.self, id: "n1"] == Note(id: "n1", title: "Title"))
            #expect(try database.fetch(id: .string("n1"), in: TestServer.table)?.schema == nil)
        }
    }

    @Test func aClosedDatabaseThrows() throws {
        let memory: Database = try Database()
        try memory.close()
        #expect(throws: DatabaseError.self) { try memory[Note.self, id: "n1"] }
        try ReaderTests.onDisk { (database: Database) throws -> Void in
            try database.close()
            #expect(throws: DatabaseError.self) { try database[Note.self, id: "n1"] }
        }
    }
}
