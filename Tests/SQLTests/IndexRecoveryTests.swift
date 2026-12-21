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
    func fetchRetriesFailedIndexWork(_ fault: Fault) throws {
        let db = try PredicateTests.database()
        let context = db.mainContext
        let predicate = #Predicate<Item> { $0.rank == 1 }
        let expected = PredicateTests.items.filter { $0.rank == 1 }.count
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
        db.connection.withLock { c in
            _ = sqlite3_set_authorizer(c.handle, nil, nil)
            _ = sqlite3_commit_hook(c.handle, nil, nil)
            #expect(sqlite3_get_autocommit(c.handle) != 0)
        }
        #expect(try names() == original)
        #expect(try context.fetchCount(Item.self, where: predicate) == expected)
        let recovered = try names()
        #expect(recovered.count == (full ? Database.indexesPerTable : 1))
        #expect(recovered.contains { $0.contains("rank") })
    }
}
