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

    @Test func schemasAreStoredByTableAndId() throws {
        let database: Database = try Database()
        let person: Database.Schemas.Value = try database.schema(for: Person.self)
        #expect(try database.schema(id: person.id, in: "Person") == person.schema)
        // Another table, or an id never written, finds nothing.
        #expect(try database.schema(id: person.id, in: "Order") == nil)
        #expect(try database.schema(id: UUID(), in: "Person") == nil)
    }

    @Test func storedSchemasOutliveTheDatabase() throws {
        let url: URL = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let id: UUID = try {
            let database: Database = try Database(at: url)
            return try database.schema(for: Order.self).id
        }()
        // A new launch has an empty registry, but the file remembers.
        let reopened: Database = try Database(at: url)
        #expect(reopened.schemas.isEmpty)
        #expect(try reopened.schema(id: id, in: "Order") == (try JSONSchema(for: Order.self)))
        // Asking again stores nothing new.
        #expect(try reopened.schema(for: Order.self).id == id)
    }

    @Test func twoTypesOfOneShapeShareAnIdButNotARow() throws {
        struct Point: Codable { var x: Double; var y: Double }
        struct Size: Codable { var x: Double; var y: Double }
        let database: Database = try Database()
        let point: Database.Schemas.Value = try database.schema(for: Point.self)
        let size: Database.Schemas.Value = try database.schema(for: Size.self)
        #expect(point.id == size.id)
        #expect(try database.schema(id: point.id, in: Database.tableName(for: Point.self)) != nil)
        #expect(try database.schema(id: point.id, in: Database.tableName(for: Size.self)) != nil)
    }

    @Test func contextsStoreNothingOfTheirOwn() throws {
        let database: Database = try Database()
        let context: Database.Context = try Database.Context(database)
        let schema: Database.Schemas.Value = try context.drafts.schema(for: Person.self)
        #expect(try database.schema(id: schema.id, in: "Person") != nil)
        // A drafts database has no `_schemas` table at all.
        #expect(throws: DatabaseError.self) { try context.drafts.schema(id: schema.id, in: "Person") }
    }
}
