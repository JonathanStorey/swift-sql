#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Synchronization
@testable import SQL
import Testing
import Versioning

/// Encoding and decoding speed against `JSONEncoder` and `JSONDecoder`. Run with `BENCHMARK=1 swift test -c release -Xswiftc -enable-testing --filter Benchmarks` (testing is enabled because some suites use `@testable import`).
///
/// Three ways to get a value into SQLite as JSON, and the same three back out:
/// - `JSONBEncoder`: JSONB, ready to bind as a BLOB.
/// - `JSONEncoder`: JSON text only, which SQLite parses whenever a `json_*` function reads it.
/// - `JSONEncoder` then SQLite's `jsonb()`: the text route to JSONB.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BENCHMARK"] != nil))
struct Benchmarks {
    @Test func person() throws {
        try compare(SQLTests.person, named: "Person", iterations: 100_000)
    }

    @Test func order() throws {
        try compare(SQLTests.order, named: "Order", iterations: 30_000)
    }

    @Test func everything() throws {
        try compare(SQLTests.everything, named: "Everything", iterations: 30_000)
    }

    @Test func profile() throws {
        try compare(SQLTests.profile, named: "Profile", iterations: 30_000)
    }

    // MARK: Inserting through a connection

    @Test func insertPerson() throws {
        try insert(named: "Person", iterations: 30_000) { (index: Int) -> Person in
            var person: Person = SQLTests.person
            person.id = UUID()
            return person
        }
    }

    @Test func insertOrder() throws {
        try insert(named: "Order", iterations: 10_000) { (index: Int) -> Order in
            var order: Order = SQLTests.order
            order.id = index
            return order
        }
    }

    @Test func insertProfile() throws {
        try insert(named: "Profile", iterations: 10_000) { (index: Int) -> Profile in
            var profile: Profile = SQLTests.profile
            profile.id = UUID()
            return profile
        }
    }

    // MARK: Writing a batch in one transaction

    /// Times typed inserts per row, best of ten runs of 1,000 rows each in one `transaction(_:)`, as a save or a
    /// server batch writes them, on a table that grows as a running app's does:
    /// - new models, with nothing stored;
    /// - an edit of each, which reads the stored row, merges, and replaces it.
    @Test func batchPerson() throws {
        let database: Database = try Database()
        let clock: ContinuousClock = ContinuousClock()
        let count: Int = 1_000
        var batchNew: Duration = .seconds(3_600)
        var batchEdits: Duration = .seconds(3_600)
        for _ in 0..<10 {
            var people: [Person] = (0..<count).map { (_: Int) -> Person in
                var person: Person = SQLTests.person
                person.id = UUID()
                return person
            }
            batchNew = min(batchNew, try clock.measure {
                try database.transaction { (connection: inout Database.Connection) -> Void in
                    for person: Person in people { try connection.insert(person) }
                }
            })
            for index: Int in people.indices { people[index].age += 1 }
            batchEdits = min(batchEdits, try clock.measure {
                try database.transaction { (connection: inout Database.Connection) -> Void in
                    for person: Person in people { try connection.insert(person) }
                }
            })
        }
        /// Nanoseconds per row.
        func perRow(_ duration: Duration) -> Int {
            let components: (seconds: Int64, attoseconds: Int64) = duration.components
            return Int(((Double(components.seconds) * 1e9 + Double(components.attoseconds) / 1e9) / Double(count)).rounded())
        }
        print("""
            Batch Person, per row of \(count) in one transaction
              New models           \(perRow(batchNew)) ns
              Edits                \(perRow(batchEdits)) ns
            """)
    }

    // MARK: Reading a batch in one transaction

    /// Times reading 1,000 validated Person rows by id in one `transaction(_:)`, per row, and the parts of a read:
    /// - the typed `fetch(_:id:)`, which decodes straight from SQLite's buffer for the column;
    /// - the full path it replaces: `fetch(id:in:)` builds a `Row`, copying every column, then its value decodes;
    /// - decoding the same JSONB from `Data`, with no database at all;
    /// - looking up the type's schema entry in `Database.schemas`;
    /// - building the statement's SQL and finding it among the kept statements.
    @Test func fetchPerson() throws {
        let database: Database = try Database()
        let count: Int = 1_000
        let people: [Person] = (0..<count).map { (_: Int) -> Person in
            var person: Person = SQLTests.person
            person.id = UUID()
            return person
        }
        try database.transaction { (connection: inout Database.Connection) -> Void in
            for person: Person in people { try connection.insert(person) }
        }
        let values: [Data] = try people.map { (person: Person) throws -> Data in try JSONBEncoder().encode(person) }
        let ids: [UUID] = people.map(\.id)
        let table: String = Database.tableName(for: Person.self)
        var sink: Int = 0

        let typed: Double = try nanoseconds(20) {
            sink &+= try database.transaction { (connection: inout Database.Connection) throws -> Int in
                var ages: Int = 0
                for id: UUID in ids { ages &+= try connection.fetch(Person.self, id: id)?.age ?? 0 }
                return ages
            }
        } / Double(count)
        let full: Double = try nanoseconds(20) {
            sink &+= try database.transaction { (connection: inout Database.Connection) throws -> Int in
                var ages: Int = 0
                for id: UUID in ids {
                    let key: Database.Row.ID = try Database.Row.ID(id: id)
                    guard let value: Data = try connection.fetch(id: key, in: table)?.value else { continue }
                    ages &+= try JSONBDecoder().decode(Person.self, from: value).age
                }
                return ages
            }
        } / Double(count)
        let decode: Double = try nanoseconds(20) {
            for value: Data in values { sink &+= try JSONBDecoder().decode(Person.self, from: value).age }
        } / Double(count)
        let schema: Double = try nanoseconds(100_000) {
            sink &+= try Database.schemas[type: Person.self].table.utf8.count
        }
        let statement: Double = try database.connection.withLock { (connection: inout Database.Connection) throws -> Double in
            try nanoseconds(100_000) {
                let sql: String = #"SELECT schema, modified, failure, ours, theirs, base, tag FROM "\#(table)" WHERE id = ?1"#
                if connection.statements[sql] != nil { sink &+= 1 }
            }
        }

        // The same rows in a table keyed by id alone, WITHOUT ROWID: one B-tree to search instead of the id's index
        // and then the table. Inserting is timed too, since a clustered table moves whole rows when pages split.
        let clustered: Database = try Database()
        let created: Int32 = clustered.connection.withLock { (connection: inout Database.Connection) -> Int32 in
            sqlite3_exec(connection.handle, #"""
                CREATE TABLE "\#(table)" (
                    id ANY PRIMARY KEY NOT NULL, schema BLOB, modified INTEGER NOT NULL,
                    failure TEXT, ours BLOB, theirs BLOB, base BLOB, tag BLOB
                ) STRICT, WITHOUT ROWID;
                CREATE INDEX "\#(table).pending" ON "\#(table)" (modified) WHERE ours IS NOT NULL;
                """#, nil, nil, nil)
        }
        #expect(created == SQLITE_OK)
        try clustered.transaction { (connection: inout Database.Connection) -> Void in
            for person: Person in people { try connection.insert(person) }
        }
        let clusteredFetch: Double = try nanoseconds(20) {
            sink &+= try clustered.transaction { (connection: inout Database.Connection) throws -> Int in
                var ages: Int = 0
                for id: UUID in ids { ages &+= try connection.fetch(Person.self, id: id)?.age ?? 0 }
                return ages
            }
        } / Double(count)
        // New ids each run, 1,000 in one transaction, into tables that grow by 5,000 rows.
        var inserts: [Double] = []
        for target: Database in [database, clustered] {
            inserts.append(try nanoseconds(1) {
                let batch: [Person] = (0..<count).map { (_: Int) -> Person in
                    var person: Person = SQLTests.person
                    person.id = UUID()
                    return person
                }
                try target.transaction { (connection: inout Database.Connection) -> Void in
                    for person: Person in batch { try connection.insert(person) }
                }
            } / Double(count))
        }

        print("""
            Fetch Person, per row of \(count) in one transaction
              Typed fetch            \(Int(typed.rounded())) ns
              Row, then decode       \(Int(full.rounded())) ns
              Decode from Data       \(Int(decode.rounded())) ns
              Schema lookup          \(Int(schema.rounded())) ns
              Statement lookup       \(Int(statement.rounded())) ns
              WITHOUT ROWID fetch    \(Int(clusteredFetch.rounded())) ns
              Insert new, rowid      \(Int(inserts[0].rounded())) ns (includes making each model)
              Insert new, no rowid   \(Int(inserts[1].rounded())) ns (includes making each model)
            """)
        #expect(sink > 0)
    }

    // MARK: Overheads

    /// Times what every operation pays around its own work:
    /// - an empty `transaction(_:)`, its BEGIN IMMEDIATE and COMMIT;
    /// - turning a model's id into the row's key, `JSONRepresentation(id)`, for the common id types.
    @Test func overheads() throws {
        let iterations: Int = 100_000
        let database: Database = try Database()
        let uuid: UUID = SQLTests.person.id
        var sink: Int = 0

        let transaction: Double = try nanoseconds(iterations) {
            try database.transaction { (_: inout Database.Connection) -> Void in }
        }
        let uuidKey: Double = try nanoseconds(iterations) {
            if case .string(let text) = try JSONRepresentation(uuid) { sink &+= text.utf8.count }
        }
        let intKey: Double = try nanoseconds(iterations) {
            if case .number(let text) = try JSONRepresentation(1_042) { sink &+= text.utf8.count }
        }
        let stringKey: Double = try nanoseconds(iterations) {
            if case .string(let text) = try JSONRepresentation("record-1042") { sink &+= text.utf8.count }
        }
        let uuidFast: Double = try nanoseconds(iterations) {
            if case .string(let text) = try Database.Row.ID(id: uuid) { sink &+= text.utf8.count }
        }
        let intFast: Double = try nanoseconds(iterations) {
            if case .number(let text) = try Database.Row.ID(id: 1_042) { sink &+= text.utf8.count }
        }
        let stringFast: Double = try nanoseconds(iterations) {
            if case .string(let text) = try Database.Row.ID(id: "record-1042") { sink &+= text.utf8.count }
        }

        print("""
            Overheads
              Empty transaction      \(Int(transaction.rounded())) ns
              Key from a UUID id     \(Int(uuidKey.rounded())) ns, fast \(Int(uuidFast.rounded())) ns
              Key from an Int id     \(Int(intKey.rounded())) ns, fast \(Int(intFast.rounded())) ns
              Key from a String id   \(Int(stringKey.rounded())) ns, fast \(Int(stringFast.rounded())) ns
            """)
        #expect(sink > 0)
    }

    // MARK: A database in a file

    /// Times Person in a database file rather than memory, where each commit may wait on the disk, under SQLite's
    /// defaults (a rollback journal, `synchronous=FULL`) and under WAL with `synchronous=NORMAL`:
    /// - inserting a new id in its own transaction;
    /// - inserting new ids, 1,000 in one transaction, per row;
    /// - fetching a validated row in its own transaction.
    @Test func filePerson() throws {
        let iterations: Int = 2_000
        let modes: [(name: String, pragmas: String)] = [
            (name: "Rollback journal, FULL", pragmas: "PRAGMA journal_mode=DELETE; PRAGMA synchronous=FULL"),
            (name: "WAL, NORMAL", pragmas: "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL"),
        ]
        for mode in modes {
            let url: URL = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).sqlite")
            defer {
                for suffix: String in ["", "-wal", "-shm", "-journal"] {
                    try? FileManager.default.removeItem(at: URL(filePath: url.path(percentEncoded: false) + suffix))
                }
            }
            let database: Database = try Database(at: url)
            let set: Int32 = database.connection.withLock { (connection: inout Database.Connection) -> Int32 in
                sqlite3_exec(connection.handle, mode.pragmas, nil, nil, nil)
            }
            #expect(set == SQLITE_OK)
            let person: Person = SQLTests.person
            try database.transaction { (connection: inout Database.Connection) in try connection.insert(person) }
            let make: () -> Person = {
                var person: Person = SQLTests.person
                person.id = UUID()
                return person
            }
            var sink: Int = 0

            let insertOne: Double = try nanoseconds(iterations) {
                let value: Person = make()
                try database.transaction { (connection: inout Database.Connection) in try connection.insert(value) }
            }
            // Five batches, one for each timed run, so every row is new.
            let batches: [[Person]] = (0..<5).map { (_: Int) -> [Person] in (0..<1_000).map { (_: Int) -> Person in make() } }
            var run: Int = 0
            let insertBatch: Double = try nanoseconds(1) {
                let values: [Person] = batches[run]
                run += 1
                try database.transaction { (connection: inout Database.Connection) in
                    for value: Person in values { try connection.insert(value) }
                }
            } / 1_000
            let fetch: Double = try nanoseconds(iterations) {
                sink &+= try database.transaction { (connection: inout Database.Connection) throws -> Int in
                    try connection.fetch(Person.self, id: person.id)?.age ?? 0
                }
            }

            print("""
                File Person, \(mode.name)
                  Insert, own transaction    \(Int(insertOne.rounded())) ns
                  Insert, 1,000 per batch    \(Int(insertBatch.rounded())) ns per row
                  Fetch, own transaction     \(Int(fetch.rounded())) ns
                """)
            #expect(sink > 0)
        }
    }

    // MARK: Reading and writing through a transaction

    /// Times the public `Connection` operations on `Person`, each in its own `transaction(_:)` as an app calls them:
    /// - fetching a row already validated, the fast path;
    /// - fetching a row with a field the app lacks, which decodes, encodes again, and compares every time;
    /// - inserting a changed value, which reads, merges, and writes;
    /// - inserting an unchanged value, which reads and compares, and writes nothing;
    /// - deleting a synced row and inserting it back, as one pair.
    @Test func connectionPerson() throws {
        let iterations: Int = 30_000
        let database: Database = try Database()
        let person: Person = SQLTests.person
        try database.transaction { (connection: inout Database.Connection) in try connection.insert(person) }
        let newer: DatabaseTests.NewerPerson = DatabaseTests.NewerPerson(
            id: UUID(), firstName: person.firstName, lastName: person.lastName, age: person.age,
            isActive: person.isActive, createdAt: person.createdAt, color: "red"
        )
        try database.insert(try Database.Row(newer), into: "Person")
        var older: Person = person
        older.age -= 1
        var synced: Person = person
        synced.id = UUID()
        let syncedRow: Database.Row = try Database.Row(synced: synced, tag: Data([1]))
        try database.insert(syncedRow, into: "Person")
        var sink: Int = 0
        var next: Int = 0

        let fetchValid: Double = try nanoseconds(iterations) {
            sink &+= try database.transaction { (connection: inout Database.Connection) throws -> Int in
                try connection.fetch(Person.self, id: person.id)?.age ?? 0
            }
        }
        let fetchForeign: Double = try nanoseconds(iterations) {
            sink &+= try database.transaction { (connection: inout Database.Connection) throws -> Int in
                try connection.fetch(Person.self, id: newer.id)?.age ?? 0
            }
        }
        let insertChanged: Double = try nanoseconds(iterations) {
            let value: Person = next.isMultiple(of: 2) ? older : person
            next += 1
            try database.transaction { (connection: inout Database.Connection) in try connection.insert(value) }
        }
        let insertUnchanged: Double = try nanoseconds(iterations) {
            try database.transaction { (connection: inout Database.Connection) in try connection.insert(person) }
        }
        let deleteAndRestore: Double = try nanoseconds(iterations) {
            try database.transaction { (connection: inout Database.Connection) in try connection.delete(Person.self, id: synced.id) }
            try database.transaction { (connection: inout Database.Connection) in try connection.insert(synced) }
        }

        print("""
            Connection Person, one transaction each
              Fetch, validated       \(Int(fetchValid.rounded())) ns
              Fetch, extra field     \(Int(fetchForeign.rounded())) ns
              Insert, changed        \(Int(insertChanged.rounded())) ns
              Insert, unchanged      \(Int(insertUnchanged.rounded())) ns
              Delete, then restore   \(Int(deleteAndRestore.rounded())) ns
            """)
        #expect(sink > 0)
    }

    /// Times three things for values `make` builds, each with its own id, each write in its own transaction:
    /// - encoding a row, the part of an insert that happens before any database is touched;
    /// - inserting a new id, which finds nothing stored and writes the row;
    /// - deleting it again, which finds a row that never synced and removes it.
    ///
    /// The disk already holds a row of the type, as in a running app, so its table exists.
    private func insert<T: Codable & Identifiable & SendableMetatype>(named name: String, iterations: Int, _ make: (Int) -> T) throws where T.ID: Codable {
        // Built before timing, five runs' worth, so every timed insert has a new id.
        let values: [T] = (0..<(iterations * 5)).map(make)
        let database: Database = try Database()
        try database.insert(try Database.Row(make(-1)), into: Database.tableName(for: T.self))
        var sink: Int = 0
        var next: Int = 0

        let encode: Double = try nanoseconds(iterations) {
            sink &+= try Database.Row(values[next % values.count]).value?.count ?? 0
            next += 1
        }
        next = 0
        let insertNew: Double = try nanoseconds(iterations) {
            let value: T = values[next]
            next += 1
            try database.transaction { (connection: inout Database.Connection) -> Void in try connection.insert(value) }
        }
        next = 0
        let deleteNew: Double = try nanoseconds(iterations) {
            let id: T.ID = values[next].id
            next += 1
            try database.transaction { (connection: inout Database.Connection) -> Void in try connection.delete(T.self, id: id) }
        }

        print("""
            Insert \(name): JSONB \(try JSONBEncoder().encode(values[0]).count) bytes, one transaction each
              Encode a row         \(Int(encode.rounded())) ns
              Insert a new id      \(Int(insertNew.rounded())) ns
              Delete it again      \(Int(deleteNew.rounded())) ns
            """)
        #expect(sink > 0)
        #expect(try database.fetch(id: try JSONRepresentation(values[0].id), in: Database.tableName(for: T.self)) == nil)
    }

    private func compare<T: Codable>(_ value: T, named name: String, iterations: Int) throws {
        let jsonbEncoder: JSONBEncoder = JSONBEncoder()
        let jsonEncoder: JSONEncoder = JSONEncoder()
        let jsonbDecoder: JSONBDecoder = JSONBDecoder()
        let jsonDecoder: JSONDecoder = JSONDecoder()
        let sqlite: SQLite = SQLite()
        let blob: Data = try jsonbEncoder.encode(value)
        let text: Data = try jsonEncoder.encode(value)
        // Summed so the optimizer cannot drop the work.
        var sink: Int = 0

        let encodeJSONB: Double = try nanoseconds(iterations) { sink &+= try jsonbEncoder.encode(value).count }
        let encodeJSON: Double = try nanoseconds(iterations) { sink &+= try jsonEncoder.encode(value).count }
        let encodeJSONThenSQLite: Double = try nanoseconds(iterations) { sink &+= try sqlite.jsonb(jsonEncoder.encode(value)) }

        let decodeJSONB: Double = try nanoseconds(iterations) { _ = try jsonbDecoder.decode(T.self, from: blob); sink &+= 1 }
        let decodeJSON: Double = try nanoseconds(iterations) { _ = try jsonDecoder.decode(T.self, from: text); sink &+= 1 }
        let decodeSQLiteThenJSON: Double = try nanoseconds(iterations) { _ = try jsonDecoder.decode(T.self, from: sqlite.json(blob)); sink &+= 1 }

        print("""
            \(name): JSONB \(blob.count) bytes, JSON \(text.count) bytes
              Encode
                JSONBEncoder               \(Int(encodeJSONB.rounded())) ns
                JSONEncoder                \(Int(encodeJSON.rounded())) ns  (\(ratio(encodeJSON, encodeJSONB)) JSONBEncoder)
                JSONEncoder + SQLite jsonb \(Int(encodeJSONThenSQLite.rounded())) ns  (\(ratio(encodeJSONThenSQLite, encodeJSONB)) JSONBEncoder)
              Decode
                JSONBDecoder               \(Int(decodeJSONB.rounded())) ns
                JSONDecoder                \(Int(decodeJSON.rounded())) ns  (\(ratio(decodeJSON, decodeJSONB)) JSONBDecoder)
                SQLite json + JSONDecoder  \(Int(decodeSQLiteThenJSON.rounded())) ns  (\(ratio(decodeSQLiteThenJSON, decodeJSONB)) JSONBDecoder)
            """)
        #expect(sink > 0)
    }

    /// The best of five runs, in nanoseconds per iteration.
    private func nanoseconds(_ iterations: Int, _ body: () throws -> Void) rethrows -> Double {
        let clock: ContinuousClock = ContinuousClock()
        var best: Duration = .seconds(3_600)
        for _ in 0..<5 {
            let elapsed: Duration = try clock.measure {
                for _ in 0..<iterations { try body() }
            }
            best = min(best, elapsed)
        }
        let components: (seconds: Int64, attoseconds: Int64) = best.components
        return (Double(components.seconds) * 1e9 + Double(components.attoseconds) / 1e9) / Double(iterations)
    }

    /// How many times slower `time` is than `baseline`, such as "2.4×".
    private func ratio(_ time: Double, _ baseline: Double) -> String {
        "\((time / baseline * 10).rounded() / 10)×"
    }
}
