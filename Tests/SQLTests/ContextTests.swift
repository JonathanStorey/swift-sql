import Foundation
@testable import SQL
import Testing
import Versioning

@Suite struct ContextTests {
    @Test func startsEmptyAndOpen() throws {
        let database: Database = try Database()
        let context: Database.Context = try Database.Context(database)
        #expect(context.database === database)
        #expect(context.drafts !== database)
        #expect(context.drafts.isOpen)
        #expect(context.drafts.container === database)
        #expect(database.container == nil)
    }

    @Test func schemasBelongToTheDatabase() throws {
        let database: Database = try Database()
        let first: Database.Context = try Database.Context(database)
        let second: Database.Context = try Database.Context(database)
        // The context learns the type first; the schema lands in the database's registry.
        let schema: JSONSchema = try first.drafts.schema(for: Person.self)
        #expect(database.schemas == ["Person": schema])
        #expect(first.drafts.schemas.isEmpty)
        // Another context finds it already there.
        #expect(try second.drafts.schema(for: Person.self) == schema)
        #expect(database.schemas.count == 1)
    }

    @Test func contextKeepsItsDatabase() throws {
        weak var weakDatabase: Database? = nil
        let context: Database.Context = try {
            let database: Database = try Database()
            weakDatabase = database
            return try Database.Context(database)
        }()
        #expect(weakDatabase != nil)
        #expect(context.database.isOpen)
    }

    @Test func mainContextIsTheSameOnEveryAccess() throws {
        let database: Database = try Database()
        let first: Database.Context = database.mainContext
        let second: Database.Context = database.mainContext
        #expect(first.database === database)
        #expect(first.drafts === second.drafts)
        #expect(first.drafts.container === database)
        #expect(try Database.Context(database).drafts !== first.drafts)
    }

    @Test func mainContextMakesNoCycle() throws {
        weak var weakDatabase: Database? = nil
        do {
            let database: Database = try Database()
            weakDatabase = database
            _ = database.mainContext
        }
        #expect(weakDatabase == nil)
    }

    @Test func eachContextHasItsOwnDrafts() throws {
        let database: Database = try Database()
        let first: Database.Context = try Database.Context(database)
        let second: Database.Context = try Database.Context(database)
        #expect(first.drafts !== second.drafts)
    }
}
