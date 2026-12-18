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

    // MARK: Kept for the process

    @Test func registeringKeepsEachType() {
        /// Types no other test touches, so this one alone registers them.
        struct Shelf: Codable { var name: String }
        struct Bin: Codable { var count: Int }
        Database.register(Shelf.self, Bin.self)
        // Registering again does nothing.
        Database.register(Shelf.self)
        let kept: [ObjectIdentifier: (id: JSONSchema.ID, table: String, schema: JSONSchema, type: any (Codable & SendableMetatype).Type, merge: DefaultMerge<JSONRepresentation>)] =
            Database.schemas.withLock { $0 }
        #expect(kept[ObjectIdentifier(Shelf.self)]?.table == Database.tableName(for: Shelf.self))
        #expect(kept[ObjectIdentifier(Bin.self)]?.table == Database.tableName(for: Bin.self))
    }

    @Test func inferredOnceAndKept() throws {
        let schema: JSONSchema = try JSONSchema(for: Person.self)
        let kept: (id: JSONSchema.ID, table: String, schema: JSONSchema, type: any (Codable & SendableMetatype).Type, merge: DefaultMerge<JSONRepresentation>) = try Database.schemas[type: Person.self]
        #expect(kept.schema == schema)
        #expect(kept.id == schema.id)
        #expect(kept.table == "Person")
        // Asked again, it is the kept one.
        #expect(try Database.schemas[type: Person.self].id == kept.id)
        #expect(Database.schemas.withLock { $0[ObjectIdentifier(Person.self)]?.id } == schema.id)
    }

    @Test func foundById() throws {
        let kept: (id: JSONSchema.ID, table: String, schema: JSONSchema, type: any (Codable & SendableMetatype).Type, merge: DefaultMerge<JSONRepresentation>) = try Database.schemas[type: Order.self]
        #expect(Database.schemas[id: kept.id]?.schema == kept.schema)
        #expect(Database.schemas[id: UUID()] == nil)
    }

    @Test func twoTypesOfOneShapeShareAnIdButNotATable() throws {
        struct Point: Codable { var x: Double; var y: Double }
        struct Size: Codable { var x: Double; var y: Double }
        let point: (id: JSONSchema.ID, table: String, schema: JSONSchema, type: any (Codable & SendableMetatype).Type, merge: DefaultMerge<JSONRepresentation>) = try Database.schemas[type: Point.self]
        let size: (id: JSONSchema.ID, table: String, schema: JSONSchema, type: any (Codable & SendableMetatype).Type, merge: DefaultMerge<JSONRepresentation>) = try Database.schemas[type: Size.self]
        #expect(point.id == size.id)
        #expect(point.table != size.table)
    }

    // MARK: Stamped on drafts

    @Test func insertStampsTheDraft() throws {
        // The database is held: a context keeps its container unowned, and inserting reads it.
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        context.insert(SQLTests.person)
        let draft: Database.Row = try #require(try context.drafts.fetch(id: JSONRepresentation(SQLTests.person.id), in: "Person"))
        #expect(draft.schema == (try JSONSchema(for: Person.self)).id)
        // The drafts hold rows only: committing writes the schema to disk.
        #expect(try context.drafts.connection.withLock { try $0.fetch(in: "JSONSchema") }.isEmpty)
        #expect(context.pending.withLock { $0 == nil })
    }

    @Test func deleteStampsTheTombstone() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        context.delete(Order.self, id: 7)
        let tombstone: Database.Row = try #require(try context.drafts.fetch(id: JSONRepresentation(7), in: "Order"))
        #expect(tombstone.isDeleted)
        #expect(tombstone.schema == (try JSONSchema(for: Order.self)).id)
        #expect(context.pending.withLock { $0 == nil })
    }

    @Test func aChangedShapeHasANewId() throws {
        struct Version1: Codable { var name: String }
        struct Version2: Codable { var name: String; var age: Int? }
        #expect(try Database.schemas[type: Version1.self].id != (try Database.schemas[type: Version2.self].id))
    }
}
