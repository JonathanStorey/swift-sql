import Foundation
@testable import SQL
import Testing
import Versioning

@Suite struct MergePreservationTests {
    struct Rereader: Decodable {
        enum Key: CodingKey { case a, b }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: Key.self)
            for key in [Key.a, .b, .a] { _ = try values.decode(Int.self, forKey: key) }
        }
    }

    @Test func rereadingKeysCannotHideUnknownFields() throws {
        let decoder = JSONBDecoder()
        let exact = try JSONBEncoder().encode(parsing: #"{"a":1,"b":2}"#)
        let extra = try JSONBEncoder().encode(parsing: #"{"a":1,"b":2,"c":3}"#)
        #expect(try decoder.decode(Rereader.self, checking: exact).readsEveryKey)
        #expect(try !decoder.decode(Rereader.self, checking: extra).readsEveryKey)
    }

    struct Entry: Codable, Identifiable {
        var id: Int
        var name: String
        enum CodingKeys: String, CodingKey { case id = "key", name }
    }

    struct Detail: Codable { var city: String }
    struct Record: Codable, Identifiable {
        var id: Int
        var items: [Entry]
        var address: Detail?
        var stops: [Detail]
    }

    private func edited(_ change: (inout Record) -> Void) throws -> JSONRepresentation {
        let db = try Database()
        let inbox = Database.Context(db)
        let original = #"""
        {"id":1,"items":[{"key":1,"name":"A","extra":"a"},{"key":2,"name":"B","extra":"b"}],
         "address":{"city":"Oslo","zip":"0150"},"stops":[{"city":"Lyon","extra":1}]}
        """#
        try inbox.insert(json: original, id: .number("1"), tag: Data([1]), type: Database.tableName(for: Record.self))
        try inbox.save()
        let app = Database.Context(db)
        var record = try #require(try app.fetch(Record.self, id: 1))
        change(&record)
        app.insert(record)
        try app.save()
        let bytes = try #require(try inbox.fetchPending().first?.row.value)
        return try JSONBDecoder().decode(JSONRepresentation.self, from: bytes)
    }

    @Test func reorderingAndEditingUsesEncodedIdentity() throws {
        let result = try edited {
            $0.items.reverse()
            $0.items[0].name = "Updated"
            $0.address?.city = "Bergen"
        }
        #expect(result[["items", 0, "extra"]] == .string("b"))
        #expect(result[["items", 0, "name"]] == .string("Updated"))
        #expect(result[["items", 1, "extra"]] == .string("a"))
        #expect(result[["address", "zip"]] == .string("0150"))
        #expect(result[["address", "city"]] == .string("Bergen"))
        #expect(result[["stops", 0, "extra"]] == .number("1"))
    }

    @Test func removingOptionalAndReplacingElementsDoesNotRestoreOldValues() throws {
        let result = try edited {
            $0.items.removeFirst()
            $0.items.append(Entry(id: 3, name: "C"))
            $0.address = nil
            $0.stops[0].city = "Paris"
        }
        #expect(result["address"] == nil)
        #expect(result[["items", 0, "extra"]] == .string("b"))
        #expect(result[["items", 1, "extra"]] == nil)
        #expect(result[["items", 2]] == nil)
        #expect(result[["stops", 0, "city"]] == .string("Paris"))
        #expect(result[["stops", 0, "extra"]] == nil)
    }

    @Test func ambiguousIdentitiesFailTheSave() throws {
        #expect(throws: Database.Failure.localMergeConflict) {
            _ = try edited { $0.items[1].id = 1 }
        }
    }

    @Test(arguments: [true, false])
    func peerControlsUnmodeledField(remove: Bool) throws {
        let server = TestServer()
        let phone = try TestDevice(server)
        server.write(#"{"id":"n1","title":"T","body":"","likes":0,"color":"red"}"#, id: "n1")
        try phone.pull()
        try phone.draftEdit(note: "n1") { $0.title = "local" }
        server.write(remove ? #"{"id":"n1","title":"T","body":"","likes":0}"# :
            #"{"id":"n1","title":"T","body":"","likes":0,"color":"blue"}"#, id: "n1")
        try phone.pull()
        try phone.save()
        try phone.sync()
        let json = try #require(server.json("n1"))
        #expect(try server.note("n1")?.title == "local")
        #expect(remove ? !json.contains("color") : json.contains(#""color":"blue""#))
    }

    @Test func fieldSurvivesTenEditsAndReopen() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("notes.sqlite")
        let server = TestServer()
        server.write(#"{"id":"n1","title":"T","body":"","likes":0,"color":"red"}"#, id: "n1")
        for batch in 0..<2 {
            let phone = try TestDevice(server, at: url)
            try phone.register()
            try phone.pull()
            for i in 1...5 {
                try phone.edit(note: "n1") { $0.title = String(batch * 5 + i) }
                #expect(try phone.row("n1")?.json?.contains(#""color":"red""#) == true)
            }
            try phone.sync()
            try phone.database.close()
        }
        #expect(try server.note("n1")?.title == "10")
        #expect(server.json("n1")?.contains(#""color":"red""#) == true)
    }

    struct Tree: Codable, Identifiable {
        var id: Int
        var name: String
        var children: [Tree]
    }

    @Test func recursiveChildrenKeepTheirFields() throws {
        let db = try Database()
        let inbox = Database.Context(db)
        let original = #"{"id":1,"name":"root","children":[{"id":2,"name":"old","children":[],"extra":true}]}"#
        try inbox.insert(json: original, id: .number("1"), tag: Data([1]), type: Database.tableName(for: Tree.self))
        try inbox.save()
        let app = Database.Context(db)
        var tree = try #require(try app.fetch(Tree.self, id: 1))
        tree.children[0].name = "new"
        app.insert(tree)
        try app.save()
        let bytes = try #require(try inbox.fetchPending().first?.row.value)
        let value = try JSONBDecoder().decode(JSONRepresentation.self, from: bytes)
        #expect(value[["children", 0, "extra"]] == .bool(true))
    }

    @Test func reinsertKeepsOriginalBytesAndModificationTime() throws {
        let server = TestServer()
        let phone = try TestDevice(server)
        server.write(#"{"likes":2.0,"id":"n1","body":"B","title":"T","extra":true}"#, id: "n1")
        try phone.register()
        try phone.pull()
        let before = try #require(try phone.row("n1"))
        try phone.insert(try #require(try phone.note("n1")))
        #expect(try phone.row("n1") == before)
        #expect(try phone.waiting().isEmpty)
    }

    @Test func equalIndependentLocalIncrementsStillMerge() throws {
        let (_, phone, _) = try Scenarios.Editing.synced()
        let peer = Database.Context(phone.database)
        try phone.draftEdit(note: "n1") { $0.likes.rawValue += 1 }
        var note = try #require(try peer.fetch(Note.self, id: "n1"))
        note.likes.rawValue += 1
        peer.insert(note)
        try peer.save()
        try phone.save()
        #expect(try phone.note("n1")?.likes.rawValue == 2)
    }
}

// MARK: Preservation regressions (API-002)

extension MergePreservationTests {
    struct Contact: Identifiable, Codable {
        struct Address: Codable { var city: String }
        var id: Int
        var name: String
        var address: Address
    }

    /// API-002: editing a top-level field keeps a nested field this type does not model.
    @Test func editingNamePreservesUnknownNestedField() throws {
        let database: Database = try Database()
        let inbox: Database.Context = Database.Context(database)
        let table: String = Database.tableName(for: Contact.self)
        try inbox.insert(json: #"{"id":1,"name":"Ada","address":{"city":"Oslo","zip":"0150"}}"#,
                         id: .number("1"), tag: Data([1]), type: table)
        try inbox.save()
        let app: Database.Context = Database.Context(database)
        var local: Contact = try #require(try app.fetch(Contact.self, id: 1))
        local.name = "New"
        app.insert(local)
        try app.save()
        #expect(try inbox.fetchPending().first?.row.json?.contains("0150") == true)
    }
}
