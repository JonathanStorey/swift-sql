import Foundation
@testable import SQL
import Testing

extension Scenarios {
    /// Another version of the app on another device: notes with fields this version lacks, notes it cannot read,
    /// and a server's own spelling of the JSON.
    @Suite struct Versions {
        @Test func aNewerVersionsFieldIsKeptWhenThisVersionEditsTheNote() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server)
                // A newer version, on another device, added a color.
                server.write(#"{"id":"n1","title":"Title","body":"","likes":0,"color":"red"}"#, id: "n1")
                try await phone.sync()
                #expect(try phone.note("n1")?.title == "Title")
                // The row is valid but holds a field this version lacks, so it stays unstamped and keeps the color.
                #expect(try phone.row("n1")?.schema == nil)
                try phone.edit(note: "n1") { $0.title = "Edited" }
                try await phone.sync()
                let saved: String = try #require(server.json("n1"))
                #expect(saved.contains(#""color":"red""#))
                #expect(try server.note("n1")?.title == "Edited")
            }
        }

        @Test func aNewerVersionsChangeToAFieldThisVersionLacksMergesWithAnEditHere() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server)
                server.write(#"{"id":"n1","title":"Title","body":"","likes":0,"color":"red"}"#, id: "n1")
                try await phone.sync()
                try phone.edit(note: "n1") { $0.title = "Edited" }
                // Meanwhile the newer version changes only the color.
                server.write(#"{"id":"n1","title":"Title","body":"","likes":0,"color":"blue"}"#, id: "n1")
                try await phone.sync()
                let saved: String = try #require(server.json("n1"))
                #expect(saved.contains(#""color":"blue""#))
                #expect(try server.note("n1")?.title == "Edited")
            }
        }

        @Test func aNoteThisVersionCannotReadIsLeftAloneUntilItCan() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server)
                // Registered at launch, so each download is checked as it is saved: reading never writes.
                try phone.register()
                // Another version made the title a number.
                server.write(#"{"id":"n1","title":7,"body":"","likes":0}"#, id: "n1")
                try await phone.sync()
                #expect(try phone.note("n1") == nil)
                #expect(try phone.row("n1")?.failure == .schemaMismatch)
                #expect(try phone.waiting().isEmpty)
                #expect(server.saves == 0)
                // The record is fixed elsewhere, and reads here once it arrives.
                server.write(#"{"id":"n1","title":"Seven","body":"","likes":0}"#, id: "n1")
                try await phone.sync()
                #expect(try phone.note("n1")?.title == "Seven")
                #expect(try phone.row("n1")?.failure == nil)
            }
        }

        @Test func aServersOwnSpellingOfTheJSONSettles() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server)
                try phone.register()
                // Keys in another order, and a whole number written as a decimal.
                server.write(#"{"likes":2.0,"body":"","title":"Title","id":"n1"}"#, id: "n1")
                try await phone.sync()
                #expect(try phone.row("n1")?.schema == (try Database.schema(for: Note.self).id))
                #expect(try phone.note("n1")?.likes.rawValue == 2)
                #expect(try phone.waiting().isEmpty)
            }
        }

        /// A server's own key order is not an edit here: reinserting the note it sent uploads nothing.
        @Test func aServersReorderedFieldsAreNotAnEditHere() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server)
                server.write(#"{"likes":0,"body":"","title":"Title","id":"n1"}"#, id: "n1")
                try await phone.pull()
                try phone.insert(try #require(try phone.note("n1")))
                #expect(try phone.waiting().isEmpty)
            }
        }

        /// A field a newer version adds while a draft is held here survives that save and the next one.
        @Test func aFieldAddedWhileADraftWasHeldSurvivesTwoSaves() async throws {
            try await Scenarios.play {
                let (server, phone, _): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.draftEdit(note: "n1") { $0.title = "first" }
                server.write(#"{"id":"n1","title":"Title","body":"Body","likes":0,"color":"red"}"#, id: "n1")
                try await phone.pull()
                try phone.save()
                #expect(try phone.row("n1")?.json?.contains("color") == true)
                #expect(try phone.row("n1")?.schema == nil)
                try phone.edit(note: "n1") { $0.title = "second" }
                try await phone.sync()
                #expect(server.json("n1")?.contains(#""color":"red""#) == true)
            }
        }
    }
}
