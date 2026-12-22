#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
@testable import SQL
import Synchronization
import Testing
import Versioning

/// A chore, a second type syncing beside ``Note``: its own table on every device and its own records on the server.
struct Chore: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var task: String
    var done: Bool = false
}

extension Scenarios {
    /// Lists, as an app shows them: drafts and the last sync together, sorted and limited, and a second type beside
    /// notes.
    @Suite struct Listing {
        /// How many indexes list fetches built on the notes' table of `device`.
        static func indexes(_ device: TestDevice) -> Int {
            device.database.connection.withLock { (connection: inout Database.Connection) -> Int in
                var statement: OpaquePointer? = nil
                let sql: String = "SELECT count(*) FROM main.sqlite_schema WHERE type = 'index' AND name LIKE '\(TestServer.table)(%'"
                guard sqlite3_prepare_v2(connection.handle, sql, -1, &statement, nil) == SQLITE_OK else { return -1 }
                defer { sqlite3_finalize(statement) }
                guard sqlite3_step(statement) == SQLITE_ROW else { return -1 }
                return Int(sqlite3_column_int64(statement, 0))
            }
        }

        @Test func aListShowsDraftsOverTheLatestSync() async throws {
            try await Scenarios.play {
                let (_, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.insert(Note(id: "n2", title: "Apples"))
                try phone.insert(Note(id: "n3", title: "Cherries"))
                try await phone.sync()
                try await mac.sync()
                // Drafts list in their place: an edit moves a note, and a new one joins.
                try phone.draftEdit(note: "n3") { $0.title = "Bananas" }
                phone.draft(Note(id: "n4", title: "Dates"))
                #expect(try phone.notes().map(\.title) == ["Apples", "Bananas", "Dates", "Title"])
                // The mac retitles one note and deletes another, and the pull lands under the drafts.
                try mac.edit(note: "n1") { $0.title = "Avocados" }
                try mac.delete(note: "n2")
                try await mac.sync()
                try await phone.pull()
                #expect(try phone.notes().map(\.title) == ["Avocados", "Bananas", "Dates"])
                #expect(try phone.notes(limit: 2).map(\.title) == ["Avocados", "Bananas"])
                #expect(try phone.database.mainContext.fetchCount(Note.self) == 3)
                // Saved and synced, the mac lists the same.
                try phone.save()
                #expect(try phone.drafts().isEmpty)
                #expect(try phone.notes().map(\.title) == ["Avocados", "Bananas", "Dates"])
                try await phone.sync()
                try await mac.sync()
                #expect(try mac.notes() == phone.notes())
            }
        }

        @Test func aListShownTwiceReadsThroughAnIndexAfterTheNextSave() async throws {
            try await Scenarios.play(iterations: 10) {
                let phone: TestDevice = try TestDevice(TestServer())
                // Titles of two digits, so their text order is their number's: n49 is titled 50, first by title.
                for index: Int in 0..<50 { try phone.insert(Note(id: "n\(index)", title: "Title \(99 - index)")) }
                let first: [Note] = try phone.notes(limit: 10)
                #expect(first.map(\.id) == (40..<50).reversed().map { (index: Int) -> String in "n\(index)" })
                #expect(Listing.indexes(phone) == 0)
                // The second list asks for an index, and the next save builds it: a list never waits on a build.
                #expect(try phone.notes(limit: 10) == first)
                #expect(Listing.indexes(phone) == 0)
                try phone.edit(note: "n0") { $0.body = "Saved" }
                #expect(Listing.indexes(phone) == 1)
                // Read through the index, a draft over it still moves its note: n49, titled last, leaves the page.
                try phone.draftEdit(note: "n49") { $0.title = "Title 99" }
                #expect(try phone.notes(limit: 10).map(\.id) == (39..<49).reversed().map { (index: Int) -> String in "n\(index)" })
                #expect(Listing.indexes(phone) == 1)
            }
        }

        @Test func aSecondTypeSyncsBesideNotes() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                let chores: String = Database.tableName(for: Chore.self)
                phone.database.mainContext.insert(Chore(id: "c1", task: "Sweep"))
                phone.database.mainContext.insert(Chore(id: "c2", task: "Dust"))
                // The edit's save saves the chores with it, in one transaction.
                try phone.edit(note: "n1") { $0.title = "With chores" }
                #expect(Set(try phone.waiting().map(\.type)) == [TestServer.table, chores])
                try await phone.sync()
                try await mac.sync()
                #expect(server.json("c1", type: chores) != nil)
                #expect(try mac.database.mainContext.fetch(Chore.self, id: "c1") == Chore(id: "c1", task: "Sweep"))
                #expect(try mac.note("n1")?.title == "With chores")
                // The mac checks one off, and the phone lists what is left.
                mac.database.mainContext.insert(Chore(id: "c1", task: "Sweep", done: true))
                try mac.save()
                try await mac.sync()
                try await phone.sync()
                let left: [Chore] = try phone.database.mainContext.fetch(Chore.self, where: #Predicate<Chore> { $0.done == false })
                #expect(left == [Chore(id: "c2", task: "Dust")])
                #expect(try phone.database.mainContext.fetchCount(Chore.self) == 2)
                #expect(try phone.waiting().isEmpty)
                #expect(try mac.waiting().isEmpty)
            }
        }
    }
}
