import Foundation
@testable import SQL
import Testing
import Versioning

extension MergePreservationTests {

    @Test func unknownFieldsFollowTheCheckoutAndServerAncestor() throws {
        let server = TestServer()
        let phone = try TestDevice(server)
        func color(_ data: Data?) throws -> JSONRepresentation? {
            guard let data else { return nil }
            return try JSONBDecoder().decode(JSONRepresentation.self, from: data)["color"]
        }

        server.write(#"{"id":"n1","title":"T","body":"","likes":0,"color":"red"}"#, id: "n1")
        try phone.register()
        try phone.pull()
        let downloaded = try #require(try phone.row("n1"))
        #expect(try color(downloaded.theirs) == .string("red"))
        #expect(downloaded.base == nil && downloaded.ours == nil)
        try phone.draftEdit(note: "n1") { $0.title = "edited" }
        let draft = try #require(try phone.drafts().first)
        #expect(draft.base == downloaded.theirs)
        #expect(try color(draft.ours) == nil)
        try phone.save()
        let pending = try #require(try phone.row("n1"))
        #expect(pending.theirs == downloaded.theirs)
        #expect(try color(pending.ours) == .string("red"))
        #expect(pending.base == nil && pending.schema == nil)

        // Download before registration so we can inspect the pending three-way merge.
        phone.relaunch()
        server.write(#"{"id":"n1","title":"T","body":"","likes":0,"color":"blue"}"#, id: "n1")
        try phone.pull()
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
        try phone.push()
        let confirmed = try #require(try phone.row("n1"))
        #expect(confirmed.theirs == merged.ours)
        #expect(confirmed.ours == nil && confirmed.base == nil)
        #expect(confirmed.schema == nil)
        try phone.draftEdit(note: "n1") { $0.body = "another edit" }
        #expect(try phone.drafts().first?.base == confirmed.theirs)
    }
}
