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

@Suite struct IndexLatencyTests {
    enum Shape: CaseIterable, Sendable { case page, count }

    @Test(arguments: Shape.allCases)
    func indexTimingPreservesResults(_ shape: Shape) throws {
        for delayed in [false, true] {
            try measure(1_000, shape, delayed)
        }
    }

    /// Run alone with BENCHMARK=1 swift test -c release -Xswiftc -enable-testing --filter indexBuildLatency
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BENCHMARK"] == "1"))
    func indexBuildLatency() throws {
        for size in [1_000, 10_000, 100_000] {
            for shape in Shape.allCases {
                for run in 0..<4 {
                    for delayed in [run.isMultiple(of: 2), !run.isMultiple(of: 2)] {
                        try measure(size, shape, delayed)
                    }
                }
            }
        }
    }

    private func measure(_ size: Int, _ shape: Shape, _ delayed: Bool) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try Database(at: folder.appendingPathComponent("notes.sqlite"))
        let context = db.mainContext
        context.insert(Note(id: "seed", title: "seed"))
        try context.save()
        try db.connection.withLock { connection in
            let sql = """
                WITH RECURSIVE seq(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM seq WHERE i<\(size))
                INSERT INTO Note(id,schema,modified,theirs,tag)
                SELECT printf('n%06d',i), (SELECT schema FROM Note WHERE id='seed'), i,
                  jsonb_object('id',printf('n%06d',i),'title',printf('%06d',\(size)-i),
                    'body',printf('%0256d',i),'likes',i%100), x'01'
                FROM seq;
                DELETE FROM Note WHERE id='seed';
                PRAGMA wal_checkpoint(TRUNCATE);
                """
            let code = sqlite3_exec(connection.handle, sql, nil, nil, nil)
            guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: connection.handle!) }
        }

        let sort = SortDescriptor(\Note.title)
        let predicate = #Predicate<Note> { $0.likes.rawValue == 0 }
        let expected = (0..<50).map { String(format: "n%06d", size - $0) }
        let document = Database.Connection.document
        let columns: [String]
        switch shape {
        case .count: columns = try PredicateSQL(predicate, on: document).equalities
        case .page:
            let term = try #require(sort.sql(on: document))
            columns = [term.hasSuffix(" ASC") ? String(term.dropLast(4)) : term, "id"]
        }
        try #require(!columns.isEmpty)
        func built() throws -> Bool {
            try db.connection.withLock { connection in
                let stmt = try connection.statement("SELECT name FROM sqlite_schema WHERE type='index' AND name LIKE 'Note(%'")
                defer { sqlite3_reset(stmt) }
                if sqlite3_step(stmt) != SQLITE_ROW { return false }
                let name = String(cString: sqlite3_column_text(stmt, 0))
                return name == "Note(" + columns.joined(separator: ", ") + ")"
            }
        }
        func elapsed(_ start: UInt64) -> Double {
            Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        }
        func fetch() throws -> Double {
            let start = DispatchTime.now().uptimeNanoseconds
            switch shape {
            case .page:
                let result = try context.fetch(Note.self, sortedBy: [sort], limit: 50)
                let ms = elapsed(start)
                try #require(result.map(\.id) == expected)
                return ms
            case .count:
                let result = try context.fetchCount(Note.self, where: predicate)
                let ms = elapsed(start)
                try #require(result == size / 100)
                return ms
            }
        }
        let first = try fetch()
        try #require(try !built())
        // Forget only the first request. The second fetch now performs a warm
        // scan and records the request again. Replay it after returning results.
        if delayed { db.indexes.withLock { $0 = Database.IndexRequests() } }
        let second = try fetch()
        try #require(try built() == !delayed)
        var build = 0.0
        if delayed {
            let start = DispatchTime.now().uptimeNanoseconds
            db.index(columns, on: "Note")
            build = elapsed(start)
            try #require(try built())
        }
        var warm = [Double]()
        for _ in 0..<5 { warm.append(try fetch()) }
        if size > 1_000 || ProcessInfo.processInfo.environment["BENCHMARK"] == "1" {
            print("INDEX \(size) \(shape) \(delayed) \(first) \(second) \(build) \(warm.sorted()[2])")
        }
    }
}
