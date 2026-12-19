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

#if false // Returns in milestone 4, timing context saves and reads instead of the typed operations.
    @Test func insertPerson() throws {
        try insert(named: "Person", iterations: 30_000) { (index: Int) -> Person in
            var person: Person = SQLTests.person
            person.id = UUID()
            return person
        }
    }
#endif

#if false // Returns in milestone 4, timing context saves and reads instead of the typed operations.
    @Test func insertOrder() throws {
        try insert(named: "Order", iterations: 10_000) { (index: Int) -> Order in
            var order: Order = SQLTests.order
            order.id = index
            return order
        }
    }
#endif

#if false // Returns in milestone 4, timing context saves and reads instead of the typed operations.
    @Test func insertProfile() throws {
        try insert(named: "Profile", iterations: 10_000) { (index: Int) -> Profile in
            var profile: Profile = SQLTests.profile
            profile.id = UUID()
            return profile
        }
    }
#endif

    // MARK: Writing a batch in one transaction

#if false // Returns in milestone 4, timing context saves and reads instead of the typed operations.
    /// Times typed inserts per row, best of ten runs of 1,000 rows each in one `transaction(_:)`, as a save or a
    /// server batch writes them, on a table that grows as a running app's does:
    /// - new values, with nothing stored;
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
                    for person: Person in people { try connection.write(person) }
                }
            })
            for index: Int in people.indices { people[index].age += 1 }
            batchEdits = min(batchEdits, try clock.measure {
                try database.transaction { (connection: inout Database.Connection) -> Void in
                    for person: Person in people { try connection.write(person) }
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
              New values           \(perRow(batchNew)) ns
              Edits                \(perRow(batchEdits)) ns
            """)
    }
#endif

    // MARK: Reading a batch in one transaction

#if false // Returns in milestone 4, timing context saves and reads instead of the typed operations.
    /// Times reading 1,000 validated Person rows by id in one `transaction(_:)`, per row, and the parts of a read:
    /// - the typed `fetch(_:id:)`, which decodes straight from SQLite's buffer for the column;
    /// - the full path it replaces: `fetch(id:in:)` builds a `Row`, copying every column, then its value decodes;
    /// - decoding the same JSONB from `Data`, with no database at all;
    /// - finding the type's registered schema on the connection, `schema(for:)`;
    /// - building the statement's SQL and finding it among the kept statements, and finding it with the SQL kept.
    @Test func fetchPerson() throws {
        let database: Database = try Database()
        let count: Int = 1_000
        let people: [Person] = (0..<count).map { (_: Int) -> Person in
            var person: Person = SQLTests.person
            person.id = UUID()
            return person
        }
        try database.transaction { (connection: inout Database.Connection) -> Void in
            for person: Person in people { try connection.write(person) }
        }
        let values: [Data] = try people.map { (person: Person) throws -> Data in try JSONBEncoder().encode(person) }
        let ids: [UUID] = people.map(\.id)
        let table: String = Database.tableName(for: Person.self)
        var sink: Int = 0

        let typed: Double = try nanoseconds(20) {
            sink &+= try database.transaction { (connection: inout Database.Connection) throws -> Int in
                var ages: Int = 0
                for id: UUID in ids { ages &+= try connection.read(Person.self, id: id)?.age ?? 0 }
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
        // The subscript, each read on its own: in memory through the writer, on a file through the reader.
        let subscripted: Double = try nanoseconds(20) {
            for id: UUID in ids { sink &+= database[Person.self, id: id]?.age ?? 0 }
        } / Double(count)
        let path: String = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).sqlite").path(percentEncoded: false)
        defer {
            for suffix: String in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
        }
        let file: Database = try Database(at: URL(filePath: path))
        try file.transaction { (connection: inout Database.Connection) -> Void in
            for person: Person in people { try connection.write(person) }
        }
        let read: Double = try nanoseconds(20) {
            for id: UUID in ids { sink &+= file[Person.self, id: id]?.age ?? 0 }
        } / Double(count)
        let schema: Double = try database.connection.withLock { (connection: inout Database.Connection) throws -> Double in
            try nanoseconds(100_000) { sink &+= try connection.schema(for: Person.self).table.utf8.count }
        }
        let statement: Double = try database.connection.withLock { (connection: inout Database.Connection) throws -> Double in
            try nanoseconds(100_000) {
                let sql: String = #"SELECT schema, modified, failure, ours, theirs, base, tag FROM "\#(table)" WHERE id = ?1"#
                if connection.statements[sql] != nil { sink &+= 1 }
            }
        }
        let select: String = try Database.schema(for: Person.self).select
        let keptSQL: Double = database.connection.withLock { (connection: inout Database.Connection) -> Double in
            nanoseconds(100_000) {
                if connection.statements[select] != nil { sink &+= 1 }
            }
        }

        print("""
            Fetch Person, per row of \(count) in one transaction
              Typed fetch            \(Int(typed.rounded())) ns
              Row, then decode       \(Int(full.rounded())) ns
              Decode from Data       \(Int(decode.rounded())) ns
            Subscript, per read on its own
              In memory (writer)     \(Int(subscripted.rounded())) ns
              File (reader)          \(Int(read.rounded())) ns
              Schema lookup          \(Int(schema.rounded())) ns
              Statement lookup       \(Int(statement.rounded())) ns, SQL kept \(Int(keptSQL.rounded())) ns
            """)
        #expect(sink > 0)
    }
#endif

    // MARK: Syncing with a server

    /// Times a server batch of 1,000 Person records as JSON text, per row:
    /// - converting the text to JSONB in one pass, `encode(parsing:)`, against the tree route it replaces,
    ///   `JSONRepresentation(parsing:)` then encoding the tree;
    /// - downloading new ids: received by a server context, written to its drafts, then saved in one transaction;
    /// - listing them with `fetchPending(type:)` after each was edited here, so every row waits to upload.
    @Test func syncPerson() throws {
        let count: Int = 1_000
        let people: [Person] = (0..<count).map { (_: Int) -> Person in
            var person: Person = SQLTests.person
            person.id = UUID()
            return person
        }
        let texts: [String] = try people.map { (person: Person) throws -> String in
            String(decoding: try JSONEncoder().encode(person), as: UTF8.self)
        }
        let ids: [Database.Row.ID] = try people.map { (person: Person) throws -> Database.Row.ID in try Database.Row.ID(id: person.id) }
        var sink: Int = 0

        let transcode: Double = try nanoseconds(5) {
            for text: String in texts { sink &+= try JSONBEncoder().encode(parsing: text).count }
        } / Double(count)
        let tree: Double = try nanoseconds(5) {
            for text: String in texts { sink &+= try JSONBEncoder().encode(try JSONRepresentation(parsing: text)).count }
        } / Double(count)

        // A new database for each run, so every row downloads as new: received by a server context, then saved.
        let clock: ContinuousClock = ContinuousClock()
        /// Nanoseconds per row in `duration`.
        func perRow(_ duration: Duration) -> Double {
            let components: (seconds: Int64, attoseconds: Int64) = duration.components
            return (Double(components.seconds) * 1e9 + Double(components.attoseconds) / 1e9) / Double(count)
        }
        var received: Double = .infinity
        var saved: Double = .infinity
        for _ in 0..<5 {
            let database: Database = try Database()
            let context: Database.Context = Database.Context(database)
            let receiving: Duration = try clock.measure {
                for index: Int in 0..<count { try context.insert(json: texts[index], id: ids[index], tag: Data([1]), type: "Person") }
            }
            let saving: Duration = try clock.measure { try context.save() }
            if perRow(receiving) + perRow(saving) < received + saved { (received, saved) = (perRow(receiving), perRow(saving)) }
        }

        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        for index: Int in 0..<count { try context.insert(json: texts[index], id: ids[index], tag: Data([1]), type: "Person") }
        try context.save()
        try database.transaction { (connection: inout Database.Connection) -> Void in
            for var person: Person in people {
                person.age += 1
                try connection.write(person)
            }
        }
        let pending: Double = try nanoseconds(20) {
            sink &+= try context.fetchPending(type: "Person").count
        } / Double(count)

        print("""
            Sync Person, per row of \(count)
              JSON to JSONB, one pass  \(Int(transcode.rounded())) ns
              JSON to JSONB, by tree   \(Int(tree.rounded())) ns
              Download, received       \(Int(received.rounded())) ns
              Download, saved          \(Int(saved.rounded())) ns
              Fetch pending            \(Int(pending.rounded())) ns
            """)
        #expect(sink > 0)
    }

    // MARK: Keys and transactions

    /// Times SQLite alone, in one run, on 10,000 rows keyed by UUID: the key as its 36-character text against its
    /// 16 bytes, for looking a row up by id and for inserting new ids, 10,000 in one transaction.
    @Test func uuidKeys() throws {
        let count: Int = 10_000
        let uuids: [UUID] = (0..<count).map { (_: Int) -> UUID in UUID() }
        let value: [UInt8] = Array(repeating: 0x41, count: 120)
        var results: [(name: String, insert: Double, lookup: Double)] = []
        for asText: Bool in [true, false] {
            var handle: OpaquePointer? = nil
            #expect(sqlite3_open(":memory:", &handle) == SQLITE_OK)
            defer { sqlite3_close(handle) }
            sqlite3_exec(handle, "CREATE TABLE t (id ANY PRIMARY KEY NOT NULL, v BLOB) STRICT", nil, nil, nil)
            var insert: OpaquePointer? = nil
            var lookup: OpaquePointer? = nil
            sqlite3_prepare_v2(handle, "INSERT INTO t (id, v) VALUES (?1, ?2)", -1, &insert, nil)
            sqlite3_prepare_v2(handle, "SELECT v FROM t WHERE id = ?1", -1, &lookup, nil)
            defer { sqlite3_finalize(insert); sqlite3_finalize(lookup) }
            let transient: sqlite3_destructor_type = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            /// Binds `uuid` as the key, in this run's form.
            func bind(_ uuid: UUID, to statement: OpaquePointer?) {
                if asText {
                    let text: String = uuid.uuidString
                    sqlite3_bind_text(statement, 1, text, 36, transient)
                } else {
                    withUnsafeBytes(of: uuid.uuid) { (bytes: UnsafeRawBufferPointer) -> Void in
                        sqlite3_bind_blob(statement, 1, bytes.baseAddress, 16, transient)
                    }
                }
            }
            let clock: ContinuousClock = ContinuousClock()
            let inserted: Duration = clock.measure {
                sqlite3_exec(handle, "BEGIN", nil, nil, nil)
                for uuid: UUID in uuids {
                    bind(uuid, to: insert)
                    sqlite3_bind_blob(insert, 2, value, Int32(value.count), transient)
                    sqlite3_step(insert)
                    sqlite3_reset(insert)
                }
                sqlite3_exec(handle, "COMMIT", nil, nil, nil)
            }
            var found: Int = 0
            var best: Duration = .seconds(3_600)
            for _ in 0..<5 {
                best = min(best, clock.measure {
                    for uuid: UUID in uuids {
                        bind(uuid, to: lookup)
                        if sqlite3_step(lookup) == SQLITE_ROW { found += 1 }
                        sqlite3_reset(lookup)
                    }
                })
            }
            #expect(found == count * 5)
            /// Nanoseconds per row.
            func perRow(_ duration: Duration) -> Double {
                let components: (seconds: Int64, attoseconds: Int64) = duration.components
                return (Double(components.seconds) * 1e9 + Double(components.attoseconds) / 1e9) / Double(count)
            }
            results.append((name: asText ? "36-byte text" : "16-byte blob", insert: perRow(inserted), lookup: perRow(best)))
        }
        print("UUID keys, SQLite alone, per row of \(count)")
        for result: (name: String, insert: Double, lookup: Double) in results {
            print("  \(result.name)   insert \(Int(result.insert.rounded())) ns, look up \(Int(result.lookup.rounded())) ns (key made each time)")
        }
    }

#if false // Returns in milestone 4, timing context saves and reads instead of the typed operations.
    /// Times BEGIN DEFERRED against BEGIN IMMEDIATE, in one run, for an empty transaction and a typed fetch in its
    /// own transaction, in memory and in a WAL file. A deferred transaction takes no lock until it reads, and no
    /// write lock until it writes.
    @Test func transactionModes() throws {
        let iterations: Int = 20_000
        let url: URL = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).sqlite")
        defer {
            for suffix: String in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(at: URL(filePath: url.path(percentEncoded: false) + suffix))
            }
        }
        let person: Person = SQLTests.person
        var sink: Int = 0
        let databases: [(name: String, database: Database)] = [(name: "Memory", database: try Database()), (name: "WAL file", database: try Database(at: url))]
        for entry: (name: String, database: Database) in databases {
            let database: Database = entry.database
            try database.transaction { (connection: inout Database.Connection) in try connection.write(person) }
            var lines: [String] = []
            for begin: String in ["BEGIN IMMEDIATE", "BEGIN DEFERRED"] {
                let times: (empty: Double, fetch: Double) = try database.connection.withLock { (connection: inout Database.Connection) throws -> (empty: Double, fetch: Double) in
                    let empty: Double = nanoseconds(iterations) {
                        sqlite3_exec(connection.handle, begin, nil, nil, nil)
                        sqlite3_exec(connection.handle, "COMMIT", nil, nil, nil)
                    }
                    let fetch: Double = try nanoseconds(iterations) {
                        sqlite3_exec(connection.handle, begin, nil, nil, nil)
                        sink &+= try connection.read(Person.self, id: person.id)?.age ?? 0
                        sqlite3_exec(connection.handle, "COMMIT", nil, nil, nil)
                    }
                    return (empty: empty, fetch: fetch)
                }
                lines.append("  \(begin)   empty \(Int(times.empty.rounded())) ns, fetch \(Int(times.fetch.rounded())) ns")
            }
            print("Transaction modes, \(entry.name)\n" + lines.joined(separator: "\n"))
        }
        #expect(sink > 0)
    }
#endif

    // MARK: Registering a type

    /// Times registering Person on a table of 10,000 rows, the once-per-launch pass that settles a table:
    /// - when every row is already settled, as after any launch whose type did not change: a scan, no decoding;
    /// - when no row is, as after the type changed or a batch downloaded before the type was known: every row is
    ///   decoded, encoded again, and stamped;
    /// - downloading a record as JSON text, in its own transaction, when the type is registered, which settles it as
    ///   it is written, against the same download before registering, which stores it as it is.
    @Test func registerPerson() throws {
        let count: Int = 10_000
        let people: [Person] = (0..<count).map { (_: Int) -> Person in
            var person: Person = SQLTests.person
            person.id = UUID()
            return person
        }
        let table: String = Database.tableName(for: Person.self)
        /// Forgets every registered type, as a new launch does.
        func forget(_ database: Database) {
            database.connection.withLock { (connection: inout Database.Connection) -> Void in connection.schemas = [:] }
        }

        let settled: Database = try Database()
        try settled.transaction { (connection: inout Database.Connection) -> Void in
            for person: Person in people { try connection.write(person) }
        }
        let launch: Double = try nanoseconds(20) {
            forget(settled)
            try settled.transaction { (connection: inout Database.Connection) -> Void in try connection.register(Person.self) }
        }

        // Rows as a download leaves them for a type not registered yet: no schema.
        let rows: [Database.Row] = try people.map { (person: Person) throws -> Database.Row in try Database.Row(synced: person, tag: Data([1])) }
        let unsettled: Database = try Database()
        let full: Double = try nanoseconds(3) {
            forget(unsettled)
            try unsettled.transaction { (connection: inout Database.Connection) -> Void in
                for row: Database.Row in rows { try connection.insert(row, into: table) }
            }
            try unsettled.transaction { (connection: inout Database.Connection) -> Void in try connection.register(Person.self) }
        }
        // The same writes alone, to take out of the full pass.
        let writes: Double = try nanoseconds(3) {
            try unsettled.transaction { (connection: inout Database.Connection) -> Void in
                for row: Database.Row in rows { try connection.insert(row, into: table) }
            }
        }

        // Two versions of each of a thousand records, so a download can repeat the stored version or change it.
        let versions: [[String]] = try [0, 1].map { (change: Int) throws -> [String] in
            try people.prefix(1_000).map { (person: Person) throws -> String in
                var version: Person = person
                version.age += change
                return String(decoding: try JSONEncoder().encode(version), as: UTF8.self)
            }
        }
        let keys: [Database.Row.ID] = try people.prefix(1_000).map { (person: Person) throws -> Database.Row.ID in try Database.Row.ID(id: person.id) }
        let downloads: Database = try Database()
        // One server context, saved after each download, as a sync adapter saves each batch.
        let context: Database.Context = Database.Context(downloads)
        var next: Int = 0
        /// Downloads the next of the thousand records again, with a new tag: the version stored, or when `changing`,
        /// the other one.
        func download(changing: Bool) throws {
            let index: Int = next % keys.count
            // Each pass over the thousand flips the version when changing, starting from the stored one, so every download
            // is a new value, and an even number of passes ends where it began.
            let version: Int = changing ? (next / keys.count + 1) % 2 : 0
            next += 1
            try context.insert(json: versions[version][index], id: keys[index], tag: Data([UInt8(truncatingIfNeeded: next)]), type: table)
            try context.save()
        }
        // Every id stored once first, so each run updates rows that are there; whole passes keep versions in step.
        for _ in 0..<keys.count { try download(changing: false) }
        let rawSame: Double = try nanoseconds(10_000) { try download(changing: false) }
        next = 0
        let rawChanged: Double = try nanoseconds(10_000) { try download(changing: true) }
        try downloads.transaction { (connection: inout Database.Connection) -> Void in try connection.register(Person.self) }
        next = 0
        let registeredSame: Double = try nanoseconds(10_000) { try download(changing: false) }
        next = 0
        let registeredChanged: Double = try nanoseconds(10_000) { try download(changing: true) }

        print("""
            Register Person, \(count) rows
              Launch, all settled    \(Int((launch / 1_000).rounded())) µs, \(Int((launch / Double(count)).rounded())) ns per row
              Full reconcile         \(Int(((full - writes) / Double(count)).rounded())) ns per row
            Download Person again, one transaction each, not registered / registered
              Same version           \(Int(rawSame.rounded())) / \(Int(registeredSame.rounded())) ns
              New version            \(Int(rawChanged.rounded())) / \(Int(registeredChanged.rounded())) ns
            """)
    }

    // MARK: Scenarios

    /// Times each step of the scenario `manyNotesCreatedOfflineAllUploadInOneSync`, a hundred notes made on one
    /// device, synced, and downloaded by another, per note, and what every scenario pays before its first step:
    /// opening a database, and the first use of a type, which infers its schema and creates its table.
    @Test func syncNotes() throws {
        let count: Int = 100
        let notes: [Note] = (0..<count).map { (index: Int) -> Note in Note(id: "n\(index)", title: "Note \(index)") }
        let clock: ContinuousClock = ContinuousClock()
        /// Microseconds in `duration`.
        func microseconds(_ duration: Duration) -> Double {
            let components: (seconds: Int64, attoseconds: Int64) = duration.components
            return Double(components.seconds) * 1e6 + Double(components.attoseconds) / 1e12
        }
        let steps: [String] = ["Open a database", "First use of Note", "Insert, one transaction each", "Fetch pending",
                               "Row.json", "Server save", "Confirm uploads", "Download", "First read (registers)", "Fetch every row"]
        var best: [Double] = Array(repeating: .infinity, count: steps.count)
        var sink: Int = 0
        for _ in 0..<20 {
            var times: [Double] = []
            let server: TestServer = TestServer()
            var phone: TestDevice! = nil
            times.append(microseconds(try clock.measure { phone = try TestDevice(server) }))
            let mac: TestDevice = try TestDevice(server)
            let scratch: TestDevice = try TestDevice(server)
            times.append(microseconds(try clock.measure { try scratch.insert(notes[0]) }))
            times.append(microseconds(try clock.measure { for note: Note in notes { try phone.insert(note) } }) / Double(count))
            var pending: [(type: String, row: Database.Row)] = []
            times.append(microseconds(try clock.measure { pending = try phone.pending() }) / Double(count))
            var texts: [String?] = []
            times.append(microseconds(try clock.measure {
                for (_, row) in pending { texts.append(try row.json) }
            }) / Double(count))
            var uploads: [TestDevice.Upload] = []
            times.append(microseconds(clock.measure {
                for (index, (type, row)) in pending.enumerated() {
                    uploads.append((type: type, row: row, response: server.save(type: type, id: row.id, json: texts[index], expecting: nil)))
                }
            }) / Double(count))
            times.append(microseconds(try clock.measure { try phone.confirm(uploads) }) / Double(count))
            times.append(microseconds(try clock.measure { try mac.pull() }) / Double(count))
            times.append(microseconds(try clock.measure { sink &+= try mac.note("n42")?.likes.rawValue ?? 0 }) / Double(count))
            times.append(microseconds(try clock.measure { sink &+= try mac.rows().count }) / Double(count))
            for index: Int in times.indices { best[index] = min(best[index], times[index]) }
        }
        let per: [String] = ["", "", " per note", " per note", " per note", " per note", " per note", " per note", " per note", " per note"]
        let lines: [String] = steps.indices.map { (index: Int) -> String in
            "  \(steps[index].padding(toLength: 30, withPad: " ", startingAt: 0)) \((best[index] * 100).rounded() / 100) µs\(per[index])"
        }
        print("Sync Notes, \(count) notes, best of 20\n" + lines.joined(separator: "\n"))
        #expect(sink >= 0)
    }

    // MARK: Saving

    /// Times a context on Person, with a container in memory and one in a file, best of five, per row:
    /// - inserting 1,000 new values, the first touch of each id, which reads the container's value for its base,
    ///   then saving them in one save;
    /// - inserting the same 1,000 edited, the first touch over a stored value, then again, the draft already there;
    /// - fetching each through its draft, then saving the 1,000 edits in one save, merged from their base;
    /// - fetching each from the container, no draft;
    /// - inserting and saving one new value per save, and one value that changes nothing per save;
    /// - the change-count bump a commit adds: one table counted under the counts' lock.
    @Test func savePerson() throws {
        let count: Int = 1_000
        let clock: ContinuousClock = ContinuousClock()
        /// Microseconds per row in `duration`.
        func perRow(_ duration: Duration) -> Double {
            let components: (seconds: Int64, attoseconds: Int64) = duration.components
            return (Double(components.seconds) * 1e6 + Double(components.attoseconds) / 1e12) / Double(count)
        }
        let people: [Person] = (0..<count).map { (index: Int) -> Person in
            var person: Person = SQLTests.person
            person.id = UUID()
            person.age = index
            return person
        }
        let edits: [Person] = people.map { (person: Person) -> Person in
            var edited: Person = person
            edited.age += 1
            return edited
        }
        let singles: [Person] = (0..<count).map { (_: Int) -> Person in
            var person: Person = SQLTests.person
            person.id = UUID()
            return person
        }

        let steps: [String] = [
            "Insert, first touch, none stored", "Save new, all in one save",
            "Insert, first touch over stored", "Insert again, draft kept", "Fetch through a draft",
            "Save edits, all in one save", "Fetch from the container",
            "Insert and save, one per save", "Changes nothing, one per save",
        ]
        // Best per step, for memory then file.
        var best: [[Double]] = [Array(repeating: .infinity, count: steps.count), Array(repeating: .infinity, count: steps.count)]
        var sink: Int = 0
        for _ in 0..<5 {
            for store: Int in 0..<2 {
                let path: String = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).sqlite").path(percentEncoded: false)
                defer {
                    for suffix: String in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
                }
                let database: Database = store == 0 ? try Database() : try Database(at: URL(filePath: path))
                let context: Database.Context = Database.Context(database)
                // Registers Person on both, so no step pays for its first use.
                context.insert(SQLTests.person)
                try context.save()

                var times: [Duration] = []
                times.append(clock.measure { for person: Person in people { context.insert(person) } })
                times.append(try clock.measure { try context.save() })
                times.append(clock.measure { for person: Person in edits { context.insert(person) } })
                times.append(clock.measure { for person: Person in edits { context.insert(person) } })
                times.append(try clock.measure {
                    for person: Person in edits { sink &+= try context.fetch(Person.self, id: person.id)?.age ?? 0 }
                })
                times.append(try clock.measure { try context.save() })
                times.append(try clock.measure {
                    for person: Person in edits { sink &+= try context.fetch(Person.self, id: person.id)?.age ?? 0 }
                })
                times.append(try clock.measure {
                    for person: Person in singles {
                        context.insert(person)
                        try context.save()
                    }
                })
                times.append(try clock.measure {
                    for person: Person in edits {
                        context.insert(person)
                        try context.save()
                    }
                })
                for (index, time) in times.enumerated() { best[store][index] = min(best[store][index], perRow(time)) }
            }
        }

        let counts: Mutex<[String: Int]> = Mutex([:])
        let bump: Double = nanoseconds(100_000) {
            counts.withLock { (counts: inout [String: Int]) -> Void in counts["Person", default: 0] += 1 }
        }

        let lines: [String] = steps.indices.map { (index: Int) -> String in
            "  \(steps[index].padding(toLength: 34, withPad: " ", startingAt: 0)) \((best[0][index] * 100).rounded() / 100) µs, file \((best[1][index] * 100).rounded() / 100) µs"
        }
        print("Context Person, \(count) rows, best of 5, per row, memory and file\n" + lines.joined(separator: "\n") + "\n  Count bump per commit              \(Int(bump.rounded())) ns")
        #expect(sink > 0)
    }

    // MARK: Overheads

    /// Times what every operation pays around its own work:
    /// - an empty `transaction(_:)`, its BEGIN IMMEDIATE and COMMIT;
    /// - turning a value's id into the row's key, `JSONRepresentation(id)`, for the common id types.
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

#if false // Returns in milestone 4, timing context saves and reads instead of the typed operations.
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
            try database.transaction { (connection: inout Database.Connection) in try connection.write(person) }
            let make: () -> Person = {
                var person: Person = SQLTests.person
                person.id = UUID()
                return person
            }
            var sink: Int = 0

            let insertOne: Double = try nanoseconds(iterations) {
                let value: Person = make()
                try database.transaction { (connection: inout Database.Connection) in try connection.write(value) }
            }
            // Five batches, one for each timed run, so every row is new.
            let batches: [[Person]] = (0..<5).map { (_: Int) -> [Person] in (0..<1_000).map { (_: Int) -> Person in make() } }
            var run: Int = 0
            let insertBatch: Double = try nanoseconds(1) {
                let values: [Person] = batches[run]
                run += 1
                try database.transaction { (connection: inout Database.Connection) in
                    for value: Person in values { try connection.write(value) }
                }
            } / 1_000
            let fetch: Double = try nanoseconds(iterations) {
                sink &+= try database.transaction { (connection: inout Database.Connection) throws -> Int in
                    try connection.read(Person.self, id: person.id)?.age ?? 0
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
#endif

    // MARK: Reading and writing through a transaction

#if false // Returns in milestone 4, timing context saves and reads instead of the typed operations.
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
        try database.transaction { (connection: inout Database.Connection) in try connection.write(person) }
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
                try connection.read(Person.self, id: person.id)?.age ?? 0
            }
        }
        let fetchForeign: Double = try nanoseconds(iterations) {
            sink &+= try database.transaction { (connection: inout Database.Connection) throws -> Int in
                try connection.read(Person.self, id: newer.id)?.age ?? 0
            }
        }
        let insertChanged: Double = try nanoseconds(iterations) {
            let value: Person = next.isMultiple(of: 2) ? older : person
            next += 1
            try database.transaction { (connection: inout Database.Connection) in try connection.write(value) }
        }
        let insertUnchanged: Double = try nanoseconds(iterations) {
            try database.transaction { (connection: inout Database.Connection) in try connection.write(person) }
        }
        // The same two inserts by the path before reading in place: build the stored Row, merge, write every column.
        let entry: Database.Schema = try Database.schema(for: Person.self)
        let oldInsert: (Person) throws -> Void = { (value: Person) throws -> Void in
            try database.transaction { (connection: inout Database.Connection) in
                var incoming: Database.Row = Database.Row(
                    id: try Database.Row.ID(id: value.id), schema: entry.id, modified: Date(), ours: try JSONBEncoder().encode(value)
                )
                let stored: Database.Row? = try connection.fetch(id: incoming.id, in: entry.table)
                incoming.theirs = stored?.value
                try connection.merge(incoming, over: stored, into: entry.table, using: entry)
            }
        }
        next = 0
        let oldChanged: Double = try nanoseconds(iterations) {
            let value: Person = next.isMultiple(of: 2) ? older : person
            next += 1
            try oldInsert(value)
        }
        let oldUnchanged: Double = try nanoseconds(iterations) { try oldInsert(person) }
        let deleteAndRestore: Double = try nanoseconds(iterations) {
            try database.transaction { (connection: inout Database.Connection) in try connection.erase(Person.self, id: synced.id) }
            try database.transaction { (connection: inout Database.Connection) in try connection.write(synced) }
        }

        print("""
            Connection Person, one transaction each
              Fetch, validated       \(Int(fetchValid.rounded())) ns
              Fetch, extra field     \(Int(fetchForeign.rounded())) ns
              Insert, changed        \(Int(insertChanged.rounded())) ns, before \(Int(oldChanged.rounded())) ns
              Insert, unchanged      \(Int(insertUnchanged.rounded())) ns, before \(Int(oldUnchanged.rounded())) ns
              Delete, then restore   \(Int(deleteAndRestore.rounded())) ns
            """)
        #expect(sink > 0)
    }
#endif

#if false // Returns in milestone 4, timing context saves and reads instead of the typed operations.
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
            try database.transaction { (connection: inout Database.Connection) -> Void in try connection.write(value) }
        }
        next = 0
        let deleteNew: Double = try nanoseconds(iterations) {
            let id: T.ID = values[next].id
            next += 1
            try database.transaction { (connection: inout Database.Connection) -> Void in try connection.erase(T.self, id: id) }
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
#endif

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
