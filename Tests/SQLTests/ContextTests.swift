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
}
