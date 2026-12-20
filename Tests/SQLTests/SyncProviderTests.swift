import Foundation
@testable import SQL
import Testing
import Versioning

/// Acceptance criteria for the sync adapter. Keep upload history outside the row.
@Suite struct SyncProviderTests {
    private func accepted(_ phone: TestDevice) throws -> TestDevice.Upload {
        let uploads = try phone.upload()
        try #require(uploads.count == 1)
        guard case .saved = uploads[0].response else {
            throw UnexpectedResponse()
        }
        return uploads[0]
    }

    private struct UnexpectedResponse: Error {}

    @Test func tagOnlyReplyConfirmsOnlyTheSubmittedEdit() throws {
        let (server, phone, _) = try Scenarios.Editing.synced()
        try phone.edit(note: "n1") { $0.title = "Sent" }
        let upload = try accepted(phone)
        guard case .saved(let tag) = upload.response else { throw UnexpectedResponse() }
        try phone.edit(note: "n1") { $0.body = "Later" }
        try phone.confirm([upload])
        let row = try #require(try phone.row("n1"))
        #expect(row.tag == tag)
        #expect(row.theirs == upload.row.value)
        #expect(try phone.pending().count == 1)
        try phone.sync()
        #expect(try server.note("n1")?.title == "Sent")
        #expect(try server.note("n1")?.body == "Later")
        #expect(try phone.pending().isEmpty)
    }

    @Test func duplicateConfirmationPreservesLaterEdit() throws {
        let (server, phone, _) = try Scenarios.Editing.synced()
        try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
        let upload = try accepted(phone)
        try phone.confirm([upload])
        let saves = server.saves
        try phone.confirm([upload])
        #expect(try phone.pending().isEmpty)
        try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
        try phone.confirm([upload])
        #expect(try phone.note("n1")?.likes.rawValue == 2)
        #expect(try phone.pending().count == 1)
        try phone.sync()
        #expect(try server.note("n1")?.likes.rawValue == 2)
        #expect(server.saves == saves + 1)
    }

    @Test func reversedRepliesKeepLastAcceptedVersion() throws {
        let (_, phone, _) = try Scenarios.Editing.synced()
        try phone.edit(note: "n1") { $0.title = "First" }
        let first = try accepted(phone)
        try phone.pull()
        try #require(try phone.pending().isEmpty)
        try phone.edit(note: "n1") { $0.title = "Second" }
        let second = try accepted(phone)
        try phone.confirm([second])
        let latest = try #require(try phone.row("n1"))
        try #require(try phone.note("n1")?.title == "Second")
        try phone.confirm([first])
        // Inspect before another pull can hide a rollback.
        let row = try #require(try phone.row("n1"))
        reviewIssue("SYNC-009") {
            #expect([row.tag, row.theirs] == [latest.tag, latest.theirs])
        }
        #expect(try phone.pending().isEmpty)
    }

    @Test func canonicalServerValueSurvivesLaterLocalEdit() throws {
        let (server, phone, _) = try Scenarios.Editing.synced()
        try phone.edit(note: "n1") { $0.title = " Sent " }
        let pending = try #require(try phone.pending().first)
        // Simulate trimming before storage. The receipt names the canonical version.
        let response = server.save(type: pending.type, id: pending.row.id,
            json: #"{"id":"n1","title":"Sent","body":"Body","likes":0}"#, expecting: pending.row.tag)
        guard case .saved = response else { throw UnexpectedResponse() }
        try phone.edit(note: "n1") { $0.body = "Later" }
        try phone.confirm([(pending.type, pending.row, response)])
        try phone.pull()
        #expect(try phone.note("n1")?.body == "Later")
        try phone.push()
        let stored = try server.note("n1")
        #expect(stored?.body == "Later")
        #expect(stored?.title == "Sent")
    }

    @Test(arguments: [false, true])
    func reopenAfterLostReply(editAgain: Bool) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("notes.sqlite")
        let server = TestServer()
        do {
            let phone = try TestDevice(server, at: url)
            try phone.insert(Note(id: "n1", title: "Title", body: "Body"))
            try phone.sync()
            try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
            _ = try accepted(phone)
            try phone.database.close()
        }
        let saves = server.saves
        let relaunched = try TestDevice(server, at: url)
        try relaunched.register()
        try #require(try relaunched.pending().count == 1)
        if editAgain {
            try relaunched.edit(note: "n1") { $0.likes.rawValue += 1 }
        }
        try relaunched.sync()
        let local = try relaunched.note("n1")?.likes.rawValue
        let remote = try server.note("n1")?.likes.rawValue
        #expect(local == remote)
        if editAgain {
            reviewIssue("SYNC-010") { #expect(remote == 2) }
        } else {
            #expect(remote == 1)
        }
        #expect(server.saves == saves + (editAgain ? 1 : 0))
        #expect(try relaunched.pending().isEmpty)
        try relaunched.database.close()
    }
}
