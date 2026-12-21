import Foundation
import Synchronization
@testable import SQL
import Testing
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

@Suite struct IndexRecoveryTests {
    enum Fault: CaseIterable, Sendable { case inspect, create, replace, drop, commit }

    @Test(arguments: Fault.allCases)
    func commitRetriesFailedIndexWork(_ fault: Fault) throws {
        let db = try PredicateTests.database()
        let context = db.mainContext
        let predicate = #Predicate<Item> { $0.rank == 3 }
        let expected = PredicateTests.items.filter { $0.rank == 3 }.count
        try #require(expected == 1)
        let full = fault == .replace || fault == .drop || fault == .commit
        func names() throws -> [String] {
            try db.connection.withLock { c in
                let stmt = try c.statement("SELECT name FROM sqlite_schema WHERE type='index' AND name LIKE 'Item(%' ORDER BY name")
                defer { sqlite3_reset(stmt) }
                var result: [String] = []
                while sqlite3_step(stmt) == SQLITE_ROW {
                    result.append(String(cString: sqlite3_column_text(stmt, 0)))
                }
                return result
            }
        }
        if full {
            db.connection.withLock { c in
                for i in 0..<Database.indexesPerTable {
                    let sql = #"CREATE INDEX "Item(old\#(i))" ON Item(id)"#
                    #expect(sqlite3_exec(c.handle, sql, nil, nil, nil) == SQLITE_OK)
                }
            }
        }
        let original = try names()
        #expect(try context.fetchCount(Item.self, where: predicate) == expected)
        db.connection.withLock { c in
            switch fault {
            case .inspect:
                _ = sqlite3_set_authorizer(c.handle, { _, action, _, _, _, _ in
                    action == SQLITE_READ ? SQLITE_DENY : SQLITE_OK
                }, nil)
            case .create, .replace:
                _ = sqlite3_set_authorizer(c.handle, { _, action, _, _, _, _ in
                    action == SQLITE_CREATE_INDEX ? SQLITE_DENY : SQLITE_OK
                }, nil)
            case .drop:
                _ = sqlite3_set_authorizer(c.handle, { _, action, _, _, _, _ in
                    action == SQLITE_DROP_INDEX ? SQLITE_DENY : SQLITE_OK
                }, nil)
            case .commit:
                _ = sqlite3_commit_hook(c.handle, { _ in 1 }, nil)
            }
        }
        #expect(try context.fetchCount(Item.self, where: predicate) == expected)
        // A commit builds what the second fetch asked for, here under the fault.
        db.connection.withLock { (c: inout Database.Connection) -> Void in db.buildWantedIndexes(&c) }
        db.connection.withLock { c in
            _ = sqlite3_set_authorizer(c.handle, nil, nil)
            _ = sqlite3_commit_hook(c.handle, nil, nil)
            #expect(sqlite3_get_autocommit(c.handle) != 0)
        }
        #expect(try names() == original)
        // The failed index is still wanted, and the next commit builds it.
        try db.commit()
        let recovered = try names()
        #expect(recovered.count == (full ? Database.indexesPerTable : 1))
        #expect(recovered.contains { $0.contains("rank") })
    }
}

extension IndexRecoveryTests {
    @Test(arguments: [false, true])
    func externalWriterDelaysNeitherAFetchNorACommit(replacing: Bool) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("store.sqlite")
        let db = try Database(at: file)
        let context = db.mainContext
        for item in PredicateTests.items { context.insert(item) }
        try context.save()
        let peer = try Database(at: file)
        if replacing {
            db.connection.withLock { c in
                for i in 0..<Database.indexesPerTable {
                    let sql = #"CREATE INDEX "Item(old\#(i))" ON Item(id)"#
                    #expect(sqlite3_exec(c.handle, sql, nil, nil, nil) == SQLITE_OK)
                }
            }
        }
        func scalar(_ sql: String) throws -> Int {
            try db.connection.withLock { c in
                let statement = try c.statement(sql)
                defer { sqlite3_reset(statement) }
                try #require(sqlite3_step(statement) == SQLITE_ROW)
                return Int(sqlite3_column_int(statement, 0))
            }
        }
        let indexCount = "SELECT count(*) FROM sqlite_schema WHERE type='index' AND name LIKE 'Item(%rank%'"
        let timeout = try scalar("PRAGMA busy_timeout")
        try #require(timeout == 5_000)
        let predicate = #Predicate<Item> { $0.rank == 3 }
        let expected = PredicateTests.items.filter { $0.rank == 3 }.map(\.id).sorted()
        try #require(expected == [1])
        #expect(try context.fetchCount(Item.self, where: predicate) == expected.count)
        // The second request wants the index, and the commit after it attempts DDL. Hold another process's writer
        // meanwhile, so a busy wait would consume the entire save timeout.
        try peer.transaction { writer in
            try #require(sqlite3_exec(writer.handle, "DELETE FROM Item", nil, nil, nil) == SQLITE_OK)
            let start = ContinuousClock.now
            let ids = try context.fetch(Item.self, where: predicate).map(\.id).sorted()
            try db.commit()
            let elapsed = start.duration(to: .now)
            #expect(elapsed < .seconds(2))
            #expect(ids == expected)
            #expect(try scalar(indexCount) == 0)
            #expect(try scalar("PRAGMA busy_timeout") == timeout)
        }
        #expect(try context.fetchCount(Item.self, where: predicate) == 0)
        // Still wanted: the next commit, with the other writer gone, builds it.
        try db.commit()
        #expect(try scalar(indexCount) == 1)
        #expect(try scalar("PRAGMA busy_timeout") == timeout)
    }
}
