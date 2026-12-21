import Foundation
@testable import SQL
import Synchronization
import Testing
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// Compare SQLite pages in fresh contexts. The hypothetical local-only table
/// cannot receive downloads, so exclude it from production until justified.
@Test(.enabled(if: ProcessInfo.processInfo.environment["BENCHMARK"] == "1"))
func draftStorage() throws {
    let db = try Database()
    for body in [32, 1024] {
        for count in [0, 1, 50, 5000] {
            for narrow in [false, true] {
                let context = Database.Context(db)
                // Create the production schema, then clear the seed as rollback does.
                if !narrow && count > 0 {
                    context.insert(Note(id: "seed", title: "Seed"))
                    context.rollback()
                }
                try context.drafts.connection.withLock { connection in
                    func execute(_ sql: String) throws {
                        let code = sqlite3_exec(connection.handle, sql, nil, nil, nil)
                        guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: connection.handle!) }
                    }
                    func scalar(_ sql: String) throws -> Int {
                        let statement = try connection.statement(sql)
                        defer { sqlite3_reset(statement) }
                        let code = sqlite3_step(statement)
                        guard code == SQLITE_ROW else { throw DatabaseError(code: code, handle: connection.handle!) }
                        return Int(sqlite3_column_int64(statement, 0))
                    }
                    if count > 0 {
                        if narrow {
                            try execute("""
                                CREATE TABLE main.Note (
                                    id ANY PRIMARY KEY NOT NULL, schema BLOB, modified INTEGER NOT NULL,
                                    failure TEXT, ours BLOB, base BLOB
                                ) STRICT
                                """)
                        }
                        try execute("""
                            WITH RECURSIVE seq(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM seq WHERE i<\(count))
                            INSERT INTO main.Note(id,schema,modified,ours,base)
                            SELECT printf('n%05d',i), zeroblob(16), 1700000000000,
                                jsonb_object('id',printf('n%05d',i),'title','new','body',printf('%0\(body)d',i),'likes',0),
                                jsonb_object('id',printf('n%05d',i),'title','old','body',printf('%0\(body)d',i),'likes',0)
                            FROM seq
                            """)
                        let valid = try scalar("""
                            SELECT count(*) FROM main.Note WHERE ours->>'$.id'=id AND base->>'$.id'=id
                              AND ours->>'$.title'='new' AND base->>'$.title'='old'
                            """)
                        try #require(valid == count)
                    }
                    let bytes = try scalar("PRAGMA main.page_size") * scalar("PRAGMA main.page_count")
                    print("DRAFT \(body) \(count) \(narrow) \(bytes)")
                }
            }
        }
    }
}
