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
    @Test func reconciliationWritesOnlyWhenNeededAndPropagatesStorageErrors() throws {
        let database = try Database()
        let schema = try Database.schema(for: Note.self)
        let note = Note(id: "n1", title: "First")
        database.mainContext.insert(note)
        try database.mainContext.save()
        let key = Database.Row.ID.string(note.id)
        let stored = try #require(try database.fetch(id: key, in: schema.table))
        try database.transaction { connection in
            let sql = """
                CREATE TEMP TRIGGER reject_update BEFORE UPDATE ON "\(schema.table)"
                BEGIN SELECT RAISE(ABORT, 'reconciliation write rejected'); END
                """
            let result = sqlite3_exec(connection.handle, sql, nil, nil, nil)
            #expect(result == SQLITE_OK)
            // A settled row should never reach the trigger.
            try connection.reconcile(stored, over: stored, using: schema)
        }

        let error = #expect(throws: DatabaseError.self) {
            try database.transaction { connection in
                var candidate = stored
                candidate.schema = nil
                candidate.ours = try JSONBEncoder().encode(Note(id: "n1", title: "Changed"))
                try connection.reconcile(candidate, over: stored, using: schema)
            }
        }
        #expect(error?.message.contains("reconciliation write rejected") == true)
        #expect(try database.fetch(id: key, in: schema.table) == stored)
    }

    @Test func invalidStoredKeyFailsRegistrationAsADatabaseError() throws {
        let database = try Database()
        let row = try Database.Row(Note(id: "n1", title: "Stored"))
        let table = Database.tableName(for: Note.self)
        try database.insert(row, into: table)
        try database.transaction { connection in
            let sql = "UPDATE \"\(table)\" SET id = x'FF'"
            let result = sqlite3_exec(connection.handle, sql, nil, nil, nil)
            #expect(result == SQLITE_OK)
        }
        let error = #expect(throws: DatabaseError.self) { try database.register(Note.self) }
        #expect(error?.code == SQLITE_CORRUPT)
    }

    @Test func rowReadResolvesACopyAndRegistrationPersistsTheSameDecision() throws {
        let database = try Database()
        let sync = SyncTests()
        let schema = try Database.schema(for: SyncTests.Tally.self)
        var local = sync.original
        local.views.rawValue = 5
        var server = sync.original
        server.views.rawValue = 4
        let row = Database.Row(id: sync.key, schema: nil, modified: Date(timeIntervalSince1970: 1),
                               ours: try sync.encoded(local), theirs: try sync.encoded(server),
                               base: try sync.encoded(sync.original), tag: Data([2]))
        try database.insert(row, into: sync.table)
        let value = row.read(SyncTests.Tally.self, using: schema)
        #expect(value?.views.rawValue == 6)
        #expect(try sync.stored(in: database) == row)
        let resolved = row.resolved(using: schema)
        #expect(resolved.base == nil && resolved.schema == schema.id)
        try database.register(SyncTests.Tally.self)
        #expect(try sync.stored(in: database) == resolved)
    }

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
        changed.failure = .serverValidationFailed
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

    /// A file whose tables were made before uploads were kept in flight gains their column and index at open, and
    /// its rows read and upload as before. Tables the app keeps in the same file, with a `modified` column or
    /// without, are left alone.
    @Test func aTableFromBeforeUploadsGainsItsColumn() throws {
        let url: URL = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        var handle: OpaquePointer? = nil
        try #require(sqlite3_open(url.path(percentEncoded: false), &handle) == SQLITE_OK)
        let older: String = #"""
            CREATE TABLE "Note" (id ANY PRIMARY KEY NOT NULL, schema BLOB, modified INTEGER NOT NULL,
                failure TEXT, ours BLOB, theirs BLOB, base BLOB, tag BLOB) STRICT;
            CREATE INDEX "Note.ready" ON "Note" (modified) WHERE ours IS NOT NULL AND base IS NULL AND failure IS NULL;
            CREATE TABLE "Settings" (key TEXT PRIMARY KEY, value TEXT);
            CREATE TABLE "Log" (id INTEGER PRIMARY KEY, modified INTEGER, message TEXT);
            """#
        try #require(sqlite3_exec(handle, older, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(handle)

        let database: Database = try Database(at: url)
        database.mainContext.insert(Note(id: "n1", title: "Title"))
        try database.mainContext.save()
        let pending: Database.Row = try #require(try database.mainContext.fetchPending().first?.row)
        #expect(try database.fetch(id: .string("n1"), in: "Note")?.upload == pending.upload)
        func strings(_ sql: String) throws -> [String] {
            try database.connection.withLock { (connection: inout Database.Connection) throws -> [String] in
                let statement: OpaquePointer = try connection.statement(sql)
                defer { sqlite3_reset(statement) }
                var names: [String] = []
                while sqlite3_step(statement) == SQLITE_ROW { names.append(String(cString: sqlite3_column_text(statement, 0))) }
                return names
            }
        }
        #expect(try strings(#"SELECT name FROM sqlite_schema WHERE type = 'index' AND sql IS NOT NULL ORDER BY name"#) == ["Note.ready", "Note.sending"])
        #expect(try strings(#"SELECT name FROM pragma_table_info('Settings')"#) == ["key", "value"])
        #expect(try strings(#"SELECT name FROM pragma_table_info('Log')"#) == ["id", "modified", "message"])
        try database.close()
    }

    /// An upload keeps its key, tag and what it sent through the column that holds it, with or without a tag.
    @Test func anUploadReadsBackAsItWasWritten() {
        let sent: Data = Data([0x0C, 0x61])
        let uploads: [Database.Row.Upload] = [
            Database.Row.Upload(key: UUID(), tag: Data("7".utf8), creates: false, sent: sent),
            Database.Row.Upload(key: UUID(), tag: nil, creates: true, sent: Database.Row.tombstone),
            Database.Row.Upload(key: UUID(), tag: Data(), creates: true, sent: sent),
        ]
        for upload: Database.Row.Upload in uploads {
            #expect(Database.Row.Upload(upload.data) == upload)
        }
        #expect(uploads[0].expected == Data("7".utf8))
        #expect(uploads[2].expected == nil)
        #expect(Database.Row.Upload(Data(count: 20)) == nil)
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
        // And a save commits through it, which a context then reads.
        database.mainContext.insert(SQLTests.person)
        try database.mainContext.save()
        #expect(try database.mainContext.fetch(Person.self, id: SQLTests.person.id)?.age == SQLTests.person.age)
    }

    struct UnsignedRecord: Codable, Identifiable {
        let id: UInt64
        var value: Int
    }

    @Test func unsignedKeysSurviveSaveReopenEditAndDelete() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let boundary = UInt64(Int64.max)
        let ids: [UInt64] = [0, boundary, boundary + 1, boundary + 2, .max - 1, .max]
        let original = try Database(at: url)
        for id in ids.reversed() { original.mainContext.insert(UnsignedRecord(id: id, value: 1)) }
        #expect(try original.mainContext.fetchCount(UnsignedRecord.self) == ids.count)
        try original.mainContext.save()
        try original.close()

        let reopened = try Database(at: url)
        let context = reopened.mainContext
        let listed = try context.fetch(UnsignedRecord.self, sortedBy: [SortDescriptor(\.value)])
        #expect(listed.map(\.id) == ids)
        let pending = try context.fetchPending()
        #expect(pending.count == ids.count)
        for item in pending {
            let record = try item.row.decode(UnsignedRecord.self)
            #expect(item.row.id == .number(String(record.id)))
        }
        context.insert(UnsignedRecord(id: .max, value: 2))
        context.delete(UnsignedRecord.self, id: .max - 1)
        try context.save()
        #expect(try context.fetch(UnsignedRecord.self, id: .max)?.value == 2)
        #expect(try context.fetch(UnsignedRecord.self, id: .max - 1) == nil)
        #expect(try context.fetchCount(UnsignedRecord.self) == ids.count - 1)
        try reopened.close()
    }

    @Test func zeroBytesSeparateTextKeysAndZones() throws {
        let context = Database.Context(try Database())
        let keys = ["é", "é\0", "é\0雪", "é\0雪\0b"]
        for (index, key) in keys.enumerated() {
            context.insert(Note(id: key, title: key))
            context.insert(token: Data([UInt8(index)]), zone: key)
        }
        try context.save()
        for (index, key) in keys.enumerated() {
            #expect(try context.fetch(Note.self, id: key)?.title == key)
            #expect(try context.fetchToken(zone: key) == Data([UInt8(index)]))
        }
        context.delete(Note.self, id: "é\0")
        context.insert(token: nil, zone: "é\0")
        try context.save()
        #expect(try context.fetch(Note.self, id: "é\0") == nil)
        #expect(try context.fetchToken(zone: "é\0") == nil)
        #expect(try context.fetch(Note.self, id: "é")?.title == "é")
        #expect(try context.fetchToken(zone: "é") == Data([0]))
    }

    /// A UUID id, as `uuidString` spells it, is keyed by its 16 bytes and read back as the same string. Any other
    /// spelling stays text, and a composite id never shares a UUID key's length.
    @Test func uuidKeysAreSixteenBytes() throws {
        let database: Database = try Database()
        let person: Person = SQLTests.person
        database.mainContext.insert(person)
        try database.mainContext.save()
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
        #expect(try database.mainContext.fetch(Person.self, id: person.id) == person)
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
        let newer: ContextTests.NewerPerson = ContextTests.NewerPerson(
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
}

// MARK: Key regressions (SQL-001, SQL-002)

extension DatabaseTests {
    struct LargeKey: Identifiable, Codable {
        var id: UInt64
    }

    /// SQL-002: a text key keeps an embedded zero, so it never collides with its prefix.
    @Test func embeddedZeroDoesNotChangeID() throws {
        let context: Database.Context = Database.Context(try Database())
        let full: Note = Note(id: "a\0b", title: "full")
        context.insert(full)
        try context.save()
        #expect(try context.fetch(Note.self, id: full.id) == full)
        #expect(try context.fetch(Note.self, id: "a") == nil)
    }

    /// SQL-001: UInt64 keys above Int64.max stay distinct instead of rounding through REAL.
    @Test func adjacentUnsignedIDsRemainDistinct() throws {
        let context: Database.Context = Database.Context(try Database())
        context.insert(LargeKey(id: UInt64.max - 1))
        context.insert(LargeKey(id: UInt64.max))
        try context.save()
        #expect(try context.fetchCount(LargeKey.self) == 2)
        #expect(try context.fetch(LargeKey.self, id: UInt64.max - 1)?.id == UInt64.max - 1)
    }
}
