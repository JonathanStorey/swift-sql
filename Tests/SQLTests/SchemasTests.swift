import Foundation
@testable import SQL
import Synchronization
import Testing
import Versioning

/// A record with a counter that merges by adding both sides' changes, so a merge guided by the type is visible.
struct Counter: Codable, Equatable, Identifiable {
    struct Views: RawRepresentable, Codable, Equatable, Mergeable {
        var rawValue: Int

        func merging(with theirs: Views, from base: Views) throws(MergeConflict) -> Views {
            try merging(with: theirs, from: base, using: .rawValue(.sum()))
        }
    }

    var id: Int
    var views: Views
}

/// Inferring a type's schema, and registering it on a connection, which settles its table.
@Suite struct SchemasTests {
    @Test func tableNames() {
        #expect(Database.tableName(for: Person.self) == "Person")
        #expect(Database.tableName(for: Order.Line.self) == "Order.Line")
    }

    @Test func inferred() throws {
        let schema: JSONSchema = try JSONSchema(for: Person.self)
        let entry: Database.Schema = try Database.schema(for: Person.self)
        #expect(entry.schema == schema)
        #expect(entry.id == schema.id)
        #expect(entry.table == "Person")
        #expect(ObjectIdentifier(entry.type) == ObjectIdentifier(Person.self))
    }

    @Test func twoTypesOfOneShapeShareAnIdButNotATable() throws {
        struct Point: Codable { var x: Double; var y: Double }
        struct Size: Codable { var x: Double; var y: Double }
        let point: Database.Schema = try Database.schema(for: Point.self)
        let size: Database.Schema = try Database.schema(for: Size.self)
        #expect(point.id == size.id)
        #expect(point.table != size.table)
    }

    @Test func aChangedShapeHasANewId() throws {
        struct Version1: Codable { var name: String }
        struct Version2: Codable { var name: String; var age: Int? }
        #expect(try Database.schema(for: Version1.self).id != (try Database.schema(for: Version2.self).id))
    }

    // MARK: Registering

    /// The types registered on `database`'s connection.
    func registered(in database: Database) -> [ObjectIdentifier: Database.Schema] {
        database.connection.withLock { (connection: inout Database.Connection) -> [ObjectIdentifier: Database.Schema] in connection.schemas }
    }

    @Test func registeringKeepsEachTypeOnItsConnection() throws {
        struct Shelf: Codable { var name: String }
        struct Bin: Codable { var count: Int }
        let database: Database = try Database()
        try database.register(Shelf.self, Bin.self)
        // Registering again does nothing.
        try database.register(Shelf.self)
        let kept: [ObjectIdentifier: Database.Schema] = registered(in: database)
        #expect(kept.count == 2)
        #expect(kept[ObjectIdentifier(Shelf.self)]?.table == Database.tableName(for: Shelf.self))
        #expect(kept[ObjectIdentifier(Bin.self)]?.table == Database.tableName(for: Bin.self))
        // Another database knows nothing of them.
        #expect(registered(in: try Database()).isEmpty)
    }

    @Test func registeringIsOptional() throws {
        let database: Database = try Database()
        let table: String = Database.tableName(for: Counter.self)
        // Downloaded before anything registered Counter: stored as the server sent it.
        let inbox: Database.Context = Database.Context(database)
        try inbox.insert(json: #"{"id":1,"views":3}"#, id: .number("1"), tag: Data([1]), type: table)
        try inbox.save()
        #expect(registered(in: database).isEmpty)

        // A context reads it settled in memory, and saving an edit registers the type.
        let context: Database.Context = Database.Context(database)
        #expect(try context.fetch(Counter.self, id: 1) == Counter(id: 1, views: Counter.Views(rawValue: 3)))
        #expect(registered(in: database).isEmpty)
        context.insert(Counter(id: 1, views: Counter.Views(rawValue: 4)))
        try context.save()
        #expect(registered(in: database)[ObjectIdentifier(Counter.self)] != nil)
        let stored: Database.Row = try #require(try database.fetch(id: .number("1"), in: table))
        #expect(try stored.decode(Counter.self).views.rawValue == 4)
        #expect(stored.needsUpload)
    }

    @Test func firstUseRegisters() throws {
        let database: Database = try Database()
        #expect(registered(in: database).isEmpty)
        database.mainContext.insert(SQLTests.person)
        try database.mainContext.save()
        #expect(registered(in: database)[ObjectIdentifier(Person.self)]?.id == (try Database.schema(for: Person.self).id))
    }

    @Test func aRolledBackRegistrationIsForgotten() throws {
        struct Abandon: Error {}
        let database: Database = try Database()
        #expect(throws: Abandon.self) {
            try database.transaction { (connection: inout Database.Connection) -> Void in
                try connection.register(connection.schema(for: Person.self))
                throw Abandon()
            }
        }
        #expect(registered(in: database).isEmpty)
    }

    @Test func registeringSettlesTheTable() throws {
        let database: Database = try Database()
        let table: String = Database.tableName(for: Counter.self)
        let schema: UUID = try Database.schema(for: Counter.self).id
        func encoded(_ id: Int, _ views: Int) throws -> Data { try JSONBEncoder().encode(Counter(id: id, views: Counter.Views(rawValue: views))) }

        // Written before the type was registered, as a download or another version of the app leaves them.
        let unstamped: Database.Row = Database.Row(id: .number("1"), schema: nil, modified: Date(), theirs: try encoded(1, 3), tag: Data([1]))
        let waiting: Database.Row = Database.Row(
            id: .number("2"), schema: nil, modified: Date(),
            ours: try encoded(2, 5), theirs: try encoded(2, 4), base: try encoded(2, 3), tag: Data([2])
        )
        let unreadable: Database.Row = Database.Row(
            id: .number("3"), schema: nil, modified: Date(),
            theirs: try JSONBEncoder().encode(try JSONRepresentation(parsing: #"{"id":3,"views":"many"}"#)), tag: Data([1])
        )
        let settled: Database.Row = Database.Row(id: .number("4"), schema: schema, modified: Date(timeIntervalSince1970: 1), theirs: try encoded(4, 7), tag: Data([1]))
        for row: Database.Row in [unstamped, waiting, unreadable, settled] { try database.insert(row, into: table) }

        try database.register(Counter.self)

        // Validated and stamped.
        #expect(try database.fetch(id: .number("1"), in: table)?.schema == schema)
        // Merged by the type's own rules, 3 → 5 here and 3 → 4 there, and ready to upload.
        let merged: Database.Row = try #require(try database.fetch(id: .number("2"), in: table))
        #expect(!merged.needsMerge && merged.needsUpload && merged.failure == nil)
        #expect(try merged.decode(Counter.self).views.rawValue == 6)
        // Stamped, so the app sees why it cannot read it.
        #expect(try database.fetch(id: .number("3"), in: table)?.failure == .schemaMismatch)
        // Untouched.
        #expect(try database.fetch(id: .number("4"), in: table) == settled)
    }
}
