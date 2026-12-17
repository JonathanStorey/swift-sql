import Foundation
@testable import SQL
import Synchronization
import Testing
import Versioning

@Suite struct SchemasTests {
    @Test func tableNames() {
        #expect(Database.tableName(for: Person.self) == "Person")
        #expect(Database.tableName(for: Order.Line.self) == "Order.Line")
        #expect(Database.tableName(for: JSONSchema.self) == "JSONSchema")
    }

    // MARK: Stored in the drafts

    @Test func storedAsADraftOnFirstUse() throws {
        // The database is held: a context keeps its container unowned, and inserting reads it.
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let schema: JSONSchema = try JSONSchema(for: Person.self)
        #expect(try context.drafts.connection.withLock { try $0.fetch(JSONSchema.self, in: "Person") } == nil)

        context.insert(SQLTests.person)
        #expect(try context.drafts.connection.withLock { try $0.fetch(JSONSchema.self, in: "Person") } == schema.id)
        let record: Database.Row = try #require(try context.drafts.fetch(id: JSONRepresentation(schema.id), in: "JSONSchema"))
        #expect(try record.decode(JSONSchema.self) == schema)
        // A schema record has no schema of its own, and no base.
        #expect(record.schema == nil)
        #expect(record.base == nil)
        // The draft is stamped with it.
        let draft: Database.Row = try #require(try context.drafts.fetch(id: JSONRepresentation(SQLTests.person.id), in: "Person"))
        #expect(draft.schema == schema.id)
        // Only the drafts: the disk gets the record when the context commits, like any other.
        #expect(try database.fetch(id: JSONRepresentation(schema.id), in: "JSONSchema") == nil)
        #expect(context.pending.withLock { $0 == nil })
    }

    @Test func foundAfterTheFirstUse() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        context.insert(SQLTests.person)
        let first: Database.Row = try #require(try context.drafts.fetch(id: JSONRepresentation(JSONSchema(for: Person.self).id), in: "JSONSchema"))
        // Inserting again, or deleting, finds the record and leaves it as it was.
        context.insert(SQLTests.person)
        context.delete(Person.self, id: SQLTests.person.id)
        let schemas: [JSONSchema] = try context.drafts.connection.withLock { try $0.fetch(JSONSchema.self) }
        #expect(schemas.count == 1)
        #expect(try context.drafts.fetch(id: first.id, in: "JSONSchema") == first)
        #expect(context.pending.withLock { $0 == nil })
    }

    @Test func inferredAgainOnceTheTypeHasNoDrafts() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let id: Database.Row.ID = try JSONRepresentation(SQLTests.person.id)
        context.insert(SQLTests.person)
        // As saving will: the type's drafts are removed, so its table has no row to read the schema from.
        _ = try context.drafts.connection.withLock { try $0.remove(id: id, from: "Person") }
        #expect(try context.drafts.connection.withLock { try $0.fetch(JSONSchema.self, in: "Person") } == nil)

        context.insert(SQLTests.person)
        #expect(try context.drafts.fetch(id: id, in: "Person")?.schema == (try JSONSchema(for: Person.self)).id)
        #expect(try context.drafts.connection.withLock { try $0.fetch(JSONSchema.self) }.count == 1)
        #expect(context.pending.withLock { $0 == nil })
    }

    @Test func deleteStoresTheSchemaToo() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        context.delete(Order.self, id: 7)
        let schema: JSONSchema = try JSONSchema(for: Order.self)
        #expect(try context.drafts.connection.withLock { try $0.fetch(JSONSchema.self, id: schema.id) } == schema)
        #expect(context.pending.withLock { $0 == nil })
    }

    @Test func eachTypeHasItsOwn() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        context.insert(SQLTests.person)
        context.insert(SQLTests.order)
        let titles: Set<String?> = Set(try context.drafts.connection.withLock { try $0.fetch(JSONSchema.self) }.map(\.title))
        #expect(titles == ["Person", "Order"])
        #expect(database.isOpen)
    }

    @Test func eachContextStoresItsOwn() throws {
        let database: Database = try Database()
        let first: Database.Context = database.mainContext
        let second: Database.Context = try Database.Context(database)
        first.insert(SQLTests.person)
        #expect(try second.drafts.connection.withLock { try $0.fetch(JSONSchema.self) }.isEmpty)
        // Inferred again, it is the same schema, so the two records are one on disk.
        second.insert(SQLTests.person)
        let one: JSONSchema.ID? = try first.drafts.connection.withLock { try $0.fetch(JSONSchema.self, in: "Person") }
        let other: JSONSchema.ID? = try second.drafts.connection.withLock { try $0.fetch(JSONSchema.self, in: "Person") }
        #expect(one != nil && one == other)
    }

    @Test func twoTypesOfOneShapeShareARecord() throws {
        struct Point: Codable, Identifiable { var id: Int; var x: Double; var y: Double }
        struct Size: Codable, Identifiable { var id: Int; var x: Double; var y: Double }
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        context.insert(Point(id: 1, x: 1, y: 2))
        context.insert(Size(id: 1, x: 3, y: 4))
        context.insert(Point(id: 2, x: 5, y: 6))
        // One record, and every draft stamped with its id: each table finds it through its own drafts.
        let schemas: [JSONSchema] = try context.drafts.connection.withLock { try $0.fetch(JSONSchema.self) }
        #expect(schemas.count == 1)
        let id: JSONSchema.ID = try JSONSchema(for: Point.self).id
        #expect(try context.drafts.fetch(id: JSONRepresentation(1), in: Database.tableName(for: Point.self))?.schema == id)
        #expect(try context.drafts.fetch(id: JSONRepresentation(1), in: Database.tableName(for: Size.self))?.schema == id)
        #expect(try context.drafts.fetch(id: JSONRepresentation(2), in: Database.tableName(for: Point.self))?.schema == id)
        #expect(context.pending.withLock { $0 == nil })
    }

    @Test func everySchemaATableHasUsedIsKept() throws {
        struct Version1: Codable, Identifiable { var id: Int; var name: String }
        struct Version2: Codable, Identifiable { var id: Int; var name: String; var age: Int? }
        let database: Database = try Database()
        let first: JSONSchema = try JSONSchema(for: Version1.self)
        let second: JSONSchema = try JSONSchema(for: Version2.self)
        #expect(first.id != second.id)
        try database.insert(try Database.Row(first), into: "JSONSchema")
        try database.insert(try Database.Row(second), into: "JSONSchema")
        // Writing one again leaves it as it was: its id is its content.
        try database.insert(try Database.Row(first), into: "JSONSchema")
        try database.connection.withLock { connection in
            #expect(try connection.fetch(JSONSchema.self, id: first.id) == first)
            #expect(try connection.fetch(JSONSchema.self, id: second.id) == second)
            #expect(try connection.fetch(JSONSchema.self).count == 2)
        }
    }

    // MARK: Typed fetches

    @Test func fetchByTypeAndId() throws {
        let database: Database = try Database()
        try database.insert(try Database.Row(SQLTests.person), into: "Person")
        try database.connection.withLock { connection in
            #expect(try connection.fetch(Person.self, id: SQLTests.person.id) == SQLTests.person)
            #expect(try connection.fetch(Order.self, id: 7) == nil)
            #expect(try connection.fetch(Person.self).count == 1)
            #expect(try connection.fetch(Order.self).isEmpty)
        }
    }

    @Test func typedFetchesLeaveTombstonesOut() throws {
        let database: Database = try Database()
        let id: Database.Row.ID = try JSONRepresentation(SQLTests.person.id)
        try database.insert(Database.Row(id: id, schema: nil, modified: Date(), value: nil), into: "Person")
        try database.connection.withLock { connection in
            #expect(try connection.fetch(Person.self, id: SQLTests.person.id) == nil)
            #expect(try connection.fetch(Person.self).isEmpty)
        }
    }
}
