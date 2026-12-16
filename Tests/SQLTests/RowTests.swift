import Foundation
import SQL
import Testing
import Versioning

@Suite struct RowTests {
    @Test func fromModel() throws {
        let model: Person = SQLTests.person
        let before: Date = Date()
        let row: Database.Row = try Database.Row(model)
        #expect(row.id == .string("E621E1F8-C36C-495A-93FC-0C247A3E6E5F"))
        #expect(row.schema == (try JSONSchema(for: Person.self).id))
        #expect(row.modified >= before && row.modified <= Date())
        #expect(row.errorMessage == nil)
        #expect(row.base == nil)
        #expect(row.tag == nil)
        #expect(try row.decode(Person.self) == model)
    }

    @Test func schemaIsPerType() throws {
        // The second row of a type reuses the cached schema; another type has its own.
        let first: Database.Row = try Database.Row(SQLTests.person)
        let second: Database.Row = try Database.Row(SQLTests.person)
        let order: Database.Row = try Database.Row(SQLTests.order)
        #expect(first.schema == second.schema)
        #expect(order.schema == (try JSONSchema(for: Order.self).id))
        #expect(order.schema != first.schema)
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
        // Uploaded: the server's tag, and value is what it has.
        row.tag = Data([1])
        #expect(!row.needsUpload)
        // Edited locally: the server's version is kept as the merge ancestor.
        row.base = row.value
        row.value = try JSONBEncoder().encode(SQLTests.person)
        #expect(row.needsUpload)
        #expect(!row.isDeleted)
    }

    @Test func deletedRowDoesNotDecode() throws {
        var row: Database.Row = try Database.Row(SQLTests.person)
        row.value = nil
        #expect(row.isDeleted)
        let error: DecodingError? = #expect(throws: DecodingError.self) { try row.decode(Person.self) }
        guard case .valueNotFound? = error else {
            Issue.record("Expected valueNotFound, got \(String(describing: error)).")
            return
        }
    }
}
