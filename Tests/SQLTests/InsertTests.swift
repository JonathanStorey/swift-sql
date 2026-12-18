import Foundation
@testable import SQL
import Synchronization
import Testing
import Versioning

/// Rows and models stored whole: every column, and the Swift and Foundation types apps commonly store.
@Suite struct InsertTests {
    @Test func failureIsStoredByName() throws {
        let database: Database = try Database()
        var row: Database.Row = try Database.Row(SQLTests.person)
        row.failure = .recordTooLarge
        row.tag = Data([1, 2])
        row.schema = UUID()
        // Every document column, each with its own bytes, so a swapped column shows.
        row.theirs = Data([0x0C])
        row.base = Data([0x1C, 0x00])
        try database.insert(row, into: "Person")
        let read: Database.Row = try #require(try database.fetch(id: row.id, in: "Person"))
        #expect(read.failure == .recordTooLarge)
        #expect(read.schema == row.schema)
        #expect(read.tag == row.tag)
        #expect(read.ours == row.ours)
        #expect(read.theirs == row.theirs)
        #expect(read.base == row.base)
        #expect(abs(read.modified.timeIntervalSince(row.modified)) < 0.001)
        #expect(Database.Failure(rawValue: "recordTooLarge") == .recordTooLarge)
    }

    @Test func richModelsRoundTrip() throws {
        let database: Database = try Database()
        try database.transaction { (connection: inout Database.Connection) -> Void in try connection.insert(SQLTests.profile) }
        let fetched: Profile? = try database.connection.withLock { connection in try connection.fetch(Profile.self, id: SQLTests.profile.id) }
        #expect(fetched == SQLTests.profile)
        // The same value JSONEncoder and JSONDecoder would give.
        let viaJSON: Profile = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(SQLTests.profile))
        #expect(viaJSON == SQLTests.profile)
    }

    @Test func codableEdgeCasesRoundTrip() throws {
        let value: EdgeCases = SQLTests.edgeCases
        let blob: Data = try JSONBEncoder().encode(value)
        #expect(SQLite().inspect(blob).isValid)
        #expect(try JSONBDecoder().decode(EdgeCases.self, from: blob) == value)
        // JSONEncoder and JSONDecoder give the same value back.
        #expect(try JSONDecoder().decode(EdgeCases.self, from: JSONEncoder().encode(value)) == value)
        // And SQLite reads the blob as the same document JSONEncoder writes.
        let text: Data = try #require(SQLite().inspect(blob).json?.data(using: .utf8))
        #expect(try JSONDecoder().decode(EdgeCases.self, from: text) == value)
    }
}
