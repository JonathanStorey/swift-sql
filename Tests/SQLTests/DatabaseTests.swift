#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
@testable import SQL
import Synchronization
import Testing
import Versioning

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
        // The upsert and the select, and the transaction's BEGIN and COMMIT around each insert.
        #expect(kept == 4)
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

    // MARK: Reading a table

    @Test func fetchInATableReadsEveryRow() throws {
        struct Numbered: Codable, Identifiable { var id: Int }
        struct Keyed: Codable, Identifiable { var id: [String: Int] }
        let database: Database = try Database()
        var tombstone: Database.Row = try Database.Row(synced: SQLTests.person, tag: Data([7]))
        tombstone.ours = Database.Row.tombstone
        let numbered: Database.Row = try Database.Row(Numbered(id: 42))
        let keyed: Database.Row = try Database.Row(Keyed(id: ["a": 1]))
        let rows: [Database.Row] = try database.transaction { (connection: inout Database.Connection) -> [Database.Row] in
            // No table yet means no rows.
            #expect(try connection.fetch(in: "Person").isEmpty)
            try connection.insert(tombstone, into: "Person")
            try connection.insert(numbered, into: "Person")
            try connection.insert(keyed, into: "Person")
            return try connection.fetch(in: "Person")
        }
        // Each id reads back as the JSON it was written from, and tombstones are included.
        let byID: [Database.Row.ID: Database.Row] = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        #expect(byID.count == 3)
        #expect(byID[tombstone.id]?.isDeleted == true)
        #expect(byID[tombstone.id]?.tag == Data([7]))
        #expect(byID[numbered.id]?.value == numbered.value)
        #expect(byID[keyed.id]?.value == keyed.value)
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

    // MARK: Reading a value

    /// A type whose table holds rows that do not decode as it.
    struct Titled: Codable, Identifiable {
        var id: UUID
        var title: String
    }

    /// `Person` as a newer version of the app has it, with a field this one does not know.
    struct NewerPerson: Codable, Identifiable {
        var id: UUID
        var firstName: String
        var lastName: String
        var age: Int
        var isActive: Bool
        var createdAt: Date
        var color: String
    }

    @Test func fetchesAModelAndStampsItsSchema() throws {
        let database: Database = try Database()
        let person: Person = SQLTests.person
        // As a sync download writes it: no schema yet.
        let row: Database.Row = try Database.Row(person)
        try database.insert(row, into: "Person")
        let fetched: Person? = try database.connection.withLock { connection in try connection.read(Person.self, id: person.id) }
        #expect(fetched == person)
        // The type reads every key, so the app's schema describes it.
        let stored: Database.Row? = try database.fetch(id: row.id, in: "Person")
        let schema: UUID = try Database.schema(for: Person.self).id
        #expect(stored?.schema == schema)
        #expect(stored?.value == row.value)
        #expect(stored?.failure == nil)
    }

    @Test func fetchesNilForAMissingTableRowOrTombstone() throws {
        let database: Database = try Database()
        let person: Person = SQLTests.person
        // No table yet.
        #expect(try database.connection.withLock { connection in try connection.read(Person.self, id: person.id) } == nil)
        // A table without that row.
        try database.insert(try Database.Row(person), into: "Person")
        #expect(try database.connection.withLock { connection in try connection.read(Person.self, id: UUID()) } == nil)
        // A tombstone, which is not a failure and is left as it is.
        var tombstone: Database.Row = try Database.Row(person)
        tombstone.ours = Database.Row.tombstone
        try database.insert(tombstone, into: "Person")
        #expect(try database.connection.withLock { connection in try connection.read(Person.self, id: person.id) } == nil)
        let stored: Database.Row? = try database.fetch(id: tombstone.id, in: "Person")
        #expect(stored?.failure == nil)
        #expect(stored?.schema == nil)
    }

    @Test func leavesTheSchemaOfARowWithFieldsTheAppLacks() throws {
        let database: Database = try Database()
        let person: Person = SQLTests.person
        let newer: NewerPerson = NewerPerson(
            id: person.id, firstName: person.firstName, lastName: person.lastName, age: person.age,
            isActive: person.isActive, createdAt: person.createdAt, color: "red"
        )
        let row: Database.Row = try Database.Row(newer)
        try database.insert(row, into: "Person")
        let fetched: Person? = try database.connection.withLock { connection in try connection.read(Person.self, id: person.id) }
        #expect(fetched == person)
        // The app would drop the color, so its schema is not stamped and saving carries the color forward.
        let stored: Database.Row? = try database.fetch(id: row.id, in: "Person")
        #expect(stored?.schema == nil)
        #expect(stored?.failure == nil)
    }

    @Test func stampsARowThatDoesNotDecodeAndClearsItOnceItDoes() throws {
        let database: Database = try Database()
        let person: Person = SQLTests.person
        let table: String = Database.tableName(for: Titled.self)
        let row: Database.Row = try Database.Row(person)
        try database.insert(row, into: table)
        let before: Database.Row? = try database.fetch(id: row.id, in: table)
        #expect(try database.connection.withLock { connection in try connection.read(Titled.self, id: person.id) } == nil)
        let stamped: Database.Row? = try database.fetch(id: row.id, in: table)
        #expect(stamped?.failure == .schemaMismatch)
        // Only the failure changes: the schema, the value, and its time are kept.
        #expect(stamped?.schema == nil)
        #expect(stamped?.value == row.value)
        #expect(stamped?.modified == before?.modified)
        // A second fetch still reads nil and leaves the stamp as it is.
        #expect(try database.connection.withLock { connection in try connection.read(Titled.self, id: person.id) } == nil)
        #expect(try database.fetch(id: row.id, in: table)?.failure == .schemaMismatch)

        // A value that decodes, as after an app update, clears the stamp.
        var fixed: Database.Row = try Database.Row(Titled(id: person.id, title: "Title"))
        fixed.failure = .schemaMismatch
        try database.insert(fixed, into: table)
        #expect(try database.connection.withLock { connection in try connection.read(Titled.self, id: person.id) }?.title == "Title")
        let cleared: Database.Row? = try database.fetch(id: row.id, in: table)
        #expect(cleared?.failure == nil)
        let schema: UUID = try Database.schema(for: Titled.self).id
        #expect(cleared?.schema == schema)
    }

    // MARK: Writing a value

    @Test func insertsAModel() throws {
        let database: Database = try Database()
        let person: Person = SQLTests.person
        try database.transaction { (connection: inout Database.Connection) in try connection.write(person) }
        let stored: Database.Row = try #require(try database.fetch(id: try JSONRepresentation(person.id), in: "Person"))
        let schema: UUID = try Database.schema(for: Person.self).id
        #expect(stored.schema == schema)
        #expect(try stored.decode(Person.self) == person)
        #expect(stored.tag == nil && stored.theirs == nil)
    }

    @Test func insertingKeepsFieldsTheAppLacksAndTheSyncState() throws {
        let database: Database = try Database()
        let person: Person = SQLTests.person
        let newer: NewerPerson = NewerPerson(
            id: person.id, firstName: person.firstName, lastName: person.lastName, age: person.age,
            isActive: person.isActive, createdAt: person.createdAt, color: "red"
        )
        // As a sync download writes it: the server's value, its tag, and no schema.
        let downloaded: Database.Row = try Database.Row(synced: newer, tag: Data([1]))
        try database.insert(downloaded, into: "Person")

        var edited: Person = person
        edited.firstName = "Augusta"
        try database.transaction { (connection: inout Database.Connection) in try connection.write(edited) }

        let stored: Database.Row = try #require(try database.fetch(id: downloaded.id, in: "Person"))
        let saved: NewerPerson = try stored.decode(NewerPerson.self)
        #expect(saved.firstName == "Augusta")
        #expect(saved.color == "red")
        // The carried color is not described by the app's schema, so the row keeps its own.
        #expect(stored.schema == nil)
        // Still tied to the server's version, and now an edit to upload.
        #expect(stored.tag == Data([1]))
        #expect(stored.theirs == downloaded.value)
        #expect(stored.needsUpload)
    }

    @Test func insertingAnEqualValueWritesNothing() throws {
        let database: Database = try Database()
        let person: Person = SQLTests.person
        try database.transaction { (connection: inout Database.Connection) in try connection.write(person) }
        let before: Database.Row? = try database.fetch(id: try JSONRepresentation(person.id), in: "Person")
        try database.transaction { (connection: inout Database.Connection) in try connection.write(person) }
        let after: Database.Row? = try database.fetch(id: try JSONRepresentation(person.id), in: "Person")
        #expect(after == before)
    }

    @Test func insertingRestoresATombstoneAndClearsAFailure() throws {
        let database: Database = try Database()
        let person: Person = SQLTests.person
        var tombstone: Database.Row = try Database.Row(person)
        tombstone.ours = Database.Row.tombstone
        tombstone.failure = .deletedOnServer
        try database.insert(tombstone, into: "Person")
        try database.transaction { (connection: inout Database.Connection) in try connection.write(person) }
        let stored: Database.Row = try #require(try database.fetch(id: tombstone.id, in: "Person"))
        #expect(try stored.decode(Person.self) == person)
        #expect(stored.failure == nil)
    }

    @Test func deletingLeavesATombstoneThatKeepsTheSyncState() throws {
        let database: Database = try Database()
        let person: Person = SQLTests.person
        // In sync with the server.
        let synced: Database.Row = try Database.Row(synced: person, tag: Data([1]))
        try database.insert(synced, into: "Person")
        try database.transaction { (connection: inout Database.Connection) in try connection.erase(Person.self, id: person.id) }
        let stored: Database.Row = try #require(try database.fetch(id: synced.id, in: "Person"))
        #expect(stored.isDeleted)
        #expect(stored.tag == Data([1]))
        #expect(stored.theirs == synced.value)
        #expect(stored.needsUpload)
        #expect(try database.connection.withLock { connection in try connection.read(Person.self, id: person.id) } == nil)
        // Deleting again writes nothing.
        try database.transaction { (connection: inout Database.Connection) in try connection.erase(Person.self, id: person.id) }
        #expect(try database.fetch(id: synced.id, in: "Person") == stored)
    }

    @Test func deletingNothingWritesNothing() throws {
        let database: Database = try Database()
        try database.transaction { (connection: inout Database.Connection) in try connection.erase(Person.self, id: UUID()) }
        let rows: [Database.Row] = try database.connection.withLock { connection in try connection.fetch(in: "Person") }
        #expect(rows.isEmpty)
    }

    @Test func deletingAModelThatNeverSyncedRemovesIt() throws {
        let database: Database = try Database()
        let person: Person = SQLTests.person
        try database.transaction { (connection: inout Database.Connection) in try connection.write(person) }
        try database.transaction { (connection: inout Database.Connection) in try connection.erase(Person.self, id: person.id) }
        #expect(try database.fetch(id: try JSONRepresentation(person.id), in: "Person") == nil)
    }

    // MARK: Gaps

    @Test func fetchingARowAlreadyValidatedWritesNothing() throws {
        let database: Database = try Database()
        // An integer id, read back from the ANY column as the same number.
        let order: Order = SQLTests.order
        try database.transaction { (connection: inout Database.Connection) in try connection.write(order) }
        let key: Database.Row.ID = try JSONRepresentation(order.id)
        var before: Database.Row = try #require(try database.fetch(id: key, in: "Order"))
        // Another failure is kept, and the value still reads.
        before.failure = .serverValidationFailed
        try database.insert(before, into: "Order")
        let fetched: Order? = try database.connection.withLock { connection in try connection.read(Order.self, id: order.id) }
        #expect(fetched == order)
        #expect(try database.fetch(id: key, in: "Order") == before)
    }

    @Test func aRowStampedWithTheAppsSchemaThatDoesNotDecodeIsStamped() throws {
        let database: Database = try Database()
        let person: Person = SQLTests.person
        let schema: UUID = try Database.schema(for: Titled.self).id
        let table: String = Database.tableName(for: Titled.self)
        var row: Database.Row = try Database.Row(person)
        row.schema = schema
        try database.insert(row, into: table)
        #expect(try database.connection.withLock { connection in try connection.read(Titled.self, id: person.id) } == nil)
        let stored: Database.Row? = try database.fetch(id: row.id, in: table)
        #expect(stored?.failure == .schemaMismatch)
        #expect(stored?.schema == schema)
    }

    @Test func insertingOverALocalEditKeepsTheServersVersion() throws {
        let database: Database = try Database()
        let person: Person = SQLTests.person
        let server: Database.Row = try Database.Row(synced: person, tag: Data([1]))
        // Edited here since it synced: ours over the server's version.
        var first: Person = person
        first.age = 37
        var edited: Database.Row = server
        edited.ours = try JSONBEncoder().encode(first)
        try database.insert(edited, into: "Person")

        var second: Person = first
        second.age = 38
        try database.transaction { (connection: inout Database.Connection) in try connection.write(second) }
        let stored: Database.Row = try #require(try database.fetch(id: server.id, in: "Person"))
        #expect(try stored.decode(Person.self) == second)
        #expect(stored.theirs == server.value)
        #expect(stored.tag == server.tag)
    }

    @Test func insertingBackTheServersVersionIsInSync() throws {
        let database: Database = try Database()
        let person: Person = SQLTests.person
        let server: Database.Row = try Database.Row(synced: person, tag: Data([1]))
        var edited: Person = person
        edited.age = 37
        var local: Database.Row = server
        local.ours = try JSONBEncoder().encode(edited)
        try database.insert(local, into: "Person")
        // Undoing the edit leaves nothing to upload.
        try database.transaction { (connection: inout Database.Connection) in try connection.write(person) }
        let stored: Database.Row = try #require(try database.fetch(id: server.id, in: "Person"))
        #expect(stored.ours == nil)
        #expect(!stored.needsUpload)
    }

    @Test func insertingAgainBeforeSyncingKeepsNoServerVersion() throws {
        let database: Database = try Database()
        let person: Person = SQLTests.person
        try database.transaction { (connection: inout Database.Connection) in try connection.write(person) }
        var edited: Person = person
        edited.age = 37
        try database.transaction { (connection: inout Database.Connection) in try connection.write(edited) }
        let stored: Database.Row = try #require(try database.fetch(id: try JSONRepresentation(person.id), in: "Person"))
        #expect(stored.theirs == nil && stored.tag == nil)
        #expect(try stored.decode(Person.self) == edited)
    }

    @Test func deletingALocalEditKeepsTheServersVersion() throws {
        let database: Database = try Database()
        let person: Person = SQLTests.person
        let server: Database.Row = try Database.Row(synced: person, tag: Data([1]))
        var edited: Person = person
        edited.age = 37
        var local: Database.Row = server
        local.ours = try JSONBEncoder().encode(edited)
        try database.insert(local, into: "Person")
        try database.transaction { (connection: inout Database.Connection) in try connection.erase(Person.self, id: person.id) }
        let stored: Database.Row = try #require(try database.fetch(id: server.id, in: "Person"))
        #expect(stored.isDeleted)
        #expect(stored.theirs == server.value)
        #expect(stored.tag == server.tag)
    }

    @Test func aTransactionThatThrowsUndoesTypedWrites() throws {
        struct Abandon: Error {}
        let database: Database = try Database()
        let person: Person = SQLTests.person
        #expect(throws: Abandon.self) {
            try database.transaction { (connection: inout Database.Connection) in
                try connection.write(person)
                throw Abandon()
            }
        }
        #expect(try database.connection.withLock { connection in try connection.read(Person.self, id: person.id) } == nil)
    }

    // MARK: Fast paths

    @Test func aFileUsesWriteAheadLogging() throws {
        let url: URL = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).sqlite")
        defer {
            for suffix: String in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(at: URL(filePath: url.path(percentEncoded: false) + suffix))
            }
        }
        let database: Database = try Database(at: url)
        let mode: String? = database.connection.withLock { (connection: inout Database.Connection) -> String? in
            var statement: OpaquePointer? = nil
            guard sqlite3_prepare_v2(connection.handle, "PRAGMA journal_mode", -1, &statement, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW, let text: UnsafePointer<UInt8> = sqlite3_column_text(statement, 0) else { return nil }
            return String(cString: text)
        }
        #expect(mode == "wal")
        // And a transaction commits through it.
        try database.transaction { (connection: inout Database.Connection) in try connection.write(SQLTests.person) }
        #expect(try database.transaction { (connection: inout Database.Connection) throws -> Int? in
            try connection.read(Person.self, id: SQLTests.person.id)?.age
        } == SQLTests.person.age)
    }

    /// A UUID id, as `uuidString` spells it, is keyed by its 16 bytes and read back as the same string. Any other
    /// spelling stays text, and a composite id never shares a UUID key's length.
    @Test func uuidKeysAreSixteenBytes() throws {
        let database: Database = try Database()
        let person: Person = SQLTests.person
        try database.transaction { (connection: inout Database.Connection) in try connection.write(person) }
        let lowercase: Database.Row.ID = .string(UUID().uuidString.lowercased())
        // {"a":"12345678"}: a 5-byte header, 2 bytes of key, 9 of value, 16 in all as the encoder writes it.
        let composite: Database.Row.ID = .object([(key: "a", value: .string("12345678"))])
        #expect(try JSONBEncoder().encode(composite).count == 16)
        for id: Database.Row.ID in [lowercase, composite] {
            try database.insert(Database.Row(id: id, schema: nil, modified: Date(), ours: try JSONBEncoder().encode(person)), into: "Person")
        }

        let keys: [(type: String, length: Int)] = database.connection.withLock { (connection: inout Database.Connection) -> [(type: String, length: Int)] in
            var statement: OpaquePointer? = nil
            sqlite3_prepare_v2(connection.handle, #"SELECT typeof(id), length(id) FROM "Person" ORDER BY typeof(id), length(id)"#, -1, &statement, nil)
            defer { sqlite3_finalize(statement) }
            var keys: [(type: String, length: Int)] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                keys.append((type: String(cString: sqlite3_column_text(statement, 0)), length: Int(sqlite3_column_int(statement, 1))))
            }
            return keys
        }
        #expect(keys.map(\.type) == ["blob", "blob", "text"])
        #expect(keys.map(\.length) == [16, 20, 36])

        let ids: [Database.Row.ID] = try database.transaction { (connection: inout Database.Connection) throws -> [Database.Row.ID] in
            try connection.fetch(in: "Person").map(\.id)
        }
        #expect(ids.count == 3)
        for id: Database.Row.ID in [.string(person.id.uuidString), lowercase, composite] {
            #expect(ids.contains(id))
            #expect(try database.fetch(id: id, in: "Person")?.id == id)
        }
        #expect(try database.transaction { (connection: inout Database.Connection) throws -> Person? in
            try connection.read(Person.self, id: person.id)
        } == person)
    }

    /// The one-pass transcoder writes exactly the bytes of the tree route, and throws wherever it throws.
    @Test func parsingWritesTheTreesBytes() throws {
        let encoder: JSONEncoder = JSONEncoder()
        var documents: [String] = try [
            encoder.encode(SQLTests.person), encoder.encode(SQLTests.order), encoder.encode(SQLTests.everything),
            encoder.encode(SQLTests.profile),
        ].map { (data: Data) -> String in String(decoding: data, as: UTF8.self) }
        documents += [
            // Scalars on their own, and empty containers.
            #"null"#, #"true"#, #"false"#, #"0"#, #"-0"#, #"42"#, #"-7"#, #""text""#, #""""#, #"[]"#, #"{}"#, #"[[],{}]"#,
            // Whitespace everywhere it may be.
            " \t\n\r{ \"a\" : [ 1 , 2 ] , \"b\" : { } } \n",
            // Integers at and past the edges of Int64 and UInt64.
            #"[9223372036854775807,-9223372036854775808,18446744073709551615,18446744073709551616]"#,
            // Fractions as Double spells them, and spelled any other way.
            #"[0.1,-2.5,1e-05,1.0,2.50,1e2,1E2,0.30000000000000004,3.1415926535897932384626433832795028841,1e400]"#,
            // Escapes, including ones that leave characters JSON must escape, and non-ASCII text.
            #"{"quote":"say \"hi\"","slash":"a\/b","lines":"one\ntwo\ttab","unicode":"caf\u00e9 \ud83d\ude00","raw":"café 😀","control":"\u0001"}"#,
            // Keys: long, escaped, non-ASCII.
            #"{"a_key_longer_than_fifteen_bytes":1,"esc\"aped":2,"clé":3}"#,
            // Long text, past a one-byte header.
            "[\"" + String(repeating: "x", count: 300) + "\"]",
            // Nesting at the limit.
            String(repeating: "[", count: 512) + String(repeating: "]", count: 512),
        ]
        // Equal bytes, or both throw, as a number past what `JSONDecoder` reads may.
        for index: Int in documents.indices {
            let document: String = documents[index]
            let expected: Data? = try? JSONBEncoder().encode(try JSONRepresentation(parsing: document))
            // The samples, encoded by `JSONEncoder`, always read.
            if index < 4 { #expect(expected != nil) }
            #expect((try? JSONBEncoder().encode(parsing: document)) == expected, "\(document.prefix(80))")
        }
        // Not JSON, or JSON the tree refuses: both routes throw.
        let invalid: [String] = [
            "", " ", "[", "]", "{", #"{"a"}"#, #"{"a":}"#, #"{"a":1,}"#, "[1,]", "[1 2]", "01", "1.", ".5", "-", "+1", "1e",
            "tru", "nul", "falsey", #""open"#, #""bad \x escape""#, #""\ud800""#, #""\u12""#, "\"tab\there\"",
            #"{"a":1,"a":2}"#, #"{"é":1,"é":2}"#, "[1] 2", String(repeating: "[", count: 513) + String(repeating: "]", count: 513),
        ]
        for document: String in invalid {
            #expect(throws: (any Error).self, "\(document.prefix(80))") { try JSONRepresentation(parsing: document) }
            #expect(throws: (any Error).self, "\(document.prefix(80))") { try JSONBEncoder().encode(parsing: document) }
        }
    }

    @Test func fastKeysMatchTheEncodersKeys() throws {
        struct Composite: Codable { var a: Int; var b: String }
        for uuid: UUID in [SQLTests.person.id, UUID(), UUID(), UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)),
                           UUID(uuid: (255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255))] {
            #expect(try Database.Row.ID(id: uuid) == .string(uuid.uuidString))
            #expect(try Database.Row.ID(id: uuid) == JSONRepresentation(uuid))
        }
        for integer: Int in [0, 42, -7, .max, .min] {
            #expect(try Database.Row.ID(id: integer) == JSONRepresentation(integer))
        }
        for string: String in ["", "a", "quote \" and \\", "日本"] {
            #expect(try Database.Row.ID(id: string) == JSONRepresentation(string))
        }
        let composite: Composite = Composite(a: 1, b: "x")
        #expect(try Database.Row.ID(id: composite) == JSONRepresentation(composite))
    }

    @Test func checkingTellsWhetherEveryKeyWasRead() throws {
        let decoder: JSONBDecoder = JSONBDecoder()
        let person: Person = SQLTests.person
        // The app's own bytes: every key read, nil optionals left out.
        let exact: (value: Person, readsEveryKey: Bool) = try decoder.decode(Person.self, checking: JSONBEncoder().encode(person))
        #expect(exact.value == person && exact.readsEveryKey)
        // A field the type lacks.
        let newer: NewerPerson = NewerPerson(
            id: person.id, firstName: person.firstName, lastName: person.lastName, age: person.age,
            isActive: person.isActive, createdAt: person.createdAt, color: "red"
        )
        let extra: (value: Person, readsEveryKey: Bool) = try decoder.decode(Person.self, checking: JSONBEncoder().encode(newer))
        #expect(extra.value.firstName == person.firstName && !extra.readsEveryKey)
        // Nested objects and dictionaries count too.
        let order: Order = SQLTests.order
        #expect(try decoder.decode(Order.self, checking: JSONBEncoder().encode(order)).readsEveryKey)
        var tree: JSONRepresentation = try JSONRepresentation(order)
        if case .object(var fields) = tree, let index: Int = fields.firstIndex(where: { $0.key == "shipping" }),
           case .object(var address) = fields[index].value {
            address.append((key: "floor", value: .number("3")))
            fields[index].value = .object(address)
            tree = .object(fields)
        }
        #expect(try !decoder.decode(Order.self, checking: JSONBEncoder().encode(tree)).readsEveryKey)
        #expect(try decoder.decode(Profile.self, checking: JSONBEncoder().encode(SQLTests.profile)).readsEveryKey)
    }

    @Test func aRowWithAnExtraFieldIsStillReadAndNeverStamped() throws {
        let database: Database = try Database()
        let person: Person = SQLTests.person
        let newer: NewerPerson = NewerPerson(
            id: person.id, firstName: person.firstName, lastName: person.lastName, age: person.age,
            isActive: person.isActive, createdAt: person.createdAt, color: "red"
        )
        try database.insert(try Database.Row(newer), into: "Person")
        for _ in 0..<2 {
            let fetched: Person? = try database.connection.withLock { connection in try connection.read(Person.self, id: person.id) }
            #expect(fetched?.firstName == person.firstName)
            #expect(try database.fetch(id: JSONRepresentation(person.id), in: "Person")?.schema == nil)
        }
    }
}
