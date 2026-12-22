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
        static func onDisk(_ story: (TestServer, TestDevice) async throws -> Void) async throws {
            let path: String = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).sqlite").path(percentEncoded: false)
            defer {
                for suffix: String in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
            }
            let server: TestServer = TestServer()
            let phone: TestDevice = try TestDevice(server, at: URL(filePath: path))
            try phone.insert(Note(id: "n1", title: "Title", body: "Body"))
            try await phone.sync()
            try await story(server, phone)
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

        @Test func aReadDuringASyncSeesOnlyWhatWasCommitted() async throws {
            try await Scenarios.play(iterations: 10) {
                try await Reading.onDisk { (server: TestServer, phone: TestDevice) async throws -> Void in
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

        @Test func aBackgroundDownloadAndTheAppsEditsBothLand() async throws {
            let path: String = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).sqlite").path(percentEncoded: false)
            defer {
                for suffix: String in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
            }
            let server: TestServer = TestServer()
            let phone: TestDevice = try TestDevice(server, at: URL(filePath: path))
            try phone.insert(Note(id: "n1", title: "Title"))
            try await phone.sync()
            for index: Int in 0..<1_000 {
                server.write(#"{"id":"d\#(index)","title":"Downloaded \#(index)","body":"","likes":0}"#, id: "d\(index)")
            }
            try await withThrowingTaskGroup(of: Void.self) { group in
                // The sync adapter downloads on another thread, in its own context.
                group.addTask { try await phone.pull() }
                // The app edits, inserts, lists and saves in its main context meanwhile.
                group.addTask {
                    for index: Int in 0..<20 {
                        try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
                        try phone.insert(Note(id: "a\(index)", title: "App \(index)"))
                        // At least n1 and the notes inserted so far, whatever part of the download has landed.
                        #expect(try phone.notes(limit: 10).count >= min(index + 2, 10))
                    }
                }
                try await group.waitForAll()
            }
            // Both landed, and neither undid the other.
            #expect(try phone.database.mainContext.fetchCount(Note.self) == 1_021)
            #expect(try phone.note("n1")?.likes.rawValue == 20)
            #expect(try phone.note("d999")?.title == "Downloaded 999")
            #expect(try phone.note("a19")?.title == "App 19")
            try await phone.push()
            #expect(server.noteIDs.count == 1_021)
            #expect(try phone.waiting().isEmpty)
        }

        @Test func aDraftMadeDuringASyncKeepsTheSyncsChangesOnSave() async throws {
            try await Scenarios.play(iterations: 10) {
                try await Reading.onDisk { (server: TestServer, phone: TestDevice) async throws -> Void in
                    try phone.database.transaction { (connection: inout Database.Connection) -> Void in
                        try Reading.downloadAThousandNotes(from: server, into: &connection)
                        // The draft starts from the last commit, before the sync's edit.
                        try phone.draftEdit(note: "n1") { $0.body = "Drafted" }
                        #expect(try phone.note("n1") == Note(id: "n1", title: "Title", body: "Drafted"))
                    }
                    // The draft remains isolated until save combines both changes.
                    let merged: Note = Note(id: "n1", title: "Synced", body: "Drafted")
                    #expect(try phone.note("n1") == Note(id: "n1", title: "Title", body: "Drafted"))
                    try phone.save()
                    #expect(try phone.note("n1") == merged)
                    try await phone.sync()
                    #expect(try server.note("n1") == merged)
                }
            }
        }
    }
}
