import Foundation
@testable import SQL
import Synchronization
import Testing
import Versioning

@Suite struct ContextTests {
    @Test func keepsItsContainer() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        #expect(context.container === database)
    }

    @Test func mainContextIsTheSameOnEveryAccess() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        #expect(database.mainContext === context)
        #expect(context.container === database)
        #expect(Database.Context(database) !== context)
    }

    @Test func mainContextMakesNoCycle() throws {
        weak var weakDatabase: Database? = nil
        weak var weakContext: Database.Context? = nil
        do {
            let database: Database = try Database()
            weakDatabase = database
            weakContext = database.mainContext
        }
        #expect(weakDatabase == nil)
        #expect(weakContext == nil)
    }

    @Test func separateContextKeepsItsDatabase() throws {
        weak var weakDatabase: Database? = nil
        let context: Database.Context = try {
            let database: Database = try Database()
            weakDatabase = database
            return Database.Context(database)
        }()
        #expect(weakDatabase != nil)
        #expect(context.container.isOpen)
    }

    @Test func separateContextReleasesItsDatabaseWithIt() throws {
        weak var weakDatabase: Database? = nil
        weak var weakContext: Database.Context? = nil
        do {
            let database: Database = try Database()
            weakDatabase = database
            let context: Database.Context = Database.Context(database)
            weakContext = context
            #expect(context.container === database)
        }
        #expect(weakDatabase == nil)
        #expect(weakContext == nil)
    }

    // MARK: Receiving from a server

    @Test func receivedChangesAreDraftsUntilSaved() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        try context.insert(json: #"{"id":"n1","title":"Title","body":"","likes":0}"#, id: .string("n1"), tag: Data([1]), type: "Note")
        context.insert(token: Data([9]))
        // Written to the context's drafts as it arrived, and not to the database.
        let draft: Database.Row = try #require(try context.drafts.fetch(id: .string("n1"), in: "Note"))
        #expect(draft.tag == Data([1]))
        #expect(draft.ours == nil && draft.base == nil)
        #expect(try database.fetch(id: .string("n1"), in: "Note") == nil)

        try context.save()
        let stored: Database.Row = try #require(try database.fetch(id: .string("n1"), in: "Note"))
        #expect(stored.tag == Data([1]))
        #expect(stored.theirs == draft.theirs)
        #expect(try context.fetchToken() == Data([9]))
        #expect(database.changeCounts.withLock { (counts: inout [String: Int]) -> Int? in counts["Note"] } == 1)

        // Saved drafts are cleared: saving again writes nothing.
        #expect(try context.drafts.fetch(id: .string("n1"), in: "Note") == nil)
        try context.save()
        #expect(database.changeCounts.withLock { (counts: inout [String: Int]) -> Int? in counts["Note"] } == 1)
    }

    @Test func aLaterChangeToARecordReplacesTheDraft() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        try context.insert(json: #"{"id":"n2","title":"Old","body":"","likes":0}"#, id: .string("n2"), tag: Data([1]), type: "Note")
        try context.save()
        try context.insert(json: #"{"id":"n1","title":"First","body":"","likes":0}"#, id: .string("n1"), tag: Data([1]), type: "Note")
        try context.insert(json: #"{"id":"n1","title":"Second","body":"","likes":0}"#, id: .string("n1"), tag: Data([2]), type: "Note")
        try context.delete(id: .string("n2"), tag: Data([3]), type: "Note")
        try context.save()
        let stored: Database.Row = try #require(try database.fetch(id: .string("n1"), in: "Note"))
        #expect(stored.tag == Data([2]))
        #expect(try JSONBDecoder().decode(Note.self, from: try #require(stored.value)).title == "Second")
        #expect(try database.fetch(id: .string("n2"), in: "Note") == nil)
    }

    @Test func aRecordThatIsNotJSONThrowsAsItArrives() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        try context.insert(json: #"{"id":"n1","title":"Title","body":"","likes":0}"#, id: .string("n1"), tag: Data([1]), type: "Note")
        #expect(throws: (any Error).self) {
            try context.insert(json: "not JSON", id: .string("n2"), tag: Data([2]), type: "Note")
        }
        #expect(try context.drafts.fetch(id: .string("n2"), in: "Note") == nil)
        #expect(throws: DatabaseError.self) { try context.delete(id: .string("n3"), tag: Data([3]), type: "_tokens") }
    }

    @Test func confirmationsAndRefusalsAreDraftsUntilSaved() throws {
        let database: Database = try Database()
        let note: Note = Note(id: "n1", title: "Title")
        try database.transaction { (connection: inout Database.Connection) -> Void in try connection.write(note) }
        let pending: Database.Row = try #require(try database.fetch(id: .string("n1"), in: "Note"))

        let refusing: Database.Context = Database.Context(database)
        try refusing.insert(failure: .recordTooLarge, id: pending.id, type: "Note")
        #expect(try database.fetch(id: .string("n1"), in: "Note")?.failure == nil)
        try refusing.save()
        #expect(try database.fetch(id: .string("n1"), in: "Note")?.failure == .recordTooLarge)

        let confirming: Database.Context = Database.Context(database)
        try confirming.insert(uploaded: pending, tag: Data([1]), type: "Note")
        #expect(try confirming.drafts.fetch(id: .string("n1"), in: "Note")?.theirs == pending.ours)
        try confirming.save()
        let stored: Database.Row = try #require(try database.fetch(id: .string("n1"), in: "Note"))
        #expect(stored.ours == nil)
        #expect(stored.theirs == pending.ours)
        #expect(stored.tag == Data([1]))
        #expect(stored.failure == nil)
    }

    @Test func rollbackDropsEveryDraftAndToken() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        try context.insert(json: #"{"id":"n1","title":"Title","body":"","likes":0}"#, id: .string("n1"), tag: Data([1]), type: "Note")
        context.insert(token: Data([9]))
        context.rollback()
        #expect(try context.drafts.fetch(id: .string("n1"), in: "Note") == nil)
        try context.save()
        #expect(try database.fetch(id: .string("n1"), in: "Note") == nil)
        #expect(try context.fetchToken() == nil)
        // The context takes the next batch as if new.
        try context.insert(json: #"{"id":"n2","title":"Next","body":"","likes":0}"#, id: .string("n2"), tag: Data([2]), type: "Note")
        try context.save()
        #expect(try database.fetch(id: .string("n2"), in: "Note") != nil)
    }

    @Test func aRefusalIsStampedOnAWaitingChange() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        try context.insert(json: #"{"id":"n1","title":"Title","body":"","likes":0}"#, id: .string("n1"), tag: Data([1]), type: "Note")
        try context.insert(failure: .recordTooLarge, id: .string("n1"), type: "Note")
        let draft: Database.Row = try #require(try context.drafts.fetch(id: .string("n1"), in: "Note"))
        #expect(draft.tag == Data([1]))
        #expect(draft.failure == .recordTooLarge)
        try context.save()
        #expect(try database.fetch(id: .string("n1"), in: "Note")?.failure == .recordTooLarge)
    }

#if false // Returns in milestone 4, when each context keeps its drafts on its own connection.
    @Test func eachContextHasItsOwnDrafts() throws {
        let database: Database = try Database()
        let first: Database.Context = Database.Context(database)
        let second: Database.Context = Database.Context(database)
        #expect(first.drafts !== second.drafts)
        #expect(first.drafts !== database.mainContext.drafts)
    }

    // MARK: Drafts

    @Test func firstInsertKeepsTheContainersValueAsBase() throws {
        let database: Database = try Database()
        var person: Person = SQLTests.person
        try database.transaction { (connection: inout Database.Connection) -> Void in try connection.write(person) }
        let stored: Data? = try database.fetch(id: Database.Row.ID(id: person.id), in: Database.tableName(for: Person.self))?.value
        let context: Database.Context = Database.Context(database)
        person.age += 1
        context.insert(person)
        person.age += 1
        context.insert(person)
        let draft: Database.Row? = try context.drafts.fetch(id: Database.Row.ID(id: person.id), in: Database.tableName(for: Person.self))
        // The first touch keeps the container's value; later inserts change only the draft's own.
        #expect(draft?.base == stored)
        #expect(try draft?.ours == JSONBEncoder().encode(person))
        #expect(draft?.theirs == nil)
        #expect(draft?.tag == nil)
        // The container is untouched until saving.
        #expect(try database.transaction { (connection: inout Database.Connection) throws -> Int? in try connection.read(Person.self, id: person.id)?.age } == SQLTests.person.age)
        try context.save()
        #expect(try database.transaction { (connection: inout Database.Connection) throws -> Int? in try connection.read(Person.self, id: person.id)?.age } == person.age)
    }

    @Test func insertWithNothingStoredHasNoBase() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        context.insert(SQLTests.person)
        let draft: Database.Row? = try context.drafts.fetch(id: Database.Row.ID(id: SQLTests.person.id), in: Database.tableName(for: Person.self))
        #expect(draft?.base == nil)
        #expect(try context.fetch(Person.self, id: SQLTests.person.id) == SQLTests.person)
    }

    @Test func deleteKeepsATombstoneDraft() throws {
        let database: Database = try Database()
        try database.transaction { (connection: inout Database.Connection) -> Void in try connection.write(SQLTests.person) }
        let context: Database.Context = Database.Context(database)
        context.delete(Person.self, id: SQLTests.person.id)
        let draft: Database.Row? = try context.drafts.fetch(id: Database.Row.ID(id: SQLTests.person.id), in: Database.tableName(for: Person.self))
        #expect(draft?.ours == Database.Row.tombstone)
        #expect(draft?.base != nil)
        #expect(try context.fetch(Person.self, id: SQLTests.person.id) == nil)
        try context.save()
        // Never synced, so the container removes it rather than keep a tombstone.
        #expect(try database.fetch(id: Database.Row.ID(id: SQLTests.person.id), in: Database.tableName(for: Person.self)) == nil)
    }

    @Test func savingNothingDoesNothing() throws {
        let database: Database = try Database()
        try Database.Context(database).save()
    }

    @Test func aClosedContainerTrapsOnFirstTouch() async {
        await #expect(processExitsWith: .failure) {
            let database: Database = try! Database()
            let context: Database.Context = Database.Context(database)
            try! database.close()
            context.insert(SQLTests.person)
        }
    }
#endif
}
