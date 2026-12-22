import Foundation
@testable import SQL
import Testing
import Versioning

extension Scenarios {
    /// Server records the app must not trust: JSON naming another note than its record, or a field this version
    /// cannot read. Each is kept as the server sent it, stamped, kept out of lists and uploads, and read again once a
    /// corrected version arrives.
    @Suite struct Quarantining {
        /// A record whose JSON names another id is kept, stamped `schemaMismatch`, and never shown, whether
        /// the type was registered before it arrived or after.
        @Test(arguments: [true, false])
        func aRecordNamingAnotherIDIsQuarantinedUntilCorrected(registeredFirst: Bool) async throws {
            try await Scenarios.play(variant: registeredFirst ? "registered first" : "registered later") {
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server)
                if registeredFirst { try phone.register() }
                server.write(#"{"id":"other","title":"A","body":"","likes":0}"#, id: "n1")
                server.write(#"{"id":"n2","title":"B","body":"","likes":0}"#, id: "n2")
                try await phone.pull()
                let raw: Data = try #require(try phone.row("n1")?.theirs)
                #expect(try phone.notes(limit: 1).map(\.id) == ["n2"])
                if !registeredFirst { try phone.register() }
                let quarantined: Database.Row = try #require(try phone.row("n1"))
                #expect(quarantined.failure == .schemaMismatch)
                #expect(quarantined.schema == nil)
                #expect(quarantined.theirs == raw)
                // The app cannot save over it until the server corrects it.
                phone.draft(Note(id: "n1", title: "Replacement"))
                #expect(throws: Database.Failure.schemaMismatch) { try phone.save() }
                phone.database.mainContext.rollback()
                #expect(try phone.notes().map(\.id) == ["n2"])
                server.write(#"{"id":"n1","title":"A","body":"","likes":0}"#, id: "n1")
                try await phone.pull()
                #expect(try phone.row("n1")?.failure == nil)
                #expect(try phone.note("n1")?.title == "A")
            }
        }

        /// A mismatched record arriving over an edit here never merges into it: the edit and its base stay.
        @Test func aRecordNamingAnotherIDNeverMergesIntoAnEditHere() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server)
                try phone.register()
                server.write(#"{"id":"n1","title":"A","body":"","likes":0}"#, id: "n1")
                try await phone.pull()
                try phone.edit(note: "n1") { $0.title = "Local" }
                let before: Database.Row = try #require(try phone.row("n1"))
                server.write(#"{"id":"other","title":"A","body":"wrong","likes":0}"#, id: "n1")
                try await phone.pull()
                let after: Database.Row = try #require(try phone.row("n1"))
                #expect(after.failure == .schemaMismatch)
                #expect(after.ours == before.ours)
                #expect(after.base == before.theirs)
                #expect(try phone.note("n1")?.title == "Local")
                #expect(try phone.notes().first?.body == "")
                #expect(try phone.waiting().isEmpty)
            }
        }

        /// A point read of a mismatched record never returns a note with another id.
        @Test func aRecordNamingAnotherIDIsNeverReadUnderTheWrongID() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server)
                try phone.register()
                server.write(#"{"id":"other","title":"Title","body":"","likes":0}"#, id: "n1")
                try await phone.pull()
                let note: Note? = try phone.note("n1")
                #expect(note == nil || note?.id == "n1")
            }
        }

        /// An unreadable record at the head of a page does not use up the page's limit.
        @Test func anUnreadableRecordDoesNotStarveAPage() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server)
                try phone.register()
                server.write(#"{"id":"n1","title":"A","body":42,"likes":0}"#, id: "n1")
                server.write(#"{"id":"n2","title":"B","body":"","likes":0}"#, id: "n2")
                try await phone.pull()
                #expect(try phone.notes().map(\.id) == ["n2"])
                #expect(try phone.notes(limit: 1).map(\.id) == ["n2"])
                // A count is SQL's and includes the unreadable row.
                #expect(try phone.database.mainContext.fetchCount(Note.self) == 2)
            }
        }
    }
}
