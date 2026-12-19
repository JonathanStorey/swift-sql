import Foundation
@testable import SQL
import Testing
import Versioning

@Suite struct ContextTests {
    @Test func startsEmptyAndOpen() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        #expect(context.container === database)
        #expect(context.drafts !== database)
        #expect(context.drafts.isOpen)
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
        try database.transaction { (connection: inout Database.Connection) -> Void in try connection.insert(person) }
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
        #expect(try database.transaction { (connection: inout Database.Connection) throws -> Int? in try connection.fetch(Person.self, id: person.id)?.age } == SQLTests.person.age)
        try context.save()
        #expect(try database.transaction { (connection: inout Database.Connection) throws -> Int? in try connection.fetch(Person.self, id: person.id)?.age } == person.age)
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
        try database.transaction { (connection: inout Database.Connection) -> Void in try connection.insert(SQLTests.person) }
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

    @Test func aContainerErrorWaitsForSave() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        try database.close()
        // Inserting cannot throw: the closed container's error waits for the save.
        context.insert(SQLTests.person)
        let draft: Database.Row? = try context.drafts.fetch(id: Database.Row.ID(id: SQLTests.person.id), in: Database.tableName(for: Person.self))
        #expect(draft?.base == nil)
        #expect(throws: DatabaseError.self) { try context.save() }
        #expect(try context.drafts.fetch(id: Database.Row.ID(id: SQLTests.person.id), in: Database.tableName(for: Person.self)) != nil)
    }
}
