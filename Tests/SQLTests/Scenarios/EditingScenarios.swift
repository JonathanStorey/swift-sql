import Foundation
@testable import SQL
import Testing

extension Scenarios {
    /// Edits on one device or two, and how they merge.
    @Suite struct Editing {
        /// A server and two devices that both hold `note`, in sync.
        static func synced(_ note: Note = Note(id: "n1", title: "Title", body: "Body")) async throws -> (server: TestServer, phone: TestDevice, mac: TestDevice) {
            let server: TestServer = TestServer()
            let phone: TestDevice = try TestDevice(server)
            let mac: TestDevice = try TestDevice(server)
            try phone.insert(note)
            try await phone.sync()
            try await mac.sync()
            return (server: server, phone: phone, mac: mac)
        }

        @Test func anEditReachesTheOtherDevice() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.edit(note: "n1") { $0.title = "Edited" }
                try await phone.sync()
                try await mac.sync()
                #expect(try mac.note("n1")?.title == "Edited")
                #expect(try server.note("n1")?.title == "Edited")
                #expect(try mac.waiting().isEmpty)
            }
        }

        @Test func editsToDifferentFieldsOnTwoDevicesBothSurvive() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.edit(note: "n1") { $0.title = "Phone's title" }
                try mac.edit(note: "n1") { $0.body = "Mac's body" }
                try await phone.sync()
                // The mac merges three ways from the version both edited, then sends the merge.
                try await mac.sync()
                try await phone.sync()
                let merged: Note = Note(id: "n1", title: "Phone's title", body: "Mac's body")
                #expect(try server.note("n1") == merged)
                #expect(try phone.note("n1") == merged)
                #expect(try mac.note("n1") == merged)
            }
        }

        @Test func conflictingEditsKeepTheEditOfTheDeviceThatSyncsLast() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.edit(note: "n1") { $0.title = "Phone" }
                try mac.edit(note: "n1") { $0.title = "Mac" }
                try await phone.sync()
                // The merge favors the device doing it, whose edit is the newer as far as it knows.
                try await mac.sync()
                try await phone.sync()
                #expect(try server.note("n1")?.title == "Mac")
                #expect(try phone.note("n1")?.title == "Mac")
            }
        }

        @Test func likesOnTwoDevicesAddUp() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced(Note(id: "n1", title: "Title", likes: 3))
                try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
                try mac.edit(note: "n1") { $0.likes.rawValue += 2 }
                try await phone.sync()
                try await mac.sync()
                try await phone.sync()
                #expect(try server.note("n1")?.likes.rawValue == 6)
                #expect(try phone.note("n1")?.likes.rawValue == 6)
                #expect(try mac.note("n1")?.likes.rawValue == 6)
            }
        }

        @Test func manyEditsWhileOfflineUploadOnce() async throws {
            try await Scenarios.play {
                let (server, phone, _): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                let before: Int = server.saves
                for count: Int in 1...10 { try phone.edit(note: "n1") { $0.likes.rawValue = count } }
                try await phone.sync()
                #expect(server.saves == before + 1)
                #expect(try server.note("n1")?.likes.rawValue == 10)
            }
        }

        @Test func aDeviceThatSyncsWithNothingNewSendsNothing() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                let before: Int = server.saves
                try await phone.sync()
                try await mac.sync()
                try await phone.sync()
                #expect(server.saves == before)
            }
        }

        @Test func aDeviceThatWasAwayCatchesUpOnManyVersions() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                for count: Int in 1...10 {
                    try phone.edit(note: "n1") { $0.title = "Version \(count)" }
                    try await phone.sync()
                }
                try await mac.sync()
                #expect(try mac.note("n1")?.title == "Version 10")
                // Created as version 1, then edited ten times.
                #expect(try mac.row("n1")?.tag == TestServer.tag(11))
                #expect(try server.note("n1")?.title == "Version 10")
                #expect(try mac.waiting().isEmpty)
            }
        }

        @Test func anEditMadeWhileAnotherDeviceSyncedTwiceMergesFromTheFirstBase() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try mac.edit(note: "n1") { $0.body = "Mac's body" }
                try phone.edit(note: "n1") { $0.title = "First" }
                try await phone.sync()
                try phone.edit(note: "n1") { $0.title = "Second" }
                try await phone.sync()
                // The mac missed two versions; it merges its edit onto the latest from the version it edited.
                try await mac.sync()
                try await phone.sync()
                let merged: Note = Note(id: "n1", title: "Second", body: "Mac's body")
                #expect(try server.note("n1") == merged)
                #expect(try phone.note("n1") == merged)
            }
        }
    }
}
