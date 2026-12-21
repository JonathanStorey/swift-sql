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
        var peak = 0
        var total = 0
        let start = DispatchTime.now().uptimeNanoseconds
        for i in 0..<10_000 {
            let n = i % keys
            let key = n == 0 ? "x" : "field\(n)"
            total += try matches(db, key: key, value: (i / keys) % 2 + 1)
            if i % 64 == 63 {
                peak = max(peak, try sample(context).bytes)
            }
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
        print("CACHE \(keys) \(kept) \(bytes) \(max(peak, bytes)) \(requests) \(ms)")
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
