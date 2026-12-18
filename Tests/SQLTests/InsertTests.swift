import Dispatch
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
        let draft: Database.Row = try #require(try context.drafts.fetch(id: id, in: "Person"))
        #expect(try draft.decode(Person.self) == SQLTests.person)
        #expect(draft.schema == (try JSONSchema(for: Person.self)).id)
        #expect(draft.failure == nil)
        #expect(draft.theirs == nil)
        #expect(draft.tag == nil)
        // Nothing reaches the disk until commit.
        #expect(try database.fetch(id: id, in: "Person") == nil)
        #expect(context.pending.withLock { $0 == nil })
    }

    @Test func deleteLeavesATombstoneDraft() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let id: Database.Row.ID = try JSONRepresentation(SQLTests.person.id)
        let disk: Database.Row = try Database.Row(SQLTests.person)
        try database.insert(disk, into: "Person")

        context.delete(Person.self, id: SQLTests.person.id)
        let tombstone: Database.Row = try #require(try context.drafts.fetch(id: id, in: "Person"))
        #expect(tombstone.isDeleted)
        #expect(tombstone.theirs == disk.value)
        #expect(tombstone.schema == (try JSONSchema(for: Person.self)).id)
        // Nothing reaches the disk until commit.
        #expect(try database.fetch(id: id, in: "Person")?.value == disk.value)
        #expect(context.pending.withLock { $0 == nil })

        // Inserting again brings it back, against the same checkout.
        context.insert(SQLTests.person)
        let revived: Database.Row = try #require(try context.drafts.fetch(id: id, in: "Person"))
        #expect(try revived.decode(Person.self) == SQLTests.person)
        #expect(revived.theirs == disk.value)
    }

    @Test func deletingWhatWasNeverStored() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        context.delete(Order.self, id: 7)
        let tombstone: Database.Row = try #require(try context.drafts.fetch(id: .number("7"), in: "Order"))
        #expect(tombstone.isDeleted)
        #expect(tombstone.theirs == nil)
    }

    @Test func insertingAgainReplacesTheDraft() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        var order: Order = SQLTests.order
        context.insert(order)
        order.notes = "Ring twice."
        context.insert(order)

        // An integer id stays an integer.
        let draft: Database.Row = try #require(try context.drafts.fetch(id: .number("1042"), in: "Order"))
        #expect(try draft.decode(Order.self) == order)
    }

    @Test func firstTouchChecksOutTheDisk() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let id: Database.Row.ID = try JSONRepresentation(SQLTests.person.id)
        let original: Database.Row = try Database.Row(SQLTests.person)
        try database.insert(original, into: "Person")

        var edited: Person = SQLTests.person
        edited.nickname = "Countess"
        context.insert(edited)
        #expect(try context.drafts.fetch(id: id, in: "Person")?.theirs == original.value)

        // The disk changes after checkout; the draft keeps the version it started from.
        var newer: Person = SQLTests.person
        newer.age = 37
        try database.insert(try Database.Row(newer), into: "Person")
        edited.nickname = "Ada"
        context.insert(edited)
        #expect(try context.drafts.fetch(id: id, in: "Person")?.theirs == original.value)
    }

    @Test func insertingResolvesAFailure() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let id: Database.Row.ID = try JSONRepresentation(SQLTests.person.id)
        try database.insert(try Database.Row(SQLTests.person), into: "Person")
        context.insert(SQLTests.person)

        // The disk moves on, and a commit could not merge.
        var newer: Person = SQLTests.person
        newer.age = 37
        let disk: Database.Row = try Database.Row(newer)
        try database.insert(disk, into: "Person")
        var failed: Database.Row = try #require(try context.drafts.fetch(id: id, in: "Person"))
        failed.failure = .localMergeConflict
        try context.drafts.insert(failed, into: "Person")
        #expect(try context.drafts.fetch(id: id, in: "Person")?.failure == .localMergeConflict)

        // The app's resolution clears it, against the disk's value now.
        context.insert(newer)
        let resolved: Database.Row = try #require(try context.drafts.fetch(id: id, in: "Person"))
        #expect(resolved.failure == nil)
        #expect(resolved.theirs == disk.value)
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
        let context: Database.Context = database.mainContext
        context.insert(SQLTests.profile)
        let id: Database.Row.ID = try JSONRepresentation(SQLTests.profile.id)
        let draft: Database.Row = try #require(try context.drafts.fetch(id: id, in: "Profile"))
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

    // MARK: Deletes and inserts together

    @Test func deletingAgainKeepsTheCheckout() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let id: Database.Row.ID = try JSONRepresentation(SQLTests.person.id)
        let original: Database.Row = try Database.Row(SQLTests.person)
        try database.insert(original, into: "Person")
        context.delete(Person.self, id: SQLTests.person.id)

        // The disk moves on; the tombstone keeps the version it was deleted against.
        var newer: Person = SQLTests.person
        newer.age = 37
        try database.insert(try Database.Row(newer), into: "Person")
        context.delete(Person.self, id: SQLTests.person.id)
        let tombstone: Database.Row = try #require(try context.drafts.fetch(id: id, in: "Person"))
        #expect(tombstone.isDeleted)
        #expect(tombstone.theirs == original.value)
    }

    @Test func deletingAnEditKeepsItsCheckout() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let id: Database.Row.ID = try JSONRepresentation(SQLTests.person.id)
        let original: Database.Row = try Database.Row(SQLTests.person)
        try database.insert(original, into: "Person")
        var edited: Person = SQLTests.person
        edited.nickname = "Countess"
        context.insert(edited)

        var newer: Person = SQLTests.person
        newer.age = 37
        try database.insert(try Database.Row(newer), into: "Person")
        context.delete(Person.self, id: SQLTests.person.id)
        let tombstone: Database.Row = try #require(try context.drafts.fetch(id: id, in: "Person"))
        #expect(tombstone.isDeleted)
        #expect(tombstone.theirs == original.value)
    }

    @Test func deletingAndInsertingByTurnsKeepsOneCheckout() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let id: Database.Row.ID = try JSONRepresentation(SQLTests.person.id)
        let original: Database.Row = try Database.Row(SQLTests.person)
        try database.insert(original, into: "Person")

        var person: Person = SQLTests.person
        for round: Int in 1...5 {
            person.age = 36 + round
            context.insert(person)
            let inserted: Database.Row = try #require(try context.drafts.fetch(id: id, in: "Person"))
            #expect(try inserted.decode(Person.self) == person)
            #expect(inserted.theirs == original.value)

            context.delete(Person.self, id: person.id)
            let deleted: Database.Row = try #require(try context.drafts.fetch(id: id, in: "Person"))
            #expect(deleted.isDeleted)
            #expect(deleted.theirs == original.value)
        }
        // The disk never changed.
        #expect(try database.fetch(id: id, in: "Person")?.value == original.value)
        #expect(context.pending.withLock { $0 == nil })
    }

    @Test func deletingResolvesAFailure() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let id: Database.Row.ID = try JSONRepresentation(SQLTests.person.id)
        try database.insert(try Database.Row(SQLTests.person), into: "Person")
        context.insert(SQLTests.person)

        // The disk moves on, and a commit could not merge.
        var newer: Person = SQLTests.person
        newer.age = 37
        let disk: Database.Row = try Database.Row(newer)
        try database.insert(disk, into: "Person")
        var failed: Database.Row = try #require(try context.drafts.fetch(id: id, in: "Person"))
        failed.failure = .localMergeConflict
        try context.drafts.insert(failed, into: "Person")

        // Deleting is a resolution too: the failure clears, against the disk's value now.
        context.delete(Person.self, id: SQLTests.person.id)
        let tombstone: Database.Row = try #require(try context.drafts.fetch(id: id, in: "Person"))
        #expect(tombstone.isDeleted)
        #expect(tombstone.failure == nil)
        #expect(tombstone.theirs == disk.value)
    }

    @Test func deletingWhatTheDiskAlreadyDeleted() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let id: Database.Row.ID = try JSONRepresentation(SQLTests.person.id)
        var diskTombstone: Database.Row = try Database.Row(SQLTests.person)
        diskTombstone.ours = Database.Row.tombstone
        try database.insert(diskTombstone, into: "Person")

        context.delete(Person.self, id: SQLTests.person.id)
        let tombstone: Database.Row = try #require(try context.drafts.fetch(id: id, in: "Person"))
        #expect(tombstone.isDeleted)
        #expect(tombstone.theirs == nil)
    }

    @Test func deletingTouchesOnlyItsId() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        var other: Person = SQLTests.person
        other.id = UUID()
        other.firstName = "Charles"
        context.insert(SQLTests.person)
        context.insert(other)

        context.delete(Person.self, id: SQLTests.person.id)
        let deleted: Database.Row = try #require(try context.drafts.fetch(id: try JSONRepresentation(SQLTests.person.id), in: "Person"))
        let kept: Database.Row = try #require(try context.drafts.fetch(id: try JSONRepresentation(other.id), in: "Person"))
        #expect(deleted.isDeleted)
        #expect(try kept.decode(Person.self) == other)
    }

    @Test func deletingInOneContextLeavesAnother() throws {
        let database: Database = try Database()
        let first: Database.Context = database.mainContext
        let second: Database.Context = try Database.Context(database)
        let id: Database.Row.ID = try JSONRepresentation(SQLTests.person.id)
        try database.insert(try Database.Row(SQLTests.person), into: "Person")

        second.insert(SQLTests.person)
        first.delete(Person.self, id: SQLTests.person.id)
        #expect(try first.drafts.fetch(id: id, in: "Person")?.isDeleted == true)
        #expect(try second.drafts.fetch(id: id, in: "Person")?.isDeleted == false)
        #expect(try database.fetch(id: id, in: "Person")?.isDeleted == false)
    }

    @Test func concurrentInsertsAndDeletesShareOneCheckout() throws {
        let database: Database = try Database()
        let contexts: [Database.Context] = [database.mainContext, try Database.Context(database)]
        let id: Database.Row.ID = try JSONRepresentation(SQLTests.person.id)
        let original: Database.Row = try Database.Row(SQLTests.person)
        try database.insert(original, into: "Person")

        // Both contexts read the container inside their own drafts' lock, from many threads at once. Locks are
        // always taken drafts first, so this finishes; each context checks out the same version.
        DispatchQueue.concurrentPerform(iterations: 200) { (index: Int) in
            let context: Database.Context = contexts[index % 2]
            if index % 3 == 0 {
                context.delete(Person.self, id: SQLTests.person.id)
            } else {
                var person: Person = SQLTests.person
                person.age = index
                context.insert(person)
            }
        }
        for context: Database.Context in contexts {
            #expect(context.pending.withLock { $0 == nil })
            #expect(try context.drafts.fetch(id: id, in: "Person")?.theirs == original.value)
        }
    }
}
