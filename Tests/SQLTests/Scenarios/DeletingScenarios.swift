import Foundation
@testable import SQL
import Testing

extension Scenarios {
    /// Deletions, and deletions meeting edits.
    @Suite struct Deleting {
        @Test func aDeletionReachesTheOtherDevice() throws {
            try Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try Editing.synced()
                try phone.delete(note: "n1")
                try phone.sync()
                // The confirmed deletion leaves nothing behind.
                #expect(try phone.row("n1") == nil)
                #expect(server.json("n1") == nil)
                try mac.sync()
                #expect(try mac.note("n1") == nil)
                #expect(try mac.row("n1") == nil)
            }
        }

        @Test func bothDevicesDeletingTheSameNoteSendOneDeletion() throws {
            try Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try Editing.synced()
                let before: Int = server.saves
                try phone.delete(note: "n1")
                try mac.delete(note: "n1")
                try phone.sync()
                try mac.sync()
                #expect(server.saves == before + 1)
                #expect(try mac.row("n1") == nil)
                #expect(try mac.pending().isEmpty)
            }
        }

        @Test func anEditAgainstADeletionThatSyncedFirstWaitsForTheAppToRestoreIt() throws {
            try Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try Editing.synced()
                try phone.delete(note: "n1")
                try phone.sync()
                try mac.edit(note: "n1") { $0.title = "Mac" }
                try mac.sync()
                // The edit is kept and still reads, but waits: the row says why, and nothing is sent.
                #expect(try mac.note("n1")?.title == "Mac")
                #expect(try mac.row("n1")?.failure == .deletedOnServer)
                #expect(try mac.pending().isEmpty)
                #expect(server.json("n1") == nil)

                // The app restores it by saving it again, unchanged: it goes back as a new record.
                try mac.insert(try #require(try mac.note("n1")))
                #expect(try mac.row("n1")?.failure == nil)
                try mac.sync()
                try phone.sync()
                #expect(try server.note("n1")?.title == "Mac")
                #expect(try phone.note("n1")?.title == "Mac")
            }
        }

        @Test func anEditAgainstADeletionThatSyncedFirstCanBeLetGo() throws {
            try Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try Editing.synced()
                try phone.delete(note: "n1")
                try phone.sync()
                try mac.edit(note: "n1") { $0.title = "Mac" }
                try mac.sync()
                // The app agrees with the deletion: deleting its edit leaves nothing to send.
                try mac.delete(note: "n1")
                try mac.sync()
                #expect(try mac.note("n1") == nil)
                #expect(try mac.pending().isEmpty)
                #expect(server.json("n1") == nil)
            }
        }

        @Test func aDeletionAgainstAnEditThatSyncedFirstWaitsForTheAppToConfirmIt() throws {
            try Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try Editing.synced()
                try mac.edit(note: "n1") { $0.title = "Mac" }
                try mac.sync()
                try phone.delete(note: "n1")
                try phone.sync()
                // The deletion is kept, but waits: the server's edit is not lost to it unseen.
                #expect(try phone.note("n1") == nil)
                #expect(try phone.row("n1")?.failure == .localMergeConflict)
                #expect(try phone.pending().isEmpty)
                #expect(try server.note("n1")?.title == "Mac")

                // The app deletes again, so the deletion wins over the edit.
                try phone.delete(note: "n1")
                try phone.sync()
                try mac.sync()
                #expect(server.json("n1") == nil)
                #expect(try phone.row("n1") == nil)
                #expect(try mac.note("n1") == nil)
            }
        }

        @Test func aDeletionAgainstAnEditThatSyncedFirstCanBeTakenBack() throws {
            try Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try Editing.synced()
                try mac.edit(note: "n1") { $0.title = "Mac" }
                try mac.sync()
                try phone.delete(note: "n1")
                try phone.sync()
                // The app takes the deletion back by saving the server's version, which it reads from the row.
                let theirs: Note = try #require(try phone.row("n1")?.theirs.map { (value: Data) throws -> Note in try JSONBDecoder().decode(Note.self, from: value) })
                try phone.insert(theirs)
                try phone.sync()
                #expect(try phone.note("n1")?.title == "Mac")
                #expect(try phone.pending().isEmpty)
                #expect(try phone.row("n1")?.failure == nil)
                #expect(try server.note("n1")?.title == "Mac")
            }
        }

        @Test func aNoteDeletedAndCreatedAgainReachesTheOtherDevice() throws {
            try Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try Editing.synced()
                try phone.delete(note: "n1")
                try phone.sync()
                try phone.insert(Note(id: "n1", title: "Again"))
                try phone.sync()
                try mac.sync()
                #expect(try server.note("n1")?.title == "Again")
                #expect(try mac.note("n1")?.title == "Again")
                #expect(try mac.pending().isEmpty)
            }
        }

        @Test func aNoteCreatedAndDeletedElsewhereBeforeThisDeviceSyncedNeverAppears() throws {
            try Scenarios.play {
                let server: TestServer = TestServer()
                server.write(#"{"id":"n1","title":"Brief","body":"","likes":0}"#, id: "n1")
                server.write(nil, id: "n1")
                let phone: TestDevice = try TestDevice(server)
                try phone.sync()
                #expect(try phone.rows().isEmpty)
            }
        }
    }
}
