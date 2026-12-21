import Foundation
@testable import SQL
import Testing
import Versioning

extension Scenarios {
    /// Every open sync bug, one story each, its failing assertion wrapped in ``reviewIssue(_:intermittent:sourceLocation:_:)``.
    ///
    /// The suite stays green while a bug is open. When a fix makes a story pass, the wrapper reports an unexpected
    /// pass: move the story to its topical suite without the wrapper. `SQL_REVIEW_STRICT=1` turns every wrapper off.
    ///
    /// SYNC-001, 002, 009 and 010 are cases where the bytes alone cannot tell this device's own upload coming back
    /// from an equal change made elsewhere. SYNC-003 to 006 are confirmations and refusals applied to the wrong
    /// revision.
    @Suite struct KnownIssues {
        /// SYNC-001: both devices add one like to the same count; the second looks like an echo of the first.
        @Test func equalLikesOnTwoDevicesBothCount() throws {
            try Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try Editing.synced()
                try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
                try mac.edit(note: "n1") { $0.likes.rawValue += 1 }
                try phone.sync()
                try mac.sync()
                try phone.sync()
                let likes: Int? = try server.note("n1")?.likes.rawValue
                reviewIssue("SYNC-001") { #expect(likes == 2) }
            }
        }

        /// SYNC-002: the server saves a like but its answer is lost; another like here is then counted twice.
        @Test func aLikeAfterALostAnswerCountsOnce() throws {
            try Scenarios.play {
                let (server, phone, _): (TestServer, TestDevice, TestDevice) = try Editing.synced()
                try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
                _ = try phone.upload()
                try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
                try phone.sync()
                let likes: Int? = try server.note("n1")?.likes.rawValue
                reviewIssue("SYNC-002") { #expect(likes == 2) }
            }
        }

        /// SYNC-003: a note created here is deleted while its first upload is in flight; the confirmation finds
        /// nothing, so the deletion never reaches the server.
        @Test func aDeletionDuringTheFirstUploadStaysDeleted() throws {
            try Scenarios.play {
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server)
                try phone.insert(Note(id: "n1", title: "first"))
                let inFlight: [TestDevice.Upload] = try phone.upload()
                try phone.delete(note: "n1")
                try phone.confirm(inFlight)
                try phone.sync()
                let value: Note? = try phone.note("n1")
                reviewIssue("SYNC-003") { #expect(value == nil) }
                reviewIssue("SYNC-003") { #expect(server.json("n1") == nil) }
            }
        }

        /// SYNC-004: an edit is undone while its upload is in flight; the confirmation shows the undone edit again.
        @Test func anUndoDuringAnUploadIsSentNext() throws {
            try Scenarios.play {
                let (server, phone, _): (TestServer, TestDevice, TestDevice) = try Editing.synced()
                try phone.edit(note: "n1") { $0.title = "sent" }
                let inFlight: [TestDevice.Upload] = try phone.upload()
                try phone.edit(note: "n1") { $0.title = "Title" }
                try phone.confirm(inFlight)
                try phone.sync()
                let title: String? = try server.note("n1")?.title
                reviewIssue("SYNC-004") { #expect(title == "Title") }
            }
        }

        /// SYNC-005: the answer to an upload arrives after a pull already brought a newer version over it.
        @Test func aLateAnswerDoesNotUndoANewerPull() throws {
            try Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try Editing.synced()
                try phone.edit(note: "n1") { $0.title = "sent" }
                let inFlight: [TestDevice.Upload] = try phone.upload()
                try mac.sync()
                try mac.edit(note: "n1") { $0.title = "later" }
                try mac.sync()
                try phone.pull()
                try phone.confirm(inFlight)
                try phone.sync()
                #expect(try server.note("n1")?.title == "later")
                let title: String? = try phone.note("n1")?.title
                reviewIssue("SYNC-005") { #expect(title == "later") }
            }
        }

        /// SYNC-006: the server refuses an edit that was corrected while the refusal was in flight; the refusal
        /// blocks the corrected edit too.
        @Test func aRefusalOfAnOldEditDoesNotBlockTheCorrectedOne() throws {
            try Scenarios.play {
                let (server, phone, _): (TestServer, TestDevice, TestDevice) = try Editing.synced()
                server.refuseNextSave(of: "n1", with: .recordTooLarge)
                try phone.edit(note: "n1") { $0.body = "too long" }
                let inFlight: [TestDevice.Upload] = try phone.upload()
                try phone.edit(note: "n1") { $0.body = "ok" }
                try phone.confirm(inFlight)
                try phone.sync()
                let body: String? = try server.note("n1")?.body
                reviewIssue("SYNC-006") { #expect(body == "ok") }
            }
        }

        /// SYNC-009: two answers arrive in reverse order; the older one rewinds the row to the version before.
        @Test func answersArrivingInReverseKeepTheLastAcceptedVersion() throws {
            try Scenarios.play {
                let (_, phone, _): (TestServer, TestDevice, TestDevice) = try Editing.synced()
                try phone.edit(note: "n1") { $0.title = "First" }
                let first: [TestDevice.Upload] = try phone.upload()
                try phone.pull()
                try #require(try phone.pending().isEmpty)
                try phone.edit(note: "n1") { $0.title = "Second" }
                let second: [TestDevice.Upload] = try phone.upload()
                try phone.confirm(second)
                let latest: Database.Row = try #require(try phone.row("n1"))
                try phone.confirm(first)
                // Checked before another pull could hide the rewind.
                let row: Database.Row = try #require(try phone.row("n1"))
                reviewIssue("SYNC-009") { #expect([row.tag, row.theirs] == [latest.tag, latest.theirs]) }
                #expect(try phone.pending().isEmpty)
            }
        }

        /// SYNC-010: SYNC-002 across a relaunch from the file.
        @Test func aLikeAfterALostAnswerAndARelaunchCountsOnce() throws {
            try Scenarios.play(iterations: 10) {
                try Scenarios.onFile { (url: URL) throws -> Void in
                    let server: TestServer = TestServer()
                    let phone: TestDevice = try TestDevice(server, at: url)
                    try phone.insert(Note(id: "n1", title: "Title", body: "Body"))
                    try phone.sync()
                    try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
                    _ = try phone.upload()
                    try phone.relaunch()
                    try phone.register()
                    try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
                    try phone.sync()
                    let likes: Int? = try server.note("n1")?.likes.rawValue
                    #expect(try phone.note("n1")?.likes.rawValue == likes)
                    reviewIssue("SYNC-010") { #expect(likes == 2) }
                }
            }
        }
    }
}
