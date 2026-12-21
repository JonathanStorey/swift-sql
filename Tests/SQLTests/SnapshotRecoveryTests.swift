import Foundation
import Synchronization
@testable import SQL
import Testing
import Versioning
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

@Suite struct SnapshotRecoveryTests {
    typealias Tally = SyncTests.Tally

    private func seed(_ db: Database) throws {
        let sync = SyncTests()
        for id in 1...3 {
            func version(_ count: Int) throws -> Data {
                try sync.encoded(Tally(id: id, title: "item", views: .init(rawValue: count)))
            }
            let row = Database.Row(id: .number(String(id)), schema: nil, modified: Date(),
                                   ours: try version(5), theirs: try version(4), base: try version(3))
            try db.insert(row, into: sync.table)
        }
    }

    enum Fault: CaseIterable, Sendable { case commit, abort, interrupt }

    @Test(arguments: Fault.allCases)
    func failedSnapshotCanRetry(fault: Fault) throws {
        let db = try Database()
        let context = Database.Context(db)
        let table = SyncTests().table
        let draft = Tally(id: 4, title: "Draft", views: .init(rawValue: 9))
        context.insert(draft)
        try seed(db)
        if fault == .commit {
            context.drafts.connection.withLock { c in
                _ = sqlite3_set_authorizer(c.handle, { _, action, arg, _, _, _ in
                    if action == SQLITE_TRANSACTION, let arg, String(cString: arg) == "COMMIT" { return SQLITE_DENY }
                    return SQLITE_OK
                }, nil)
            }
        } else {
            // Warm the overlay, then invalidate its container revision. Fail
            // only after the first replacement row has reached the temp table.
            #expect(try context.fetchCount(Tally.self) == 4)
            try db.insert(Database.Row(Note(id: "other", title: "Other")), into: "Note")
            let action = fault == .interrupt ? "interrupt_refresh()" : "RAISE(ABORT, 'interrupted refresh')"
            let sql = """
                CREATE TEMP TRIGGER stopRefresh BEFORE INSERT ON "\(table).settled"
                WHEN (SELECT count(*) FROM "\(table).settled") = 1
                BEGIN
                    SELECT \(action);
                    -- Give SQLite a loop boundary to observe the interrupt.
                    SELECT sum(length(ours)) FROM "\(table).settled";
                END
                """
            context.drafts.connection.withLock { c in
                if fault == .interrupt {
                    let registered = sqlite3_create_function_v2(c.handle, "interrupt_refresh", 0, SQLITE_UTF8, nil, { ctx, _, _ in
                        sqlite3_interrupt(sqlite3_context_db_handle(ctx))
                    }, nil, nil, nil)
                    #expect(registered == SQLITE_OK)
                }
                #expect(sqlite3_exec(c.handle, sql, nil, nil, nil) == SQLITE_OK)
            }
        }
        let failure = #expect(throws: DatabaseError.self) { try context.fetch(Tally.self) }
        if fault == .interrupt { #expect(failure?.code == SQLITE_INTERRUPT) }
        if fault == .commit { #expect(failure?.code == SQLITE_AUTH) }
        context.drafts.connection.withLock { c in
            sqlite3_set_authorizer(c.handle, nil, nil)
            #expect(sqlite3_get_autocommit(c.handle) != 0)
            #expect(c.checked[table] == nil)
            #expect(!c.settled.contains(table))
            #expect(sqlite3_exec(c.handle, "DROP TRIGGER IF EXISTS stopRefresh", nil, nil, nil) == SQLITE_OK)
        }
        let merged = #Predicate<Tally> { $0.views.rawValue == 6 }
        #expect(try context.fetchCount(Tally.self, where: merged) == 3)
        let values = try context.fetch(Tally.self, sortedBy: [SortDescriptor(\Tally.id)])
        #expect(values.map(\.id) == [1, 2, 3, 4])
        #expect(values.map(\.views.rawValue) == [6, 6, 6, 9])
        #expect(try context.fetch(Tally.self, id: 4) == draft)
        #expect(try SyncTests().stored(in: db)?.needsMerge == true)
        try context.save()
        #expect(try db.mainContext.fetch(Tally.self, id: 4) == draft)
    }
}
