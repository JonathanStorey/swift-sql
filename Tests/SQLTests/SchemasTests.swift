import Foundation
@testable import SQL
import Testing
import Versioning

@Suite struct SchemasTests {
    @Test func tableNames() {
        #expect(Database.tableName(for: Person.self) == "Person")
        #expect(Database.tableName(for: Order.Line.self) == "Order.Line")
    }

    @Test func inferredOnDemand() throws {
        let database: Database = try Database()
        #expect(database.schemas.isEmpty)
        let schema: Database.Schemas.Value = try database.schema(for: Person.self)
        #expect(schema.schema == (try JSONSchema(for: Person.self)))
        #expect(schema.id == schema.schema.id)
        #expect(database.schemas.mapValues(\.schema) == ["Person": schema.schema])
        // Asked again, it is the recorded one.
        #expect(try database.schema(for: Person.self) == schema)
        #expect(database.schemas.count == 1)
    }

    @Test func eachTypeHasItsTable() throws {
        let database: Database = try Database()
        _ = try database.schema(for: Person.self)
        _ = try database.schema(for: Order.self)
        _ = try database.schema(for: Order.Line.self)
        #expect(Set(database.schemas.keys) == ["Person", "Order", "Order.Line"])
    }
}
