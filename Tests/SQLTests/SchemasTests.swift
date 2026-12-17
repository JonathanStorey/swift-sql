import Foundation
@testable import SQL
import Synchronization
import Testing
import Versioning

@Suite struct SchemasTests {
    @Test func tableNames() {
        #expect(Database.tableName(for: Person.self) == "Person")
        #expect(Database.tableName(for: Order.Line.self) == "Order.Line")
    }

    @Test func inferredOnceAndKept() throws {
        let context: Database.Context = try Database().mainContext
        #expect(context.schemas.withLock { $0.isEmpty })
        let person: Database.Context.Schemas.Value = try context.schema(for: Person.self)
        #expect(person.table == "Person")
        #expect(person.schema == (try JSONSchema(for: Person.self)))
        #expect(person.id == person.schema.id)
        // Asked again, it is the recorded one.
        let again: Database.Context.Schemas.Value = try context.schema(for: Person.self)
        #expect(again.id == person.id && again.schema == person.schema)
        #expect(context.schemas.withLock { $0.count } == 1)
    }

    @Test func eachTypeHasItsTable() throws {
        let context: Database.Context = try Database().mainContext
        _ = try context.schema(for: Person.self)
        _ = try context.schema(for: Order.self)
        _ = try context.schema(for: Order.Line.self)
        #expect(Set(context.schemas.withLock { $0.values.map(\.table) }) == ["Person", "Order", "Order.Line"])
    }

    @Test func eachContextKeepsItsOwn() throws {
        let database: Database = try Database()
        let first: Database.Context = database.mainContext
        let second: Database.Context = try Database.Context(database)
        let person: Database.Context.Schemas.Value = try first.schema(for: Person.self)
        #expect(second.schemas.withLock { $0.isEmpty })
        // Inferred again, it is the same schema, so merging the two on commit cannot conflict.
        #expect(try second.schema(for: Person.self).id == person.id)
    }

    @Test func twoTypesOfOneShapeShareAnIdButNotATable() throws {
        struct Point: Codable { var x: Double; var y: Double }
        struct Size: Codable { var x: Double; var y: Double }
        let context: Database.Context = try Database().mainContext
        let point: Database.Context.Schemas.Value = try context.schema(for: Point.self)
        let size: Database.Context.Schemas.Value = try context.schema(for: Size.self)
        #expect(point.id == size.id)
        #expect(point.table != size.table)
    }
}
