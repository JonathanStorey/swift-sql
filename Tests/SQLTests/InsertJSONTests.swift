import Foundation
@testable import SQL
import Synchronization
import Testing
import Versioning

/// `Connection.insert(json:id:tag:into:)`: JSON text from outside the app, such as a server's, for any table.
@Suite struct InsertJSONTests {
    let person: Person = SQLTests.person
    var id: Database.Row.ID { get throws { try JSONRepresentation(person.id) } }

    /// The JSON text a server would hand back for `model`: SQLite's rendering of this app's own JSONB.
    func json<T: Encodable>(_ model: T) throws -> String {
        try #require(SQLite().inspect(try JSONBEncoder().encode(model)).json)
    }

    func insert(_ json: String, id: Database.Row.ID, tag: Data?, into table: String = "Person", in database: Database) throws {
        try database.transaction { (connection: inout Database.Connection) in
            try connection.insert(json: json, id: id, tag: tag, into: table)
        }
    }

    // MARK: Converting

    @Test func theAppsOwnJSONComesBackAsTheSameBytes() throws {
        let database: Database = try Database()
        try insert(try json(person), id: try id, tag: Data([1]), in: database)
        let stored: Database.Row = try #require(try database.fetch(id: try id, in: "Person"))
        #expect(try stored.value == JSONBEncoder().encode(person))
        #expect(stored.tag == Data([1]) && stored.base == nil && stored.schema == nil)
        // So a typed fetch validates it once and stamps the app's schema.
        #expect(database.connection.withLock { connection in connection.fetch(Person.self, id: person.id) } == person)
        let schema: UUID = try Database.schemas[type: Person.self].id
        #expect(try database.fetch(id: try id, in: "Person")?.schema == schema)
    }

    @Test func aTypeTheAppDoesNotHaveIsStored() throws {
        let database: Database = try Database()
        let text: String = #"{"id":1,"name":"Urgent","color":"red"}"#
        try insert(text, id: .number("1"), tag: Data([1]), into: "Label", in: database)
        let stored: Database.Row = try #require(try database.fetch(id: .number("1"), in: "Label"))
        let value: JSONRepresentation = try JSONBDecoder().decode(JSONRepresentation.self, from: try #require(stored.value))
        #expect(try value == JSONRepresentation(parsing: text))
    }

    @Test func invalidJSONThrows() throws {
        let database: Database = try Database()
        #expect(throws: DecodingError.self) { try insert(#"{"id":"#, id: try id, tag: nil, in: database) }
    }

    @Test func tableNamesSQLiteReservesOrThatBreakQuotingThrow() throws {
        let database: Database = try Database()
        for table: String in ["", #"Person" ; DROP TABLE "Person"#, "sqlite_master", "SQLITE_extra"] {
            #expect(throws: DatabaseError.self) { try insert("{}", id: .number("1"), tag: nil, into: table, in: database) }
        }
    }

    // MARK: The server's version

    @Test func aRowInSyncTakesTheServersVersion() throws {
        let database: Database = try Database()
        var synced: Database.Row = try Database.Row(person)
        synced.tag = Data([1])
        try database.insert(synced, into: "Person")
        var server: Person = person
        server.age = 50
        try insert(try json(server), id: try id, tag: Data([2]), in: database)
        let stored: Database.Row = try #require(try database.fetch(id: try id, in: "Person"))
        #expect(try stored.decode(Person.self) == server)
        #expect(stored.tag == Data([2]) && stored.base == nil)
        #expect(!stored.needsUpload)
    }

    @Test func anEditHereMergesWithTheServersVersion() throws {
        let database: Database = try Database()
        // Synced at version 1, then edited here.
        var local: Person = person
        local.firstName = "Augusta"
        var row: Database.Row = try Database.Row(local)
        row.base = try JSONBEncoder().encode(person)
        row.tag = Data([1])
        try database.insert(row, into: "Person")
        // Version 2 changed another field.
        var server: Person = person
        server.age = 50
        try insert(try json(server), id: try id, tag: Data([2]), in: database)

        let stored: Database.Row = try #require(try database.fetch(id: try id, in: "Person"))
        var both: Person = local
        both.age = 50
        #expect(try stored.decode(Person.self) == both)
        // Still to upload, now against version 2.
        #expect(stored.tag == Data([2]))
        #expect(try stored.base == JSONBEncoder().encode(server))
        #expect(stored.failure == nil)
    }

    @Test func anEditThatMatchesTheServersVersionIsInSync() throws {
        let database: Database = try Database()
        var edited: Person = person
        edited.age = 50
        var row: Database.Row = try Database.Row(edited)
        row.base = try JSONBEncoder().encode(person)
        row.tag = Data([1])
        try database.insert(row, into: "Person")
        try insert(try json(edited), id: try id, tag: Data([2]), in: database)
        let stored: Database.Row = try #require(try database.fetch(id: try id, in: "Person"))
        #expect(stored.value == row.value)
        #expect(stored.tag == Data([2]) && stored.base == nil)
    }

    @Test func aDeleteHereOfAnEditOnTheServerIsStamped() throws {
        let database: Database = try Database()
        var row: Database.Row = try Database.Row(person)
        row.base = row.value
        row.value = nil
        row.tag = Data([1])
        try database.insert(row, into: "Person")
        var server: Person = person
        server.age = 50
        try insert(try json(server), id: try id, tag: Data([2]), in: database)
        let stored: Database.Row = try #require(try database.fetch(id: try id, in: "Person"))
        #expect(stored.failure == .localMergeConflict)
        #expect(stored.isDeleted)
        #expect(try stored.base == JSONBEncoder().encode(server))
        #expect(stored.tag == Data([2]))
    }

    @Test func aRowNeverSyncedMergesWithTheServersAndWins() throws {
        let database: Database = try Database()
        var local: Person = person
        local.age = 40
        try database.insert(try Database.Row(local), into: "Person")
        var server: Person = person
        server.age = 50
        try insert(try json(server), id: try id, tag: Data([1]), in: database)
        let stored: Database.Row = try #require(try database.fetch(id: try id, in: "Person"))
        #expect(try stored.decode(Person.self) == local)
        #expect(stored.tag == Data([1]))
        #expect(try stored.base == JSONBEncoder().encode(server))
    }

    // MARK: A write made here

    @Test func withoutATagItIsAnEditToUpload() throws {
        let database: Database = try Database()
        var synced: Database.Row = try Database.Row(person)
        synced.tag = Data([1])
        try database.insert(synced, into: "Person")
        var edited: Person = person
        edited.age = 50
        try insert(try json(edited), id: try id, tag: nil, in: database)
        let stored: Database.Row = try #require(try database.fetch(id: try id, in: "Person"))
        #expect(try stored.decode(Person.self) == edited)
        #expect(stored.tag == Data([1]))
        #expect(stored.base == synced.value)
        #expect(stored.needsUpload)
    }
}
