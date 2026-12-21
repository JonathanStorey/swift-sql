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

/// Experimental eviction only between completed fetches in a private context.
/// Prepared pointers can still be in use inside a connection operation.
private struct Pressure {
    var retired = 0
    var scans = 0
    var highWater = 0

    mutating func sample(_ context: Database.Context, trim: Bool) throws -> (Int, Int) {
        try context.drafts.connection.withLock { connection in
            var bytes: Int32 = 0
            var unused: Int32 = 0
            let code = sqlite3_db_status(connection.handle, SQLITE_DBSTATUS_STMT_USED, &bytes, &unused, 0)
            guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: connection.handle!) }
            highWater = max(highWater, Int(bytes))
            let count = connection.statements.count
            if trim {
                for statement in connection.statements.values {
                    precondition(sqlite3_stmt_busy(statement) == 0)
                    scans += Int(sqlite3_stmt_status(statement, SQLITE_STMTSTATUS_FULLSCAN_STEP, 0))
                    sqlite3_finalize(statement)
                }
                retired += count
                connection.statements.removeAll(keepingCapacity: true)
            }
            return (count, Int(bytes))
        }
    }
}

private func matches(_ db: Database, key: String, value: Int) throws -> Int {
    try db.mainContext.fetchCount(Item.self, where: #Predicate<Item> { $0.counts[key] == value })
}

@Test func dynamicKeysAndValuesSurviveCacheRelease() throws {
    let db = try PredicateTests.database()
    var pressure = Pressure()
    for i in 0..<32 {
        let key = ["x", "y", "missing"][i % 3]
        let value = i % 4
        let expected = PredicateTests.items.filter { $0.counts[key] == value }.count
        #expect(try matches(db, key: key, value: value) == expected)
        if i % 5 == 4 { _ = try pressure.sample(db.mainContext, trim: true) }
    }
}

/// Run alone with BENCHMARK=1 swift test -c release -Xswiftc -enable-testing --filter statementPressure
@Test(.enabled(if: ProcessInfo.processInfo.environment["BENCHMARK"] == "1"))
func statementPressure() throws {
    for keys in [1, 16, 256, 10_000] {
        for limit in [0, 128, 512] {
            let db = try PredicateTests.database()
            let context = db.mainContext
            var pressure = Pressure()
            var total = 0
            let start = DispatchTime.now().uptimeNanoseconds
            for i in 0..<10_000 {
                let n = i % keys
                let key = n == 0 ? "x" : "field\(n)"
                total += try matches(db, key: key, value: (i / keys) % 2 + 1)
                if i % 64 == 63 {
                    let count = context.drafts.connection.withLock { $0.statements.count }
                    if limit > 0 && count > limit { _ = try pressure.sample(context, trim: true) }
                }
            }
            let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            let (kept, bytes) = try pressure.sample(context, trim: false)
            let requests = db.indexes.withLock { $0.count }
            var expected = 0
            for i in stride(from: 0, to: 10_000, by: keys) {
                let target = (i / keys) % 2 + 1
                expected += PredicateTests.items.filter { $0.counts["x"] == target }.count
            }
            try #require(total == expected)
            _ = try pressure.sample(context, trim: true)
            print("CACHE \(keys) \(limit) \(kept) \(bytes) \(pressure.highWater) \(pressure.retired) \(pressure.scans) \(requests) \(ms)")
        }
    }
}

@Test func changingBoundValuesReusesIndexedShape() throws {
    let db = try PredicateTests.database()
    let context = db.mainContext
    var pressure = Pressure()
    var warm = 0
    for i in 0..<100 {
        let value = i % 7
        let count = try context.fetchCount(Item.self, where: #Predicate<Item> { $0.rank == value })
        #expect(count == PredicateTests.items.filter { $0.rank == value }.count)
        let (kept, _) = try pressure.sample(context, trim: false)
        if i == 3 { warm = kept }
        if i > 3 { #expect(kept == warm) }
    }
    #expect(db.indexes.withLock { $0.count } == 1)
}
