#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import SQL
import Testing

struct DatabaseTests {
    @Test func opensInMemory() throws {
        _ = try Database()
    }

    @Test func createsFile() throws {
        try withDatabase { (_: Database, path: String) in
            #expect(FileManager.default.fileExists(atPath: path))
        }
    }

    @Test func missingDirectoryThrows() throws {
        let path: String = "/\(UUID())/missing.sqlite"
        let error: SQLError = try #require(throws: SQLError.self) { try Database(path: path) }
        #expect(error.code & 0xFF == SQLITE_CANTOPEN)
    }

    @Test func insertCreatesTableAndIndex() throws {
        try withDatabase { (database: Database, path: String) in
            try database.perform(.insert(user))

            #expect(try scalar("SELECT count(*) FROM User", in: path) == "1")
            let schema: String = try #require(try scalar("SELECT sql FROM sqlite_master WHERE name = 'User'", in: path))
            #expect(schema.contains(#""id" TEXT PRIMARY KEY NOT NULL"#))
            #expect(schema.contains(#""nickname" TEXT,"#))
            #expect(try scalar("SELECT count(*) FROM sqlite_master WHERE type = 'index' AND name = 'User_ssn'", in: path) == "1")
            // Dates are stored as seconds since 2001-01-01.
            #expect(try scalar("SELECT typeof(createdAt) FROM User", in: path) == "real")
            #expect(try scalar("SELECT createdAt FROM User", in: path) == "721692800.0")
        }
    }

    @Test func insertIntoNamedTable() throws {
        try withDatabase { (database: Database, path: String) in
            try database.perform(.insert(user, into: "People"))
            #expect(try scalar("SELECT firstName FROM People", in: path) == "Ada")
            #expect(try scalar("SELECT count(*) FROM sqlite_master WHERE name = 'User'", in: path) == "0")
        }
    }

    @Test func insertBatch() throws {
        try withDatabase { (database: Database, path: String) in
            var second: User = user
            second.id = UUID()
            try database.perform([.insert(user), .insert(second), .insert(allTypes)])
            #expect(try scalar("SELECT count(*) FROM User", in: path) == "2")
            #expect(try scalar("SELECT count(*) FROM AllTypes", in: path) == "1")
        }
    }

    @Test func storesNestedValuesAsJSON() throws {
        try withDatabase { (database: Database, path: String) in
            try database.perform(.insert(allTypes))

            #expect(try scalar("SELECT json_extract(address, '$.city') FROM AllTypes", in: path) == "Paris")
            #expect(try scalar("SELECT json(tags) FROM AllTypes", in: path) == #"["swift","sql"]"#)
            // Binary JSONB on SQLite 3.45+, minified text before that.
            let type: String = sqlite3_libversion_number() >= 3_045_000 ? "blob" : "text"
            #expect(try scalar("SELECT typeof(address) FROM AllTypes", in: path) == type)
            #expect(try scalar("SELECT typeof(previous) FROM AllTypes", in: path) == "null")
            #expect(try scalar("SELECT hex(avatar) FROM AllTypes", in: path) == "000102FF")
        }
    }

    @Test func columnBecomesJSONAfterNull() throws {
        try withDatabase { (database: Database, path: String) in
            // The first row has `previous == nil`, so its statement binds that column with a plain `?`. The second row
            // holds JSON there, which needs `jsonb(?)`: the statement must be rebuilt rather than reused.
            var second: AllTypes = allTypes
            second.id = UUID()
            second.previous = second.address
            try database.perform([.insert(allTypes), .insert(second)])

            #expect(try scalar("SELECT count(*) FROM AllTypes", in: path) == "2")
            #expect(try scalar("SELECT json_extract(previous, '$.city') FROM AllTypes WHERE previous IS NOT NULL", in: path) == "Paris")
            let type: String = sqlite3_libversion_number() >= 3_045_000 ? "blob" : "text"
            #expect(try scalar("SELECT typeof(previous) FROM AllTypes WHERE previous IS NOT NULL", in: path) == type)
        }
    }

    @Test func failedBatchRollsBackEverything() throws {
        try withDatabase { (database: Database, path: String) in
            // The second insert repeats the primary key, so the whole batch, table creation included, is undone.
            let error: SQLError = try #require(throws: SQLError.self) {
                try database.perform([.insert(user), .insert(user)])
            }
            #expect(error.code == 1555)  // SQLITE_CONSTRAINT_PRIMARYKEY
            #expect(try scalar("SELECT count(*) FROM sqlite_master WHERE name = 'User'", in: path) == "0")

            // The database forgot the rolled-back table, so the next insert creates it again.
            try database.perform(.insert(user))
            #expect(try scalar("SELECT count(*) FROM User", in: path) == "1")
        }
    }

    @Test func encodingMayUseTheDatabase() throws {
        // A value whose encode(to:) writes to the same database. Encoding runs before the lock is taken, so the inner
        // perform completes on its own instead of re-entering the lock.
        struct Reentrant: Encodable, Sendable {
            enum Key: CodingKey { case value }
            let database: Database

            func encode(to encoder: any Encoder) throws {
                try database.perform(.insert(user))
                var container: KeyedEncodingContainer<Key> = encoder.container(keyedBy: Key.self)
                try container.encode(1, forKey: .value)
            }
        }

        try withDatabase { (database: Database, path: String) in
            try database.perform(.insert(Reentrant(database: database), into: "Reentrant"))
            #expect(try scalar("SELECT count(*) FROM User", in: path) == "1")
            #expect(try scalar("SELECT value FROM Reentrant", in: path) == "1")
        }
    }

    @Test func concurrentWritersAllCommit() throws {
        try withDatabase { (database: Database, path: String) throws in
            DispatchQueue.concurrentPerform(iterations: 8) { (_: Int) in
                let operations: [Database.Operation] = (0..<100).map { (_: Int) -> Database.Operation in
                    var value: User = user
                    value.id = UUID()
                    return .insert(value)
                }
                do {
                    try database.perform(operations)
                } catch {
                    Issue.record(error)
                }
            }
            #expect(try scalar("SELECT count(*) FROM User", in: path) == "800")
        }
    }

    @Test func waitsForAnotherConnectionsWriteLock() throws {
        try withDatabase { (database: Database, path: String) in
            // A second connection takes the write lock and releases it 200 ms later.
            var handle: OpaquePointer? = nil
            #expect(sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
            nonisolated(unsafe) let other: OpaquePointer? = handle
            defer { sqlite3_close_v2(other) }
            #expect(sqlite3_exec(other, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
            let released: DispatchSemaphore = DispatchSemaphore(value: 0)
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(200)) {
                sqlite3_exec(other, "COMMIT", nil, nil, nil)
                released.signal()
            }

            // Without the busy timeout this would fail at once with SQLITE_BUSY.
            try database.perform(.insert(user))
            released.wait()
            #expect(try scalar("SELECT count(*) FROM User", in: path) == "1")
        }
    }

    /// Opens a `Database` in a fresh temporary directory, which is removed afterwards along with the WAL files.
    private func withDatabase(_ body: (Database, String) throws -> Void) throws {
        let directory: URL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path: String = directory.appendingPathComponent("test.sqlite").path
        try body(try Database(path: path), path)
    }

    /// The first column of the first row of `sql`, as text, read through a separate connection so the tests check
    /// what is actually in the file.
    private func scalar(_ sql: String, in path: String) throws -> String? {
        var connection: OpaquePointer? = nil
        defer { sqlite3_close_v2(connection) }
        var statement: OpaquePointer? = nil
        defer { sqlite3_finalize(statement) }

        guard sqlite3_open_v2(path, &connection, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK
        else {
            throw TestFailure(message: String(cString: sqlite3_errmsg(connection)))
        }
        guard sqlite3_step(statement) == SQLITE_ROW, let text: UnsafePointer<UInt8> = sqlite3_column_text(statement, 0) else {
            return nil
        }
        return String(cString: text)
    }
}

/// A failure inside the test's own SQLite reads, as opposed to an error from `Database`.
private struct TestFailure: Error {
    let message: String
}
