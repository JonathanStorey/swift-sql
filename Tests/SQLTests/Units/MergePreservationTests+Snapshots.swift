import Foundation
@testable import SQL
import Testing
import Versioning

extension MergePreservationTests {

    @Test func unknownFieldsFollowTheCheckoutAndServerAncestor() async throws {
        let server = TestServer()
        let phone = try TestDevice(server)
        func color(_ data: Data?) throws -> JSONRepresentation? {
            guard let data else { return nil }
            return try JSONBDecoder().decode(JSONRepresentation.self, from: data)["color"]
        }

        server.write(#"{"id":"n1","title":"T","body":"","likes":0,"color":"red"}"#, id: "n1")
        try phone.register()
        try await phone.pull()
        let downloaded = try #require(try phone.row("n1"))
        #expect(try color(downloaded.theirs) == .string("red"))
        #expect(downloaded.base == nil && downloaded.ours == nil)
        try phone.draftEdit(note: "n1") { $0.title = "edited" }
        let draft = try #require(try phone.drafts().first)
        #expect(draft.base == downloaded.theirs)
        #expect(draft.schema == nil)
        #expect(try color(draft.ours) == nil)
        try phone.save()
        let pending = try #require(try phone.row("n1"))
        #expect(pending.theirs == downloaded.theirs)
        #expect(try color(pending.ours) == .string("red"))
        #expect(pending.base == nil && pending.schema == nil)

        // Download before registration so we can inspect the pending three-way merge.
        try phone.relaunch()
        server.write(#"{"id":"n1","title":"T","body":"","likes":0,"color":"blue"}"#, id: "n1")
        try await phone.pull()
        let waiting = try #require(try phone.row("n1"))
        #expect(waiting.base == downloaded.theirs)
        #expect(waiting.ours == pending.ours)
        #expect(try color(waiting.theirs) == .string("blue"))

        try phone.register()
        let merged = try #require(try phone.row("n1"))
        #expect(merged.base == nil && merged.schema == nil)
        #expect(merged.theirs == waiting.theirs)
        #expect(try color(merged.ours) == .string("blue"))
        #expect(try phone.note("n1")?.title == "edited")
        try await phone.push()
        let confirmed = try #require(try phone.row("n1"))
        #expect(confirmed.theirs == merged.ours)
        #expect(confirmed.ours == nil && confirmed.base == nil)
        #expect(confirmed.schema == nil)
        try phone.draftEdit(note: "n1") { $0.body = "another edit" }
        #expect(try phone.drafts().first?.base == confirmed.theirs)
    }

    @Test func checkoutSchemaFollowsBaseUntilSave() async throws {
        let server = TestServer()
        let phone = try TestDevice(server)
        let known = try Database.schema(for: Note.self).id
        phone.draft(Note(id: "n1", title: "Local"))
        let created = try #require(try phone.drafts().first)
        #expect(created.base == nil && created.schema == nil)
        try phone.save()
        #expect(try phone.row("n1")?.schema == known)
        try await phone.push()
        try phone.draftEdit(note: "n1") { $0.title = "Edited" }
        let original = try #require(try phone.drafts().first)
        #expect(original.schema == known)
        server.write(#"{"id":"n1","title":"Local","body":"","likes":0,"color":"red"}"#, id: "n1")
        try await phone.pull()
        try phone.draftEdit(note: "n1") { $0.body = "Again" }
        let repeated = try #require(try phone.drafts().first)
        #expect(repeated.schema == known && repeated.base == original.base)
        try phone.save()
        let stored = try #require(try phone.row("n1"))
        #expect(stored.schema == nil)
        #expect(try stored.json?.contains(#""color":"red""#) == true)
        try phone.draftEdit(note: "n1") { $0.title = "Final" }
        let unknown = try #require(try phone.drafts().first)
        #expect(unknown.schema == nil && unknown.base == stored.ours)
        try phone.save()
        #expect(try phone.row("n1")?.json?.contains(#""color":"red""#) == true)
    }
}
