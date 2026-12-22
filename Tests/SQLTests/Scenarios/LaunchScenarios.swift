import Foundation
@testable import SQL
import Testing

extension Scenarios {
    /// What a new launch finds, and pages that fail partway.
    @Suite struct Launching {
        @Test func aMergeThatArrivedBeforeTheTypeWasRegisteredSettlesAtLaunch() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.edit(note: "n1") { $0.title = "Phone's title" }
                // A new launch: the download comes before the app has used Note, so the merge waits.
                try phone.relaunch()
                try mac.edit(note: "n1") { $0.body = "Mac's body" }
                try await mac.sync()
                try await phone.pull()
                #expect(try phone.row("n1")?.needsMerge == true)
                // A row waiting to merge is not sent: what it would send is not settled yet.
                #expect(try phone.waiting().isEmpty)
                try phone.register()
                try await phone.push()
                try await mac.sync()
                let merged: Note = Note(id: "n1", title: "Phone's title", body: "Mac's body")
                #expect(try server.note("n1") == merged)
                #expect(try mac.note("n1") == merged)
            }
        }

        @Test func aLaunchWithNothingChangedFindsEveryNoteSettled() async throws {
            try await Scenarios.play(iterations: 10) {
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server)
                for index: Int in 0..<100 { try phone.insert(Note(id: "n\(index)", title: "Note \(index)")) }
                try await phone.sync()
                let before: Set<Database.Row> = Set(try phone.rows())
                try phone.relaunch()
                try phone.register()
                // The launch pass reads every row and writes none.
                #expect(Set(try phone.rows()) == before)
            }
        }

        @Test func aRelaunchFromTheFileKeepsWhatWasSavedAndDropsDrafts() async throws {
            try await Scenarios.play(iterations: 10) {
                let url: URL = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).sqlite")
                defer {
                    for suffix: String in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path(percentEncoded: false) + suffix) }
                }
                let server: TestServer = TestServer()
                var listed: [Note] = []
                do {
                    let phone: TestDevice = try TestDevice(server, at: url)
                    for index: Int in 0..<10 { try phone.insert(Note(id: "n\(index)", title: "Note \(index)")) }
                    // The second sync's pull brings back the first's uploads, and saves the token after them.
                    try await phone.sync()
                    try await phone.sync()
                    listed = try phone.notes()
                    // A draft never saved is the launch's alone.
                    try phone.draftEdit(note: "n0") { $0.title = "Never saved" }
                    phone.draft(Note(id: "n10", title: "Never saved either"))
                }
                // The app quits, and launches again from its file.
                let phone: TestDevice = try TestDevice(server, at: url)
                try phone.register()
                #expect(listed.count == 10)
                #expect(try phone.notes() == listed)
                #expect(try phone.inbox.fetchToken() == TestServer.tag(10))
                #expect(try phone.waiting().isEmpty)
                // The token holds: the next pull brings only what changed since.
                server.write(#"{"id":"n0","title":"From the mac","body":"","likes":0}"#, id: "n0")
                #expect(server.changes(since: 10).changes.count == 1)
                try await phone.pull()
                #expect(try phone.note("n0")?.title == "From the mac")
                #expect(try phone.inbox.fetchToken() == TestServer.tag(11))
                try await phone.sync()
                #expect(try phone.waiting().isEmpty)
            }
        }

        @Test func aPageWithARecordThatIsNotJSONRollsBackWhole() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server)
                server.write(#"{"id":"n1","title":"Fine","body":"","likes":0}"#, id: "n1")
                server.write(#"{"id":"#, id: "n2")
                await #expect(throws: (any Error).self) { try await phone.pull() }
                // Nothing of the page was kept, its token included, so the next pull asks for all of it again.
                #expect(try phone.rows().isEmpty)
                #expect(try Database.Context(phone.database).fetchToken() == nil)
                server.write(#"{"id":"n2","title":"Fixed","body":"","likes":0}"#, id: "n2")
                try await phone.pull()
                #expect(try phone.note("n1")?.title == "Fine")
                #expect(try phone.note("n2")?.title == "Fixed")
            }
        }
    }
}
