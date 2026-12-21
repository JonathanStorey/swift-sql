import Dispatch
import Foundation
@testable import SQL
import Synchronization
import Testing
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

private func sample(_ context: Database.Context) throws -> (count: Int, bytes: Int) {
    try context.drafts.connection.withLock { connection in
        var bytes: Int32 = 0
        var unused: Int32 = 0
        let code = sqlite3_db_status(connection.handle, SQLITE_DBSTATUS_STMT_USED, &bytes, &unused, 0)
        guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: connection.handle!) }
        return (connection.listCache.count, Int(bytes))
    }
}

private func matches(_ db: Database, key: String, value: Int) throws -> Int {
    try db.mainContext.fetchCount(Item.self, where: #Predicate<Item> { $0.counts[key] == value })
}

@Test func dynamicKeysAndValuesSurviveCacheRelease() throws {
    let db = try PredicateTests.database()
    for i in 0..<32 {
        let key = ["x", "y", "missing"][i % 3]
        let value = i % 4
        let expected = PredicateTests.items.filter { $0.counts[key] == value }.count
        #expect(try matches(db, key: key, value: value) == expected)
        if i % 5 == 4 { db.mainContext.drafts.connection.withLock { $0.listCache.clear() } }
    }
}

/// Run alone with BENCHMARK=1 swift test -c release -Xswiftc -enable-testing --filter statementPressure
@Test(.enabled(if: ProcessInfo.processInfo.environment["BENCHMARK"] == "1"))
func statementPressure() throws {
    for keys in [1, 16, 256, 10_000] {
        let db = try PredicateTests.database()
        let context = db.mainContext
        var total = 0
        let start = DispatchTime.now().uptimeNanoseconds
        for i in 0..<10_000 {
            let n = i % keys
            let key = n == 0 ? "x" : "field\(n)"
            total += try matches(db, key: key, value: (i / keys) % 2 + 1)
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        let (kept, bytes) = try sample(context)
        let requests = db.indexes.withLock { $0.count }
        var expected = 0
        for i in stride(from: 0, to: 10_000, by: keys) {
            let target = (i / keys) % 2 + 1
            expected += PredicateTests.items.filter { $0.counts["x"] == target }.count
        }
        try #require(total == expected)
        print("CACHE \(keys) \(kept) \(bytes) \(requests) \(ms)")
    }
}

@Test func changingBoundValuesReusesIndexedShape() throws {
    let db = try PredicateTests.database()
    let context = db.mainContext
    var warm = 0
    for i in 0..<100 {
        let value = i % 7
        let count = try context.fetchCount(Item.self, where: #Predicate<Item> { $0.rank == value })
        #expect(count == PredicateTests.items.filter { $0.rank == value }.count)
        let (kept, _) = try sample(context)
        if i == 3 { warm = kept }
        if i > 3 { #expect(kept == warm) }
    }
    #expect(db.indexes.withLock { $0.count } == 1)
}

@Test func listCacheEvictsColdQueriesAndSkipsOversizedSQL() throws {
    let db = try Database()
    try db.connection.withLock { connection in
        let fixed = try connection.statement("SELECT 42")
        let hot = try connection.listQuery("SELECT 0")
        connection.listCache.release(hot)
        for n in 1...700 {
            let cold = try connection.listQuery("SELECT \(n)")
            connection.listCache.release(cold)
            let reused = try connection.listQuery("SELECT 0")
            #expect(reused === hot)
            connection.listCache.release(reused)
        }
        #expect(connection.listCache.count <= 512)
        #expect(connection.listCache.bytes <= 1 << 20)
        let before = connection.listCache.count
        let large = try connection.listQuery("SELECT 1 /*" + String(repeating: "x", count: 1 << 20) + "*/")
        #expect(sqlite3_step(large.statement) == SQLITE_ROW)
        connection.listCache.release(large)
        #expect(connection.listCache.count == before)
        #expect(try connection.statement("SELECT 42") == fixed)
        #expect(sqlite3_step(fixed) == SQLITE_ROW)
        sqlite3_reset(fixed)
    }
    try db.close()
}

@Test func mixedListsAndCountsStayBounded() throws {
    let db = try PredicateTests.database()
    let context = db.mainContext
    for n in 0..<900 {
        let key = "field\(n)"
        let predicate = #Predicate<Item> { $0.counts[key] == 1 }
        #expect(try context.fetch(Item.self, where: predicate, limit: 1).isEmpty)
        #expect(try context.fetchCount(Item.self, where: predicate) == 0)
        if n % 10 == 0 { #expect(try matches(db, key: "x", value: 1) == 1) }
    }
    context.drafts.connection.withLock { connection in
        #expect(connection.listCache.count > 0)
        #expect(connection.listCache.count <= 512)
        #expect(connection.listCache.bytes <= 1 << 20)
        #expect(connection.statements.count < 20)
    }
}

@Test func cachedQueriesPreserveExactSQLBytes() throws {
    let db = try Database()
    try db.connection.withLock { connection in
        for spelling in ["é", "e\u{301}", "é"] {
            let query = try connection.listQuery("SELECT '\(spelling)'")
            defer { connection.listCache.release(query) }
            try #require(sqlite3_step(query.statement) == SQLITE_ROW)
            let value = String(cString: sqlite3_column_text(query.statement, 0))
            #expect(Array(value.utf8) == Array(spelling.utf8))
        }
        #expect(connection.listCache.count == 2)
    }
}

@Test func indexRequestsRetainRecurringShapesUnderPressure() throws {
    let db = try PredicateTests.database()
    let hot = ["modified"]
    db.index(hot, on: "Item")
    // Use real SQLite columns and vary only the expression constant.
    for i in 0..<10_000 {
        db.index(["modified + \(i)"], on: "Item")
        if i % 50 == 0 { db.index(hot, on: "Item") }
    }
    db.indexes.withLock { requests in
        #expect(requests.count <= 512)
        #expect(requests.truncated)
        #expect(requests.ask("Item(modified)") == true)
        #expect(requests.ask("Item(modified + 0)") == nil)
    }
}

@Test func requestBudgetAndLateSettlement() {
    var requests = Database.IndexRequests()
    let long = String(repeating: "x", count: Database.IndexRequests.budget)
    for i in 0..<3 { _ = requests.ask(String(i) + long.dropFirst()) }
    #expect(requests.count == 2)
    #expect(requests.completeHistory == nil)
    requests.settle("0" + long.dropFirst())
    #expect(requests.count == 2)
    #expect(requests.ask(long + "x") == nil)
    #expect(requests.count == 2)
}

@Test func nestedQueryCannotReplaceInUseStatement() throws {
    let db = try Database()
    try db.connection.withLock { connection in
        let sql = "SELECT 1 UNION ALL SELECT 2"
        let first = try connection.listQuery(sql)
        connection.listCache.release(first)
        let outer = try connection.listQuery(sql)
        defer { connection.listCache.release(outer) }
        try #require(sqlite3_step(outer.statement) == SQLITE_ROW)
        let inner = try connection.listQuery(sql)
        #expect(inner !== outer)
        connection.listCache.release(inner)
        try #require(sqlite3_step(outer.statement) == SQLITE_ROW)
        #expect(sqlite3_column_int(outer.statement, 0) == 2)
    }
    try db.close()
}
