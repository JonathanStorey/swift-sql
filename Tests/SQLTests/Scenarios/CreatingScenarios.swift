import Foundation
@testable import SQL
import Testing

extension Scenarios {
    /// New notes, from one device or two.
    @Suite struct Creating {
        @Test func aNoteCreatedOnOneDeviceReachesTheOther() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server)
                let mac: TestDevice = try TestDevice(server)
                let note: Note = Note(id: "n1", title: "Groceries")
                try phone.insert(note)
                try await phone.sync()
                try await mac.sync()
                #expect(try mac.note("n1") == note)
                #expect(try server.note("n1") == note)
                // Both in sync: nothing left to send.
                #expect(try phone.waiting().isEmpty)
                #expect(try mac.waiting().isEmpty)
            }
        }

        @Test func aNoteCreatedOnBothDevicesWithOneIDKeepsTheLastToSync() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server)
                let mac: TestDevice = try TestDevice(server)
                try phone.insert(Note(id: "n1", title: "Phone", body: "From the phone"))
                let fromMac: Note = Note(id: "n1", title: "Mac", body: "From the mac")
                try mac.insert(fromMac)
                try await phone.sync()
                // The mac merges two ways from nothing, keeping its own side of every conflict, then sends it.
                try await mac.sync()
                try await phone.sync()
                #expect(try server.note("n1") == fromMac)
                #expect(try phone.note("n1") == fromMac)
                #expect(try mac.note("n1") == fromMac)
            }
        }

        @Test func manyNotesCreatedOfflineAllUploadInOneSync() async throws {
            try await Scenarios.play(iterations: 10) {
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server)
                let mac: TestDevice = try TestDevice(server)
                for index: Int in 0..<100 { try phone.insert(Note(id: "n\(index)", title: "Note \(index)")) }
                try await phone.sync()
                #expect(server.saves == 100)
                try await mac.sync()
                #expect(try mac.note("n42")?.title == "Note 42")
                #expect(try mac.rows().count == 100)
                #expect(try phone.waiting().isEmpty)
            }
        }

        @Test func aNoteCreatedAndDeletedBeforeSyncingNeverReachesTheServer() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server)
                try phone.insert(Note(id: "n1", title: "Mistake"))
                try phone.delete(note: "n1")
                // Never synced, so there is nothing to tell the server: the row is gone.
                #expect(try phone.row("n1") == nil)
                try await phone.sync()
                #expect(server.saves == 0)
                #expect(server.json("n1") == nil)
            }
        }

        @Test func aNoteFromAnotherDeviceArrivesBeforeTheAppEverUsesItsType() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                server.write(#"{"id":"n1","title":"Groceries","body":"","likes":0}"#, id: "n1")
                let phone: TestDevice = try TestDevice(server)
                // Nothing on this device has used Note yet, so the download is stored as it came.
                try await phone.pull()
                #expect(try phone.row("n1")?.schema == nil)
                // A read settles it in memory and writes nothing.
                #expect(try phone.note("n1")?.title == "Groceries")
                #expect(try phone.row("n1")?.schema == nil)
                // Registering the type, as the app's first save or its launch does, settles the row.
                try phone.register()
                #expect(try phone.row("n1")?.schema != nil)
                #expect(try phone.waiting().isEmpty)
            }
        }
    }
}
