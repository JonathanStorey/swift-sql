import Foundation
import SQL
import Testing
import Versioning

@Suite struct RowTests {
    let schema: UUID = UUID()

    @Test func fromModel() throws {
        let model: Person = SQLTests.person
        let row: Database.Row = try Database.Row(model, schema: schema, modified: Date(timeIntervalSince1970: 1_000))
        #expect(row.id == .string("E621E1F8-C36C-495A-93FC-0C247A3E6E5F"))
        #expect(row.schema == schema)
        #expect(row.modified == Date(timeIntervalSince1970: 1_000))
        #expect(row.errorMessage == nil)
        #expect(row.base == nil)
        #expect(row.tag == nil)
        #expect(try row.decode(Person.self) == model)
    }

    @Test func idIsTheJSONScalar() throws {
        struct Numbered: Codable, Identifiable {
            var id: Int
        }
        struct Named: Codable, Identifiable {
            var id: String
        }
        #expect(try Database.Row(Numbered(id: 42), schema: schema).id == .number("42"))
        #expect(try Database.Row(Named(id: "a"), schema: schema).id == .string("a"))
    }

    @Test func rawRowDecodesLater() throws {
        let row: Database.Row = Database.Row(id: .number("1042"), value: try JSONBEncoder().encode(SQLTests.order))
        #expect(row.schema == nil)
        #expect(try row.decode(Order.self) == SQLTests.order)
    }

    @Test func syncStates() throws {
        var row: Database.Row = try Database.Row(SQLTests.person, schema: schema)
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
        var row: Database.Row = try Database.Row(SQLTests.person, schema: schema)
        row.value = nil
        #expect(row.isDeleted)
        let error: DecodingError? = #expect(throws: DecodingError.self) { try row.decode(Person.self) }
        guard case .valueNotFound? = error else {
            Issue.record("Expected valueNotFound, got \(String(describing: error)).")
            return
        }
    }
}
