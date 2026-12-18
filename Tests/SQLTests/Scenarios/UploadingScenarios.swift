import Foundation
@testable import SQL
import Testing

extension Scenarios {
    /// Uploads: changes made while one is in flight, saves the server turns away, and uploads coming back.
    @Suite struct Uploading {
        @Test func anEditDuringAnUploadIsSentNext() throws {
            try Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try Editing.synced()
                try phone.edit(note: "n1") { $0.title = "First" }
                let inFlight: [TestDevice.Upload] = try phone.upload()
                try phone.edit(note: "n1") { $0.title = "Second" }
                try phone.confirm(inFlight)
                // What was sent is the server's version now, and the newer edit waits to go over it.
                let row: Database.Row = try #require(try phone.row("n1"))
                #expect(row.needsUpload && row.tag == TestServer.tag(2))
                #expect(try phone.note("n1")?.title == "Second")
                try phone.push()
                try mac.sync()
                #expect(try server.note("n1")?.title == "Second")
                #expect(try mac.note("n1")?.title == "Second")
            }
        }

        @Test func aDeletionDuringAnUploadIsSentNext() throws {
            try Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try Editing.synced()
                try phone.edit(note: "n1") { $0.title = "First" }
                let inFlight: [TestDevice.Upload] = try phone.upload()
                try phone.delete(note: "n1")
                try phone.confirm(inFlight)
                #expect(try phone.note("n1") == nil)
                try phone.push()
                try mac.sync()
                #expect(server.json("n1") == nil)
                #expect(try phone.row("n1") == nil)
                #expect(try mac.row("n1") == nil)
            }
        }

        @Test func aStaleUploadMeetsAConflictAndMergesOnTheNextSync() throws {
            try Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try Editing.synced()
                try phone.edit(note: "n1") { $0.title = "Phone's title" }
                try mac.edit(note: "n1") { $0.body = "Mac's body" }
                try phone.sync()
                // The mac sends without fetching first: its version is stale, so the server turns it away.
                let refused: [TestDevice.Upload] = try mac.upload()
                try mac.confirm(refused)
                #expect(try mac.pending().count == 1)
                #expect(try server.note("n1")?.body == "Body")
                try mac.sync()
                try phone.sync()
                let merged: Note = Note(id: "n1", title: "Phone's title", body: "Mac's body")
                #expect(try server.note("n1") == merged)
                #expect(try phone.note("n1") == merged)
            }
        }

        @Test func itsOwnUploadComingBackChangesNothing() throws {
            try Scenarios.play {
                let (server, phone, _): (TestServer, TestDevice, TestDevice) = try Editing.synced(Note(id: "n1", title: "Title", likes: 1))
                try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
                try phone.sync()
                let before: Database.Row? = try phone.row("n1")
                // The feed hands every change again, this device's own upload included.
                try phone.forgetToken()
                try phone.sync()
                #expect(try phone.row("n1") == before)
                #expect(try phone.note("n1")?.likes.rawValue == 2)
                #expect(try server.note("n1")?.likes.rawValue == 2)
                #expect(try phone.pending().isEmpty)
            }
        }

        @Test func theSameChangesDeliveredTwiceChangeNothing() throws {
            try Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try Editing.synced()
                try phone.edit(note: "n1") { $0.title = "Phone's title" }
                try mac.edit(note: "n1") { $0.likes.rawValue += 1 }
                try phone.sync()
                try mac.sync()
                let before: Int = server.saves
                let row: Database.Row? = try mac.row("n1")
                try mac.forgetToken()
                try mac.sync()
                #expect(server.saves == before)
                #expect(try mac.row("n1") == row)
            }
        }

        @Test func aRefusedNoteWaitsUntilTheAppChangesIt() throws {
            try Scenarios.play {
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server)
                server.refuseNextSave(of: "n1", with: .recordTooLarge)
                try phone.insert(Note(id: "n1", title: "Title", body: String(repeating: "Long ", count: 100)))
                try phone.sync()
                #expect(try phone.row("n1")?.failure == .recordTooLarge)
                #expect(try phone.pending().isEmpty)
                // Saving the same note again changes nothing, so the refusal stands.
                try phone.insert(try #require(try phone.note("n1")))
                #expect(try phone.row("n1")?.failure == .recordTooLarge)
                // A change clears it, and the note goes up.
                try phone.edit(note: "n1") { $0.body = "Short" }
                try phone.sync()
                #expect(try phone.row("n1")?.failure == nil)
                #expect(try server.note("n1")?.body == "Short")
            }
        }
    }
}
