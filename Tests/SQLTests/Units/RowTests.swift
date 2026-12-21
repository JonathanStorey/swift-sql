import Foundation
@testable import SQL
import Testing
import Versioning

@Suite struct RowTests {
    @Test func fromModel() throws {
        let value: Person = SQLTests.person
        let before: Date = Date()
        let row: Database.Row = try Database.Row(value)
        #expect(row.id == .string("E621E1F8-C36C-495A-93FC-0C247A3E6E5F"))
        #expect(row.schema == nil)
        #expect(row.modified >= before && row.modified <= Date())
        #expect(row.failure == nil)
        #expect(try row.ours == JSONBEncoder().encode(value))
        #expect(row.theirs == nil && row.base == nil)
        #expect(row.tag == nil)
        #expect(try row.decode(Person.self) == value)
    }

    @Test func idIsTheJSONScalar() throws {
        struct Numbered: Codable, Identifiable {
            var id: Int
        }
        struct Named: Codable, Identifiable {
            var id: String
        }
        #expect(try Database.Row(Numbered(id: 42)).id == .number("42"))
        #expect(try Database.Row(Named(id: "a")).id == .string("a"))
    }

    @Test func syncStates() throws {
        var row: Database.Row = try Database.Row(SQLTests.person)
        // New: never uploaded.
        #expect(row.needsUpload)
        // Uploaded: the server's tag, and its version is the value.
        row.theirs = row.ours
        row.ours = nil
        row.tag = Data([1])
        #expect(!row.needsUpload)
        #expect(row.value == row.theirs)
        // Edited here: ours waits to upload over the server's version.
        var edited: Person = SQLTests.person
        edited.age += 1
        row.ours = try JSONBEncoder().encode(edited)
        #expect(row.needsUpload)
        #expect(row.value == row.ours)
        #expect(!row.isDeleted)
    }

    @Test func deletedRowDoesNotDecode() throws {
        var row: Database.Row = try Database.Row(SQLTests.person)
        row.ours = Database.Row.tombstone
        #expect(row.isDeleted)
        let error: DecodingError? = #expect(throws: DecodingError.self) { try row.decode(Person.self) }
        guard case .valueNotFound? = error else {
            Issue.record("Expected valueNotFound, got \(String(describing: error)).")
            return
        }
    }
}
