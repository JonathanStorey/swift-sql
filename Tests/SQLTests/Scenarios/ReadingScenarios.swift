import Foundation
@testable import SQL
import Testing

extension Scenarios {
    /// Reads made while a sync's transaction is open: a context reads the container through its file, attached
    /// read-only, so it never waits on the sync and sees only what it has committed.
    ///
    /// Each read here is made inside the sync's own transaction, on the same thread, holding the writer's lock. A read
    /// that needed that lock could never finish, so each finishing at all shows it did not wait.
    @Suite struct Reading {
        /// Runs `story` with a phone whose database is a file, holding the synced note n1, then removes the file.
        static func onDisk(_ story: (TestServer, TestDevice) throws -> Void) throws {
            let path: String = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).sqlite").path(percentEncoded: false)
            defer {
                for suffix: String in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
            }
            let server: TestServer = TestServer()
            let phone: TestDevice = try TestDevice(server, at: URL(filePath: path))
            try phone.insert(Note(id: "n1", title: "Title", body: "Body"))
            try phone.sync()
            try story(server, phone)
        }

        /// Has another device write a thousand new notes and an edit of n1's title, then writes them in the caller's
        /// transaction, as a sync's page, without committing: each as the server's version, with its tag.
        static func downloadAThousandNotes(from server: TestServer, into connection: inout Database.Connection) throws {
            for index: Int in 0..<1_000 {
                server.write(#"{"id":"d\#(index)","title":"Downloaded","body":"","likes":0}"#, id: "d\(index)")
            }
            server.write(#"{"id":"n1","title":"Synced","body":"Body","likes":0}"#, id: "n1")
            let page: (changes: [(key: TestServer.Key, record: TestServer.Record)], token: Int) = server.changes(since: 0)
            for change: (key: TestServer.Key, record: TestServer.Record) in page.changes {
                guard let json: String = change.record.json else { continue }
                let row: Database.Row = Database.Row(
                    id: change.key.id, schema: nil, modified: Date(),
                    theirs: try JSONBEncoder().encode(parsing: json), tag: TestServer.tag(change.record.version)
                )
                try connection.insert(row, into: change.key.type)
            }
        }

        @Test func aReadDuringASyncSeesOnlyWhatWasCommitted() throws {
            try Scenarios.play(iterations: 10) {
                try Reading.onDisk { (server: TestServer, phone: TestDevice) throws -> Void in
                    let database: Database = phone.database
                    try database.transaction { (connection: inout Database.Connection) -> Void in
                        try Reading.downloadAThousandNotes(from: server, into: &connection)
                        #expect(try database.mainContext.fetch(Note.self, id: "n1")?.title == "Title")
                        #expect(try database.mainContext.fetch(Note.self, id: "d0") == nil)
                    }
                    #expect(try database.mainContext.fetch(Note.self, id: "n1")?.title == "Synced")
                    #expect(try database.mainContext.fetch(Note.self, id: "d999")?.title == "Downloaded")
                }
            }
        }

        @Test func aDraftMadeDuringASyncKeepsTheSyncsChangesOnSave() throws {
            try Scenarios.play(iterations: 10) {
                try Reading.onDisk { (server: TestServer, phone: TestDevice) throws -> Void in
                    try phone.database.transaction { (connection: inout Database.Connection) -> Void in
                        try Reading.downloadAThousandNotes(from: server, into: &connection)
                        // The draft starts from the last commit, before the sync's edit.
                        try phone.draftEdit(note: "n1") { $0.body = "Drafted" }
                        #expect(try phone.draft(note: "n1") == Note(id: "n1", title: "Title", body: "Drafted"))
                    }
                    // Once the sync commits, the draft is rebased onto it, and saves both changes.
                    let merged: Note = Note(id: "n1", title: "Synced", body: "Drafted")
                    #expect(try phone.draft(note: "n1") == merged)
                    try phone.save()
                    #expect(try phone.note("n1") == merged)
                    try phone.sync()
                    #expect(try server.note("n1") == merged)
                }
            }
        }
    }
}
