#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import SQL
import Testing

/// Temporary: splits the insert path into stages to see where the time goes.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["BENCHMARK"] != nil))
struct BenchmarksProbe {
    let count: Int = 50_000

    @Test func stages() throws {
        let values: [any Encodable & Sendable] = (0..<count).map { (_: Int) -> any Encodable & Sendable in
            var value: User = user
            value.id = UUID()
            return value
        }
        let encoder: RowEncoder = RowEncoder()
        var rows: [Row] = []
        var sink: Int = 0

        stage("encode") { rows = values.map { try! encoder.encode($0) } }
        stage("type name") { for value in values { sink &+= String(describing: type(of: value)).utf8.count } }

        var sqls: [String] = []
        stage("sql build (replacing)") {
            sqls = rows.map { (row: Row) -> String in
                let names: String = row.columns.map { "\"\($0.name.replacing("\"", with: "\"\""))\"" }.joined(separator: ", ")
                let placeholders: String = row.values.map { (value: Row.Value) -> String in
                    guard case .json = value else { return "?" }
                    return "jsonb(?)"
                }.joined(separator: ", ")
                return "INSERT INTO \"\("User".replacing("\"", with: "\"\""))\" (\(names)) VALUES (\(placeholders))"
            }
        }
        stage("sql build (plain)") {
            sqls = rows.map { (row: Row) -> String in
                let names: String = row.columns.map { "\"\($0.name)\"" }.joined(separator: ", ")
                let placeholders: String = row.values.map { (value: Row.Value) -> String in
                    guard case .json = value else { return "?" }
                    return "jsonb(?)"
                }.joined(separator: ", ")
                return "INSERT INTO \"User\" (\(names)) VALUES (\(placeholders))"
            }
        }
        var cache: [String: Int] = [sqls[0]: 1]
        stage("dictionary lookup") { for sql in sqls { sink &+= cache[sql] ?? 0 } }
        cache[""] = 0

        let schema: String = #"CREATE TABLE "User" ("id" TEXT PRIMARY KEY NOT NULL, "ssn" TEXT NOT NULL, "firstName" TEXT NOT NULL, "lastName" TEXT NOT NULL, "nickname" TEXT, "age" INTEGER NOT NULL, "isActive" INTEGER NOT NULL, "createdAt" REAL NOT NULL)"#
        stage("sqlite: full schema + ssn index") { raw(rows, schema: schema, index: true) }
        stage("sqlite: full schema, no ssn index") { raw(rows, schema: schema, index: false) }
        stage("sqlite: no primary key, no index") {
            raw(rows, schema: schema.replacingOccurrences(of: " PRIMARY KEY", with: ""), index: false)
        }
        stage("sqlite: WITHOUT ROWID + index") { raw(rows, schema: schema + " WITHOUT ROWID", index: true) }
        stage("sqlite: id as BLOB(16) + index") { raw(rows, schema: schema, index: true, blobID: true) }
        #expect(sink > 0)
    }

    /// Bind and step only: one prepared statement, one transaction, in memory.
    private func raw(_ rows: [Row], schema: String, index: Bool, blobID: Bool = false) {
        var db: OpaquePointer? = nil
        sqlite3_open_v2(":memory:", &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil)
        defer { sqlite3_close_v2(db) }
        sqlite3_exec(db, schema, nil, nil, nil)
        if index { sqlite3_exec(db, #"CREATE INDEX "User_ssn" ON "User" ("ssn")"#, nil, nil, nil) }
        var statement: OpaquePointer? = nil
        let sql: String = #"INSERT INTO "User" ("id", "ssn", "firstName", "lastName", "nickname", "age", "isActive", "createdAt") VALUES (?, ?, ?, ?, ?, ?, ?, ?)"#
        sqlite3_prepare_v3(db, sql, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &statement, nil)
        defer { sqlite3_finalize(statement) }
        let transient: sqlite3_destructor_type = unsafeBitCast(OpaquePointer(bitPattern: -1), to: sqlite3_destructor_type.self)
        sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil)
        for row: Row in rows {
            for (offset, value) in row.values.enumerated() {
                let position: Int32 = Int32(offset + 1)
                switch value {
                case .null: sqlite3_bind_null(statement, position)
                case .integer(let v): sqlite3_bind_int64(statement, position, v)
                case .real(let v): sqlite3_bind_double(statement, position, v)
                case .text(let v), .json(let v):
                    if blobID && offset == 0 {
                        let uuid = UUID(uuidString: v)!.uuid
                        withUnsafeBytes(of: uuid) { sqlite3_bind_blob(statement, position, $0.baseAddress, 16, transient) }
                    } else {
                        sqlite3_bind_text(statement, position, v, -1, transient)
                    }
                case .blob(let v): v.withUnsafeBytes { sqlite3_bind_blob(statement, position, $0.baseAddress, Int32($0.count), transient) }
                case .date(let d): sqlite3_bind_double(statement, position, d.timeIntervalSinceReferenceDate)
                }
            }
            let code: Int32 = sqlite3_step(statement)
            precondition(code == SQLITE_DONE, String(cString: sqlite3_errmsg(db)))
            sqlite3_reset(statement)
        }
        sqlite3_exec(db, "COMMIT", nil, nil, nil)
    }

    private func stage(_ name: String, _ work: () -> Void) {
        var best: Duration? = nil
        for _ in 0..<5 {
            let duration: Duration = ContinuousClock().measure(work)
            best = min(best ?? duration, duration)
        }
        print("Probe \(name): \(Int((best! / count) / .nanoseconds(1))) ns/row")
    }
}
