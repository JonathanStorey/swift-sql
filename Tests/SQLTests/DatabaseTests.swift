import Foundation
@testable import SQL
import Synchronization
import Testing

@Suite struct DatabaseTests {
    @Test func opensInMemory() throws {
        let database: Database = try Database()
        #expect(database.isOpen)
    }

    @Test func closes() throws {
        let database: Database = try Database()
        try database.close()
        #expect(!database.isOpen)
        // Closing again does nothing.
        try database.close()
        #expect(!database.isOpen)
    }

    @Test func keepsStatementsAndStillCloses() throws {
        let database: Database = try Database()
        let first: Database.Row = try Database.Row(SQLTests.person)
        try database.update(id: first.id, in: "Person") { $0 = first }
        var second: Database.Row = first
        second.failure = .localMergeConflict
        try database.update(id: second.id, in: "Person") { $0 = second }
        #expect(try database.row(id: first.id, in: "Person")?.failure == .localMergeConflict)
        // A missing table is not kept, so the table can be created later.
        #expect(try database.row(id: first.id, in: "Order") == nil)
        let kept: Int = database.connection.withLock { connection in connection.statements.count }
        #expect(kept == 2)
        // SQLite refuses to close with unfinalized statements; close finalizes them first.
        try database.close()
        #expect(!database.isOpen)
        #expect(throws: DatabaseError.self) { try database.row(id: first.id, in: "Person") }
    }

    @Test func updateReadsChangesAndWrites() throws {
        let database: Database = try Database()
        let row: Database.Row = try Database.Row(SQLTests.person)

        // No table yet: the body sees nil, and leaving a row creates the table and writes it.
        let wasMissing: Bool = try database.update(id: row.id, in: "Person") { (stored: inout Database.Row?) -> Bool in
            defer { stored = row }
            return stored == nil
        }
        #expect(wasMissing)
        #expect(try database.row(id: row.id, in: "Person")?.value == row.value)

        // Changing a field writes the change, and the body can hand back what it read.
        let before: Database.Failure? = try database.update(id: row.id, in: "Person") { (stored: inout Database.Row?) -> Database.Failure? in
            defer { stored?.failure = .uniqueValueTaken }
            return stored?.failure
        }
        #expect(before == nil)
        #expect(try database.row(id: row.id, in: "Person")?.failure == .uniqueValueTaken)

        // A tombstone keeps the row, with no value.
        try database.update(id: row.id, in: "Person") { (stored: inout Database.Row?) -> Void in stored?.value = nil }
        let tombstone: Database.Row = try #require(try database.row(id: row.id, in: "Person"))
        #expect(tombstone.value == nil)

        // Setting the row to nil deletes it. Deleting a missing row does nothing.
        try database.update(id: row.id, in: "Person") { (stored: inout Database.Row?) -> Void in stored = nil }
        #expect(try database.row(id: row.id, in: "Person") == nil)
        try database.update(id: row.id, in: "Person") { (stored: inout Database.Row?) -> Void in stored = nil }
        #expect(try database.row(id: row.id, in: "Person") == nil)
    }

    @Test func createsAFile() throws {
        let url: URL = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let database: Database = try Database(at: url)
        #expect(database.isOpen)
        try database.close()
        #expect(FileManager.default.fileExists(atPath: url.path(percentEncoded: false)))
    }

    @Test func pathWithSpaces() throws {
        let url: URL = FileManager.default.temporaryDirectory.appending(path: "My Store \(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let database: Database = try Database(at: url)
        try database.close()
        #expect(FileManager.default.fileExists(atPath: url.path(percentEncoded: false)))
    }

    @Test func missingFolderThrows() throws {
        let url: URL = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString)/Store.sqlite")
        let error: DatabaseError? = #expect(throws: DatabaseError.self) { try Database(at: url) }
        // SQLITE_CANTOPEN, possibly extended (its low byte is the primary code).
        #expect(error.map { (error: DatabaseError) -> Int32 in error.code & 0xFF } == 14)
    }

    @Test func closesFromManyTasks() async throws {
        let database: Database = try Database()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask { try database.close() }
            }
            try await group.waitForAll()
        }
        #expect(!database.isOpen)
    }
}
