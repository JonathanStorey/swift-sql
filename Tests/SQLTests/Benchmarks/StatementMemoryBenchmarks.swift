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

/// SQLite's memory for kept statements, and the time, when a context runs 10,000 counts over dictionary keys that
/// change the SQL: 1, 16, 256 or 10,000 distinct shapes. The kept statements are bounded by `ListCache`, so memory
/// stays flat however many shapes an app runs.
///
///     BENCHMARK=1 swift test -c release -Xswiftc -enable-testing --filter StatementMemoryBenchmarks
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BENCHMARK"] != nil))
struct StatementMemoryBenchmarks {
    @Test func statementPressure() throws {
        for keys: Int in [1, 16, 256, 10_000] {
            let database: Database = try PredicateTests.database()
            let context: Database.Context = database.mainContext
            var total: Int = 0
            let clock: ContinuousClock = ContinuousClock()
            let elapsed: Duration = try clock.measure {
                for index: Int in 0..<10_000 {
                    let n: Int = index % keys
                    let key: String = n == 0 ? "x" : "field\(n)"
                    total += try matches(database, key: key, value: (index / keys) % 2 + 1)
                }
            }
            let (kept, bytes): (count: Int, bytes: Int) = try sample(context)
            var expected: Int = 0
            for index: Int in stride(from: 0, to: 10_000, by: keys) {
                let target: Int = (index / keys) % 2 + 1
                expected += PredicateTests.items.filter { (item: Item) -> Bool in item.counts["x"] == target }.count
            }
            try #require(total == expected)
            print("Statements for \(keys) shapes: \(kept) kept, \(bytes) bytes")
            // SQLite reports the same bytes for the same statements, so memory is held close.
            Benchmark.check("Statement memory, \(keys) query shapes", bytes: Double(bytes), tolerance: 0.1)
            Benchmark.check("Statement pressure, \(keys) query shapes, per count", nanoseconds: Benchmark.nanoseconds(elapsed) / 10_000)
        }
    }
}

private func sample(_ context: Database.Context) throws -> (count: Int, bytes: Int) {
    try context.drafts.connection.withLock { connection in
        var bytes: Int32 = 0
        var unused: Int32 = 0
        let code = sqlite3_db_status(connection.handle, SQLITE_DBSTATUS_STMT_USED, &bytes, &unused, 0)
        guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: connection.handle!) }
        return (connection.listCache.count, Int(bytes))
    }
}

private func matches(_ database: Database, key: String, value: Int) throws -> Int {
    try database.mainContext.fetchCount(Item.self, where: #Predicate<Item> { $0.counts[key] == value })
}
