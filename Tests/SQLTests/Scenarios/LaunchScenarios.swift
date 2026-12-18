import Foundation
@testable import SQL
import Testing

extension Scenarios {
    /// What a new launch finds, and pages that fail partway.
    @Suite struct Launching {
        @Test func aMergeThatArrivedBeforeTheTypeWasRegisteredSettlesAtLaunch() throws {
            try Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try Editing.synced()
                try phone.edit(note: "n1") { $0.title = "Phone's title" }
                // A new launch: the download comes before the app has used Note, so the merge waits.
                phone.relaunch()
                try mac.edit(note: "n1") { $0.body = "Mac's body" }
                try mac.sync()
                try phone.pull()
                #expect(try phone.row("n1")?.needsMerge == true)
                // A row waiting to merge is not sent: what it would send is not settled yet.
                #expect(try phone.pending().isEmpty)
                try phone.register()
                try phone.push()
                try mac.sync()
                let merged: Note = Note(id: "n1", title: "Phone's title", body: "Mac's body")
                #expect(try server.note("n1") == merged)
                #expect(try mac.note("n1") == merged)
            }
        }

        @Test func aLaunchWithNothingChangedFindsEveryNoteSettled() throws {
            try Scenarios.play(iterations: 10) {
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server)
                for index: Int in 0..<100 { try phone.insert(Note(id: "n\(index)", title: "Note \(index)")) }
                try phone.sync()
                let before: Set<Database.Row> = Set(try phone.rows())
                phone.relaunch()
                try phone.register()
                // The launch pass reads every row and writes none.
                #expect(Set(try phone.rows()) == before)
            }
        }

        @Test func aPageWithARecordThatIsNotJSONRollsBackWhole() throws {
            try Scenarios.play {
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server)
                server.write(#"{"id":"n1","title":"Fine","body":"","likes":0}"#, id: "n1")
                server.write(#"{"id":"#, id: "n2")
                #expect(throws: (any Error).self) { try phone.pull() }
                // Nothing of the page was kept, its token included, so the next pull asks for all of it again.
                #expect(try phone.rows().isEmpty)
                #expect(try phone.database.transaction { (connection: inout Database.Connection) throws -> Data? in try connection.fetchToken() } == nil)
                server.write(#"{"id":"n2","title":"Fixed","body":"","likes":0}"#, id: "n2")
                try phone.pull()
                #expect(try phone.note("n1")?.title == "Fine")
                #expect(try phone.note("n2")?.title == "Fixed")
            }
        }
    }
}
