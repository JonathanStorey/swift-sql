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

    @Test func aChangedShapeHasANewId() throws {
        struct Version1: Codable { var name: String }
        struct Version2: Codable { var name: String; var age: Int? }
        #expect(try Database.schemas[type: Version1.self].id != (try Database.schemas[type: Version2.self].id))
    }
}
