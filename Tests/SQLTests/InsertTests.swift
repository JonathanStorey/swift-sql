import Foundation
@testable import SQL
import Synchronization
import Testing
import Versioning

@Suite struct InsertTests {
    @Test func insertWritesADraftOnly() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        context.insert(SQLTests.person)

        let id: Database.Row.ID = try JSONRepresentation(SQLTests.person.id)
        let draft: Database.Row = try #require(try context.drafts.row(id: id, in: "Person"))
        #expect(try draft.decode(Person.self) == SQLTests.person)
        #expect(draft.schema == (try context.schema(for: Person.self)).id)
        #expect(draft.failure == nil)
        #expect(draft.base == nil)
        #expect(draft.tag == nil)
        // Nothing reaches the disk until commit.
        #expect(try database.row(id: id, in: "Person") == nil)
        #expect(context.pending.withLock { $0 == nil })
    }

    @Test func insertingAgainReplacesTheDraft() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        var order: Order = SQLTests.order
        context.insert(order)
        order.notes = "Ring twice."
        context.insert(order)

        // An integer id stays an integer.
        let draft: Database.Row = try #require(try context.drafts.row(id: .number("1042"), in: "Order"))
        #expect(try draft.decode(Order.self) == order)
    }

    @Test func firstTouchChecksOutTheDisk() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let id: Database.Row.ID = try JSONRepresentation(SQLTests.person.id)
        let original: Database.Row = try Database.Row(SQLTests.person)
        try database.update(id: original.id, in: "Person") { $0 = original }

        var edited: Person = SQLTests.person
        edited.nickname = "Countess"
        context.insert(edited)
        #expect(try context.drafts.row(id: id, in: "Person")?.base == original.value)

        // The disk changes after checkout; the draft keeps the version it started from.
        var newer: Person = SQLTests.person
        newer.age = 37
        let newerRow: Database.Row = try Database.Row(newer)
        try database.update(id: id, in: "Person") { $0 = newerRow }
        edited.nickname = "Ada"
        context.insert(edited)
        #expect(try context.drafts.row(id: id, in: "Person")?.base == original.value)
    }

    @Test func insertingResolvesAFailure() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let id: Database.Row.ID = try JSONRepresentation(SQLTests.person.id)
        let row: Database.Row = try Database.Row(SQLTests.person)
        try database.update(id: id, in: "Person") { $0 = row }
        context.insert(SQLTests.person)

        // The disk moves on, and a commit could not merge.
        var newer: Person = SQLTests.person
        newer.age = 37
        let disk: Database.Row = try Database.Row(newer)
        try database.update(id: disk.id, in: "Person") { $0 = disk }
        try context.drafts.update(id: id, in: "Person") { (draft: inout Database.Row?) -> Void in draft?.failure = .localMergeConflict }
        #expect(try context.drafts.row(id: id, in: "Person")?.failure == .localMergeConflict)

        // The app's resolution clears it, against the disk's value now.
        context.insert(newer)
        let resolved: Database.Row = try #require(try context.drafts.row(id: id, in: "Person"))
        #expect(resolved.failure == nil)
        #expect(resolved.base == disk.value)
    }

    @Test func databaseErrorsWaitForCommit() throws {
        let database: Database = try Database()
        let context: Database.Context = try Database.Context(database)
        try database.close()
        // Checking out from a closed database fails; insert keeps the error instead of throwing or trapping.
        context.insert(SQLTests.person)
        context.insert(SQLTests.order)
        let pending: DatabaseError? = context.pending.withLock { $0 as? DatabaseError }
        #expect(pending?.code == DatabaseError.closed.code)
    }

    @Test func failureIsStoredByName() throws {
        let database: Database = try Database()
        var row: Database.Row = try Database.Row(SQLTests.person)
        row.failure = .recordTooLarge
        row.tag = Data([1, 2])
        row.schema = UUID()
        try database.update(id: row.id, in: "Person") { $0 = row }
        let read: Database.Row = try #require(try database.row(id: row.id, in: "Person"))
        #expect(read.failure == .recordTooLarge)
        #expect(read.schema == row.schema)
        #expect(read.tag == row.tag)
        #expect(read.value == row.value)
        #expect(abs(read.modified.timeIntervalSince(row.modified)) < 0.001)
        #expect(Database.Failure(rawValue: "recordTooLarge") == .recordTooLarge)
    }

    @Test func richModelsRoundTrip() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        context.insert(SQLTests.profile)
        let id: Database.Row.ID = try JSONRepresentation(SQLTests.profile.id)
        let draft: Database.Row = try #require(try context.drafts.row(id: id, in: "Profile"))
        #expect(try draft.decode(Profile.self) == SQLTests.profile)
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
