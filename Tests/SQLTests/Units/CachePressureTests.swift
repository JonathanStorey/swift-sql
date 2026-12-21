import Foundation
@testable import SQL
import Synchronization
import Testing
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// The statements a connection keeps, and the index names a database remembers, when predicates spell their own
/// values: a dictionary read by a captured key puts that key in the SQL and in the index's name, so both are bounded.
@Suite struct CachePressureTests {
    /// How many notes of `PredicateTests.items` have `value` under `key` in `counts`, as the main context counts them.
    func count(_ database: Database, key: String, value: Int) throws -> Int {
        try database.mainContext.fetchCount(Item.self, where: #Predicate<Item> { $0.counts[key] == value })
    }

    /// Counts by changing keys stay right while their statements are cleared now and then.
    @Test func countsByChangingKeysSurviveClearing() throws {
        let database: Database = try PredicateTests.database()
        for index: Int in 0..<32 {
            let key: String = ["x", "y", "missing"][index % 3]
            let value: Int = index % 4
            let expected: Int = PredicateTests.items.filter { (item: Item) -> Bool in item.counts[key] == value }.count
            #expect(try count(database, key: key, value: value) == expected)
            if index % 5 == 4 {
                database.mainContext.drafts.connection.withLock { (drafts: inout Database.Connection) -> Void in
                    for statement: OpaquePointer in drafts.statements.values { sqlite3_finalize(statement) }
                    drafts.statements.removeAll()
                }
            }
        }
    }

    /// A shape whose constant changes keeps one statement and asks for one index.
    @Test func changingAConstantKeepsOneStatement() throws {
        let database: Database = try PredicateTests.database()
        let context: Database.Context = database.mainContext
        var kept: Int = 0
        for index: Int in 0..<100 {
            let value: Int = index % 7
            let count: Int = try context.fetchCount(Item.self, where: #Predicate<Item> { $0.rank == value })
            #expect(count == PredicateTests.items.filter { (item: Item) -> Bool in item.rank == value }.count)
            let statements: Int = context.drafts.connection.withLock { (drafts: inout Database.Connection) -> Int in drafts.statements.count }
            if index == 3 { kept = statements }
            if index > 3 { #expect(statements == kept) }
        }
        #expect(database.indexes.withLock { (requests: inout Database.IndexRequests) -> Int in requests.asked.count } == 1)
    }

    /// A list and a count for each of 900 keys keep no more than `Database.statementLimit` statements, and stay right.
    @Test func manyKeysKeepBoundedStatements() throws {
        let database: Database = try PredicateTests.database()
        let context: Database.Context = database.mainContext
        for index: Int in 0..<900 {
            let key: String = "field\(index)"
            let predicate: Predicate<Item> = #Predicate<Item> { $0.counts[key] == 1 }
            #expect(try context.fetch(Item.self, where: predicate, limit: 1).isEmpty)
            #expect(try context.fetchCount(Item.self, where: predicate) == 0)
            if index % 10 == 0 { #expect(try count(database, key: "x", value: 1) == 1) }
        }
        context.drafts.connection.withLock { (drafts: inout Database.Connection) -> Void in
            #expect(drafts.statements.count <= Database.statementLimit)
        }
    }

    /// SQL that `String` calls equal but whose bytes differ, as an NFC and an NFD "é" do, gets its own statement.
    @Test func aStatementKeepsItsSQLsExactBytes() throws {
        let database: Database = try Database()
        try database.connection.withLock { (connection: inout Database.Connection) throws -> Void in
            for spelling: String in ["é", "e\u{301}", "é"] {
                let statement: OpaquePointer = try connection.statement(listing: "SELECT '\(spelling)'")
                defer { sqlite3_reset(statement) }
                try #require(sqlite3_step(statement) == SQLITE_ROW)
                let value: String = String(cString: sqlite3_column_text(statement, 0))
                #expect(Array(value.utf8) == Array(spelling.utf8))
            }
        }
    }

    /// 10,000 index names are remembered only up to `Database.indexRequestLimit`, and a shape asked for twice before
    /// that is still built at the next commit.
    @Test func indexRequestsStayBounded() throws {
        let database: Database = try PredicateTests.database()
        database.index(["modified"], on: "Item")
        database.index(["modified"], on: "Item")
        for index: Int in 0..<10_000 { database.index(["modified + \(index)"], on: "Item") }
        try database.commit()
        database.indexes.withLock { (requests: inout Database.IndexRequests) -> Void in
            #expect(requests.asked.count == Database.indexRequestLimit)
            #expect(requests.asked["Item(modified)"] == true)
            #expect(requests.wanted.isEmpty)
        }
    }
}
