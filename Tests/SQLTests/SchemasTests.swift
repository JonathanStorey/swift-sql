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

    // MARK: Stored in the drafts

    @Test func storedInTheDraftsOnFirstUse() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        #expect(try context.drafts.fetch(schemasFor: "Person").isEmpty)

        context.insert(SQLTests.person)
        let person: Database.Context.Schemas.Value = try context.schema(for: Person.self)
        #expect(try context.drafts.fetch(schemasFor: "Person") == [person.id: person.schema])
        // Inserting again, or deleting, stores nothing more.
        context.insert(SQLTests.person)
        context.delete(Person.self, id: SQLTests.person.id)
        #expect(try context.drafts.fetch(schemasFor: "Person").count == 1)
        // Only the drafts: the disk gets schemas when the context commits.
        #expect(try database.fetch(schemasFor: "Person").isEmpty)
        #expect(context.pending.withLock { $0 == nil })
    }

    @Test func deleteStoresTheSchemaToo() throws {
        // The database is held: a context keeps its container unowned, and these read it.
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        context.delete(Order.self, id: 7)
        #expect(try context.drafts.fetch(schemasFor: "Order").keys.first == (try context.schema(for: Order.self)).id)
        #expect(database.isOpen)
    }

    @Test func eachTypeStoredForItsTable() throws {
        // The database is held: a context keeps its container unowned, and these read it.
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        context.insert(SQLTests.person)
        context.insert(SQLTests.order)
        #expect(try context.drafts.fetch(schemasFor: "Person").count == 1)
        #expect(try context.drafts.fetch(schemasFor: "Order").count == 1)
        #expect(try context.drafts.fetch(schemasFor: "Order.Line").isEmpty)
        #expect(database.isOpen)
    }

    @Test func aTableKeepsEverySchemaItHasUsed() throws {
        struct Version1: Codable { var name: String }
        struct Version2: Codable { var name: String; var age: Int? }
        let database: Database = try Database()
        let first: JSONSchema = try JSONSchema(for: Version1.self)
        let second: JSONSchema = try JSONSchema(for: Version2.self)
        try database.insert(first, id: first.id, for: "Profile")
        try database.insert(second, id: second.id, for: "Profile")
        // Storing one again leaves it as it is.
        try database.insert(first, id: first.id, for: "Profile")
        #expect(try database.fetch(schemasFor: "Profile") == [first.id: first, second.id: second])
    }

    @Test func oneShapeIsStoredForEachTable() throws {
        struct Point: Codable { var x: Double; var y: Double }
        let database: Database = try Database()
        let schema: JSONSchema = try JSONSchema(for: Point.self)
        try database.insert(schema, id: schema.id, for: "Point")
        try database.insert(schema, id: schema.id, for: "Size")
        #expect(try database.fetch(schemasFor: "Point") == [schema.id: schema])
        #expect(try database.fetch(schemasFor: "Size") == [schema.id: schema])
    }
}
