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
        try database.insert(first, into: "Person")
        var second: Database.Row = first
        second.failure = .localMergeConflict
        try database.insert(second, into: "Person")
        #expect(try database.fetch(id: first.id, in: "Person")?.failure == .localMergeConflict)
        // A missing table is not kept, so the table can be created later.
        #expect(try database.fetch(id: first.id, in: "Order") == nil)
        let kept: Int = database.connection.withLock { connection in connection.statements.count }
        #expect(kept == 2)
        // SQLite refuses to close with unfinalized statements; close finalizes them first.
        try database.close()
        #expect(!database.isOpen)
        #expect(throws: DatabaseError.self) { try database.fetch(id: first.id, in: "Person") }
    }

    // MARK: Transactions

    @Test func transactionCommits() throws {
        let database: Database = try Database()
        let row: Database.Row = try Database.Row(SQLTests.person)
        let answer: Int = try database.transaction { (connection: inout Database.Connection) -> Int in
            try connection.insert(row, into: "Person")
            // The transaction sees its own write before it commits.
            #expect(try connection.fetch(id: row.id, in: "Person")?.value == row.value)
            return 42
        }
        #expect(answer == 42)
        #expect(try database.fetch(id: row.id, in: "Person")?.value == row.value)
    }

    @Test func transactionRollsBackWhenItThrows() throws {
        struct Abandon: Error {}
        let database: Database = try Database()
        let row: Database.Row = try Database.Row(SQLTests.person)
        #expect(throws: Abandon.self) {
            try database.transaction { (connection: inout Database.Connection) -> Void in
                try connection.insert(row, into: "Person")
                throw Abandon()
            }
        }
        // Even the table it created is gone.
        #expect(try database.fetch(id: row.id, in: "Person") == nil)
        // And the database carries on: the table is created again by the next write.
        try database.insert(row, into: "Person")
        #expect(try database.fetch(id: row.id, in: "Person")?.value == row.value)
    }

    @Test func transactionKeepsEarlierWritesWhenALaterOneRollsBack() throws {
        struct Abandon: Error {}
        let database: Database = try Database()
        let kept: Database.Row = try Database.Row(SQLTests.person)
        try database.insert(kept, into: "Person")
        var changed: Database.Row = kept
        changed.failure = .uniqueValueTaken
        #expect(throws: Abandon.self) {
            try database.transaction { (connection: inout Database.Connection) -> Void in
                try connection.insert(changed, into: "Person")
                throw Abandon()
            }
        }
        #expect(try database.fetch(id: kept.id, in: "Person")?.failure == nil)
    }

    @Test func removeReturnsTheRow() throws {
        let database: Database = try Database()
        var row: Database.Row = try Database.Row(SQLTests.person)
        row.failure = .serverMergeConflict
        row.tag = Data([7])
        try database.insert(row, into: "Person")
        let removed: Database.Row? = try database.transaction { (connection: inout Database.Connection) -> Database.Row? in
            try connection.remove(id: row.id, from: "Person")
        }
        #expect(removed?.value == row.value)
        #expect(removed?.failure == .serverMergeConflict)
        #expect(removed?.tag == Data([7]))
        #expect(try database.fetch(id: row.id, in: "Person") == nil)
    }

    @Test func removingNothingReturnsNil() throws {
        let database: Database = try Database()
        let row: Database.Row = try Database.Row(SQLTests.person)
        try database.transaction { (connection: inout Database.Connection) -> Void in
            // No table yet, then a table without the row.
            #expect(try connection.remove(id: row.id, from: "Person") == nil)
            var other: Database.Row = row
            other.id = .string("someone else")
            try connection.insert(other, into: "Person")
            #expect(try connection.remove(id: row.id, from: "Person") == nil)
            #expect(try connection.fetch(id: other.id, in: "Person") != nil)
        }
    }

    @Test func removingLeavesATombstoneAlone() throws {
        let database: Database = try Database()
        var tombstone: Database.Row = try Database.Row(SQLTests.person)
        tombstone.value = nil
        try database.insert(tombstone, into: "Person")
        let removed: Database.Row? = try database.transaction { (connection: inout Database.Connection) -> Database.Row? in
            try connection.remove(id: tombstone.id, from: "Person")
        }
        // A tombstone is a row, so removing it returns it.
        #expect(removed?.isDeleted == true)
        #expect(try database.fetch(id: tombstone.id, in: "Person") == nil)
    }

    @Test func removeRollsBackWithItsTransaction() throws {
        struct Abandon: Error {}
        let database: Database = try Database()
        let row: Database.Row = try Database.Row(SQLTests.person)
        try database.insert(row, into: "Person")
        #expect(throws: Abandon.self) {
            try database.transaction { (connection: inout Database.Connection) -> Void in
                _ = try connection.remove(id: row.id, from: "Person")
                throw Abandon()
            }
        }
        #expect(try database.fetch(id: row.id, in: "Person")?.value == row.value)
    }

    @Test func transactionOnAClosedDatabaseThrows() throws {
        let database: Database = try Database()
        try database.close()
        #expect(throws: DatabaseError.self) {
            try database.transaction { (connection: inout Database.Connection) -> Void in }
        }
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
