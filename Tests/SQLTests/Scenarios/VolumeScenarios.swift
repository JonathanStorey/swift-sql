import Foundation
@testable import SQL
import Testing

extension Scenarios {
    /// A thousand notes at once, on files, as an app's first sync and first launch after a busy day are. Their
    /// benchmarks guard the costs that grow with the number of rows: a page of uploads and downloads, and a first page
    /// listed over merges that waited for the app to launch.
    @Suite struct AtVolume {
        static let count: Int = 1_000

        @Test func aThousandNotesReachASecondDeviceOnFiles() async throws {
            try await Scenarios.play(iterations: 3) {
                try await Scenarios.onFile { (url: URL) async throws -> Void in
                    let server: TestServer = TestServer()
                    let phone: TestDevice = try TestDevice(server, at: url)
                    let mac: TestDevice = try TestDevice(server, at: url.deletingLastPathComponent().appending(path: "Mac.sqlite"))
                    for index: Int in 0..<AtVolume.count {
                        phone.draft(Note(id: "n\(index)", title: "Note \(index)", body: "Written on the phone"))
                    }
                    try phone.save()
                    try await phone.sync()
                    try await mac.sync()
                    #expect(server.changes(since: 0).changes.count == AtVolume.count)
                    #expect(try phone.waiting().isEmpty)
                    #expect(try mac.notes().count == AtVolume.count)
                    #expect(try mac.note("n999") == Note(id: "n999", title: "Note 999", body: "Written on the phone"))
                }
            }
        }

        @Test func theFirstPageAfterAThousandWaitingMergesShowsThemMerged() async throws {
            try await Scenarios.play(iterations: 3) {
                try await Scenarios.onFile { (url: URL) async throws -> Void in
                    let server: TestServer = TestServer()
                    let phone: TestDevice = try TestDevice(server, at: url)
                    let mac: TestDevice = try TestDevice(server, at: url.deletingLastPathComponent().appending(path: "Mac.sqlite"))
                    for index: Int in 0..<AtVolume.count {
                        phone.draft(Note(id: "n\(index)", title: "Note \(index)"))
                    }
                    try phone.save()
                    try await phone.sync()
                    try await mac.sync()
                    // The phone edits every title and quits before it sends them.
                    for index: Int in 0..<AtVolume.count {
                        try phone.draftEdit(note: "n\(index)") { $0.title = "Phone's note \(index)" }
                    }
                    try phone.save()
                    try phone.relaunch()
                    // The mac edits every body, and the phone downloads them before the app uses Note, so every
                    // merge waits.
                    for index: Int in 0..<AtVolume.count {
                        try mac.draftEdit(note: "n\(index)") { $0.body = "Mac's body" }
                    }
                    try mac.save()
                    try await mac.sync()
                    try await phone.pull()
                    #expect(try phone.row("n0")?.needsMerge == true)

                    // The first page settles the waiting merges in memory, and writes none.
                    let page: [Note] = try phone.notes(limit: 50)
                    #expect(page.count == 50)
                    #expect(page.allSatisfy { (note: Note) -> Bool in note.title.hasPrefix("Phone's note") && note.body == "Mac's body" })
                    #expect(try phone.row("n0")?.needsMerge == true)
                    // Registering settles them on disk, and the next sync sends each merge once.
                    try phone.register()
                    try await phone.sync()
                    try await mac.sync()
                    #expect(try mac.note("n999") == Note(id: "n999", title: "Phone's note 999", body: "Mac's body"))
                    #expect(try phone.waiting().isEmpty)
                }
            }
        }
    }
}
