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

    // MARK: Kept by the context

    @Test func inferredOnceAndKept() throws {
        // The database is held: a context keeps its container unowned, and inserting reads it.
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        #expect(context.schemas.withLock { $0.isEmpty })
        context.insert(SQLTests.person)
        let recorded: Database.Context.Schemas.Value = try #require(context.schemas.withLock { $0[ObjectIdentifier(Person.self)] })
        #expect(recorded.table == "Person")
        #expect(recorded.schema == (try JSONSchema(for: Person.self)).id)
        // Inserting again, or deleting, records nothing more.
        context.insert(SQLTests.person)
        context.delete(Person.self, id: SQLTests.person.id)
        #expect(context.schemas.withLock { $0.count } == 1)
        #expect(context.pending.withLock { $0 == nil })
    }

    @Test func eachTypeHasItsTable() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        context.insert(SQLTests.person)
        context.insert(SQLTests.order)
        #expect(Set(context.schemas.withLock { $0.values.map(\.table) }) == ["Person", "Order"])
        #expect(database.isOpen)
    }

    @Test func eachContextKeepsItsOwn() throws {
        let database: Database = try Database()
        let first: Database.Context = database.mainContext
        let second: Database.Context = try Database.Context(database)
        first.insert(SQLTests.person)
        #expect(second.schemas.withLock { $0.isEmpty })
        // Inferred again, it is the same schema, so the two records are one.
        second.insert(SQLTests.person)
        #expect(second.schemas.withLock { $0[ObjectIdentifier(Person.self)]?.schema } == first.schemas.withLock { $0[ObjectIdentifier(Person.self)]?.schema })
    }

    @Test func twoTypesOfOneShapeShareARecordButNotATable() throws {
        struct Point: Codable, Identifiable { var id: Int; var x: Double; var y: Double }
        struct Size: Codable, Identifiable { var id: Int; var x: Double; var y: Double }
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        context.insert(Point(id: 1, x: 1, y: 2))
        context.insert(Size(id: 1, x: 3, y: 4))
        let point: Database.Context.Schemas.Value = try #require(context.schemas.withLock { $0[ObjectIdentifier(Point.self)] })
        let size: Database.Context.Schemas.Value = try #require(context.schemas.withLock { $0[ObjectIdentifier(Size.self)] })
        #expect(point.schema == size.schema)
        #expect(point.table != size.table)
        #expect(try context.drafts.fetch(id: JSONRepresentation(point.schema), in: "JSONSchema") != nil)
        #expect(context.pending.withLock { $0 == nil })
    }

    // MARK: Stored as a record

    @Test func storedAsADraftOnFirstUse() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let schema: JSONSchema = try JSONSchema(for: Person.self)
        let id: Database.Row.ID = try JSONRepresentation(schema.id)
        #expect(try context.drafts.fetch(id: id, in: "JSONSchema") == nil)

        context.insert(SQLTests.person)
        let record: Database.Row = try #require(try context.drafts.fetch(id: id, in: "JSONSchema"))
        #expect(try record.decode(JSONSchema.self) == schema)
        // A schema record has no schema of its own, and no base: it is new to the disk.
        #expect(record.schema == nil)
        #expect(record.base == nil)
        // Only the drafts: the disk gets the record when the context commits, like any other.
        #expect(try database.fetch(id: id, in: "JSONSchema") == nil)
        #expect(context.pending.withLock { $0 == nil })
    }

    @Test func deleteStoresTheSchemaToo() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        context.delete(Order.self, id: 7)
        let id: Database.Row.ID = try JSONRepresentation(JSONSchema(for: Order.self).id)
        let record: Database.Row = try #require(try context.drafts.fetch(id: id, in: "JSONSchema"))
        #expect(try record.decode(JSONSchema.self) == (try JSONSchema(for: Order.self)))
        #expect(database.isOpen)
    }

    @Test func notStoredWhenTheDiskHasIt() throws {
        let database: Database = try Database()
        let schema: JSONSchema = try JSONSchema(for: Person.self)
        try database.insert(try Database.Row(schema), into: "JSONSchema")

        let context: Database.Context = database.mainContext
        context.insert(SQLTests.person)
        #expect(try context.drafts.fetch(id: JSONRepresentation(schema.id), in: "JSONSchema") == nil)
        // The draft still names its schema, and the context still records it.
        let draft: Database.Row = try #require(try context.drafts.fetch(id: JSONRepresentation(SQLTests.person.id), in: "Person"))
        #expect(draft.schema == schema.id)
        #expect(context.schemas.withLock { $0[ObjectIdentifier(Person.self)]?.schema } == schema.id)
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
        #expect(try database.fetch(id: JSONRepresentation(first.id), in: "JSONSchema")?.decode(JSONSchema.self) == first)
        #expect(try database.fetch(id: JSONRepresentation(second.id), in: "JSONSchema")?.decode(JSONSchema.self) == second)
    }
}
