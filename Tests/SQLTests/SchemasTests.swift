import Foundation
import SQL
import Testing
import Versioning

@Suite struct SchemasTests {
    @Test func tableNames() {
        #expect(Database.tableName(for: Person.self) == "Person")
        #expect(Database.tableName(for: Order.Line.self) == "Order.Line")
        #expect(Database.tableName(for: [Int].self) == "Array<Swift.Int>")
    }

    @Test func registersByTableName() throws {
        let database: Database = try Database()
        #expect(database.schemas.isEmpty)
        let schema: JSONSchema = try database.register(Person.self)
        #expect(schema == (try JSONSchema(for: Person.self)))
        #expect(database.schemas == ["Person": schema])
    }

    @Test func registeringAgainReplaces() throws {
        let database: Database = try Database()
        try database.register(Person.self)
        let order: JSONSchema = try JSONSchema(for: Order.self)
        database.register(order, forTable: "Person")
        #expect(database.schemas["Person"] == order)
        #expect(database.schemas.count == 1)
    }

    @Test func eachTypeHasItsTable() throws {
        let database: Database = try Database()
        try database.register(Person.self)
        try database.register(Order.self)
        try database.register(Order.Line.self)
        #expect(Set(database.schemas.keys) == ["Person", "Order", "Order.Line"])
    }
}
