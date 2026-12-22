import Foundation
@testable import SQL
import Testing
import Versioning

extension Scenarios {
    /// One database file opened twice, as an app and its extension (a widget, a share extension) open it: each has its
    /// own `Database`, its own writer and its own contexts, and SQLite's file locks are all they share.
    @Suite struct SharingAFile {
        /// The extension saves a note while the app holds a draft of another; both saves land, each side reads the
        /// other's, and one sync sends both.
        @Test func anExtensionsSaveAndTheAppsSaveBothLand() async throws {
            try await Scenarios.play(iterations: 10) {
                try await Scenarios.onFile { (url: URL) async throws -> Void in
                    let server: TestServer = TestServer()
                    let app: TestDevice = try TestDevice(server, at: url)
                    try app.insert(Note(id: "n1", title: "Shopping"))
                    try await app.sync()
                    let widget: TestDevice = try TestDevice(server, at: url)
                    try app.draftEdit(note: "n1") { $0.body = "Milk" }
                    try widget.insert(Note(id: "n2", title: "From the widget"))
                    // The app's draft still reads as its own, and the widget's note is already visible.
                    #expect(try app.note("n1")?.body == "Milk")
                    #expect(try app.note("n2")?.title == "From the widget")
                    try app.save()
                    #expect(try widget.note("n1")?.body == "Milk")
                    let before: Int = server.saves
                    try await app.sync()
                    #expect(server.saves == before + 2)
                    #expect(try server.note("n1")?.body == "Milk")
                    #expect(try server.note("n2")?.title == "From the widget")
                    // The widget's own adapter has nothing left to send: the app's sync confirmed both.
                    #expect(try widget.waiting().isEmpty)
                    try await widget.pull()
                    #expect(try widget.note("n1") == (try server.note("n1")))
                }
            }
        }

        /// The extension downloads a server version over the app's edit without knowing the type; the app,
        /// which has the type registered, still merges it before reading and uploading.
        @Test func aDownloadByTheExtensionCannotStrandTheAppsMerge() async throws {
            try await Scenarios.play(iterations: 10) {
                try await Scenarios.onFile { (url: URL) async throws -> Void in
                    let server: TestServer = TestServer()
                    let app: TestDevice = try TestDevice(server, at: url)
                    try app.insert(Note(id: "n1", title: "original"))
                    try await app.sync()
                    try app.edit(note: "n1") { $0.title = "mine" }
                    let widget: TestDevice = try TestDevice(server, at: url)
                    server.write(#"{"id":"n1","title":"original","body":"remote","likes":0}"#, id: "n1")
                    try await widget.pull()
                    try app.register()
                    let visible: Note? = try app.note("n1")
                    #expect(visible?.title == "mine" && visible?.body == "remote")
                    try await app.sync()
                    #expect(try server.note("n1")?.title == "mine")
                    #expect(try server.note("n1")?.body == "remote")
                }
            }
        }
    }
}
