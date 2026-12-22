import Foundation
@testable import SQL
import Testing

extension Scenarios {
    /// Edits kept as drafts in a context before the app saves them, and what reaches the database under them.
    @Suite struct Drafting {
        @Test func aDraftReachesTheServerOnlyAfterSaving() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server)
                let mac: TestDevice = try TestDevice(server)
                let note: Note = Note(id: "n1", title: "Groceries")
                phone.draft(note)
                try await phone.sync()
                #expect(server.saves == 0)
                // Not stored until saved, while the main context reads its draft.
                #expect(try phone.row("n1") == nil)
                #expect(try phone.note("n1") == note)
                try phone.save()
                #expect(try phone.drafts().isEmpty)
                try await phone.sync()
                try await mac.sync()
                #expect(try mac.note("n1") == note)
            }
        }

        @Test func aNoteDraftedAndDeletedBeforeSavingNeverReachesTheServer() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server)
                phone.draft(Note(id: "n1", title: "Mistake"))
                phone.draftDeletion(of: "n1")
                try phone.save()
                try await phone.sync()
                #expect(server.saves == 0)
                #expect(try phone.rows().isEmpty)
            }
        }

        @Test func aDraftedEditKeepsAChangeThatArrivedBeforeSaving() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.draftEdit(note: "n1") { $0.title = "Phone's title" }
                try mac.edit(note: "n1") { $0.body = "Mac's body" }
                try await mac.sync()
                try await phone.pull()
                // Saving merges the draft from the version it was made from with what arrived since.
                try phone.save()
                try await phone.sync()
                try await mac.sync()
                let merged: Note = Note(id: "n1", title: "Phone's title", body: "Mac's body")
                #expect(try server.note("n1") == merged)
                #expect(try mac.note("n1") == merged)
            }
        }

        @Test func aDraftShowsBothChangesOnlyAfterSave() async throws {
            try await Scenarios.play {
                let (_, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.draftEdit(note: "n1") { $0.title = "Phone's title" }
                try mac.edit(note: "n1") { $0.body = "Mac's body" }
                try await mac.sync()
                try await phone.pull()
                #expect(try phone.note("n1") == Note(id: "n1", title: "Phone's title", body: "Body"))
                let base: Note? = try phone.drafts().first?.base.map { (base: Data) throws -> Note in try JSONBDecoder().decode(Note.self, from: base) }
                #expect(base == Note(id: "n1", title: "Title", body: "Body"))
                try phone.save()
                #expect(try phone.note("n1") == Note(id: "n1", title: "Phone's title", body: "Mac's body"))
            }
        }

        @Test func aValueHeldBeforeADownloadSavesOnlyItsOwnChanges() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                guard var held: Note = try phone.note("n1") else {
                    Issue.record("The phone has no note.")
                    return
                }
                held.title = "First"
                phone.draft(held)
                try mac.edit(note: "n1") { $0.body = "Mac's body" }
                try await mac.sync()
                try await phone.pull()
                // The app saves the struct it held, body unchanged since it read it: the server's body survives.
                held.title = "Second"
                phone.draft(held)
                try phone.save()
                try await phone.sync()
                #expect(try server.note("n1") == Note(id: "n1", title: "Second", body: "Mac's body"))
            }
        }

        @Test func likesDraftedOnTwoDevicesAddUp() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced(Note(id: "n1", title: "Title", likes: 3))
                // The same change on both devices, one like each, still adds up.
                try phone.draftEdit(note: "n1") { $0.likes.rawValue += 1 }
                try mac.edit(note: "n1") { $0.likes.rawValue += 1 }
                try await mac.sync()
                try await phone.pull()
                try phone.save()
                try await phone.sync()
                #expect(try server.note("n1")?.likes.rawValue == 5)
            }
        }

        @Test func aDraftedDeletionOfANoteEditedElsewhereFailsToSave() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                phone.draftDeletion(of: "n1")
                try mac.edit(note: "n1") { $0.title = "Mac's title" }
                try await mac.sync()
                try await phone.pull()
                #expect(throws: Database.Failure.localMergeConflict) { try phone.save() }
                #expect(try phone.drafts().first?.failure == .localMergeConflict)
                // The app takes the other device's version back, read through a context without the failed draft,
                // and the save goes through.
                guard let kept: Note = try Database.Context(phone.database).fetch(Note.self, id: "n1") else {
                    Issue.record("The phone lost the note.")
                    return
                }
                phone.draft(kept)
                try phone.save()
                #expect(try phone.drafts().isEmpty)
                try await phone.sync()
                #expect(try server.note("n1")?.title == "Mac's title")
            }
        }

        @Test func aDraftedEditOfANoteDeletedElsewhereIsRestoredOnSave() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.draftEdit(note: "n1") { $0.title = "Still needed" }
                try mac.delete(note: "n1")
                try await mac.sync()
                try await phone.pull()
                // An edit is not lost to a deletion: saving brings the note back as new.
                try phone.save()
                try await phone.sync()
                #expect(try server.note("n1")?.title == "Still needed")
            }
        }

        @Test func manyDraftsSaveInOneTransaction() async throws {
            try await Scenarios.play(iterations: 10) {
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server)
                for index: Int in 0..<100 { phone.draft(Note(id: "n\(index)", title: "Note \(index)")) }
                try phone.save()
                #expect(try phone.drafts().isEmpty)
                try await phone.sync()
                #expect(server.saves == 100)
            }
        }
    }
}
