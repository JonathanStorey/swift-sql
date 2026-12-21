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
    /// SYNC-001, 002 and 010 are cases where the bytes alone cannot tell this device's own upload coming back from an
    /// equal change made elsewhere. SYNC-003 to 006 and 009, confirmations and refusals applied to the wrong revision,
    /// are fixed and are stories in ``Uploading``.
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
