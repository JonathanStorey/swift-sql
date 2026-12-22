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
    @Test func integerArray() throws {
        let values = (0..<10_000).map { Int64($0) - 5_000 }
        let encoder = JSONBEncoder()
        let decoder = JSONBDecoder()
        let bytes = try encoder.encode(values)
        var total = 0
        let encode = try nanoseconds(100) { total += try encoder.encode(values).count }
        let decode = try nanoseconds(100) { total += try decoder.decode([Int64].self, from: bytes).count }
        #expect(total == 500 * (bytes.count + values.count))
        print("Int64 array, best of five, ns per integer: encode \(encode / Double(values.count)), decode \(decode / Double(values.count))")
        Benchmark.check("Int64 array encode, per integer", nanoseconds: encode / Double(values.count))
        Benchmark.check("Int64 array decode, per integer", nanoseconds: decode / Double(values.count))
    }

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
        let editing: Database.Context = Database.Context(database)
        for var person: Person in people {
            person.age += 1
            editing.insert(person)
        }
        try editing.save()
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
        Benchmark.check("Sync Person: JSON to JSONB, per row", nanoseconds: transcode)
        Benchmark.check("Sync Person: download received, per row", nanoseconds: received)
        Benchmark.check("Sync Person: download saved, per row", nanoseconds: saved)
        Benchmark.check("Sync Person: fetch pending, per row", nanoseconds: pending)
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
        let seeding: Database.Context = Database.Context(settled)
        for person: Person in people { seeding.insert(person) }
        try seeding.save()
        let launch: Double = try nanoseconds(20) {
            forget(settled)
            try settled.register(Person.self)
        }

        // Rows as a download leaves them for a type not registered yet: no schema.
        let rows: [Database.Row] = try people.map { (person: Person) throws -> Database.Row in try Database.Row(synced: person, tag: Data([1])) }
        let unsettled: Database = try Database()
        let full: Double = try nanoseconds(3) {
            forget(unsettled)
            try unsettled.transaction { (connection: inout Database.Connection) -> Void in
                for row: Database.Row in rows { try connection.insert(row, into: table) }
            }
            try unsettled.register(Person.self)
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
        try downloads.register(Person.self)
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
        Benchmark.check("Register Person: launch, all settled, per row", nanoseconds: launch / Double(count))
        Benchmark.check("Register Person: full reconcile, per row", nanoseconds: (full - writes) / Double(count))
        Benchmark.check("Register Person: download same version, not registered", nanoseconds: rawSame)
        Benchmark.check("Register Person: download same version, registered", nanoseconds: registeredSame)
        Benchmark.check("Register Person: download new version, not registered", nanoseconds: rawChanged)
        Benchmark.check("Register Person: download new version, registered", nanoseconds: registeredChanged)
    }

    // MARK: Scenarios

    /// Times each step of the scenario `manyNotesCreatedOfflineAllUploadInOneSync`, a hundred notes made on one
    /// device, synced, and downloaded by another, per note, and what every scenario pays before its first step:
    /// opening a database, and the first use of a type, which infers its schema and creates its table.
    @Test func syncNotes() async throws {
        let count: Int = 100
        let notes: [Note] = (0..<count).map { (index: Int) -> Note in Note(id: "n\(index)", title: "Note \(index)") }
        let clock: ContinuousClock = ContinuousClock()
        /// Microseconds in `duration`.
        func microseconds(_ duration: Duration) -> Double {
            let components: (seconds: Int64, attoseconds: Int64) = duration.components
            return Double(components.seconds) * 1e6 + Double(components.attoseconds) / 1e12
        }
        let steps: [String] = ["Open a database", "First use of Note", "Insert, one transaction each", "Fetch pending",
                               "Server save", "Confirm uploads", "Download", "First read (registers)", "Fetch every row"]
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
            var pending: [Database.Snapshot] = []
            times.append(microseconds(try clock.measure { pending = try phone.pending() }) / Double(count))
            var uploads: [TestDevice.Upload] = []
            times.append(microseconds(clock.measure {
                for snapshot: Database.Snapshot in pending { uploads.append((snapshot: snapshot, response: server.send(snapshot, from: phone.session))) }
            }) / Double(count))
            times.append(microseconds(try clock.measure { try phone.confirm(uploads) }) / Double(count))
            times.append(microseconds(try await clock.measure { try await mac.pull() }) / Double(count))
            times.append(microseconds(try clock.measure { sink &+= try mac.note("n42")?.likes.rawValue ?? 0 }) / Double(count))
            times.append(microseconds(try clock.measure { sink &+= try mac.rows().count }) / Double(count))
            for index: Int in times.indices { best[index] = min(best[index], times[index]) }
        }
        let per: [String] = ["", "", " per note", " per note", " per note", " per note", " per note", " per note", " per note"]
        let lines: [String] = steps.indices.map { (index: Int) -> String in
            "  \(steps[index].padding(toLength: 30, withPad: " ", startingAt: 0)) \((best[index] * 100).rounded() / 100) µs\(per[index])"
        }
        print("Sync Notes, \(count) notes, best of 20\n" + lines.joined(separator: "\n"))
        for index: Int in steps.indices {
            Benchmark.check("Sync Notes: \(steps[index])\(per[index])", nanoseconds: best[index] * 1_000)
        }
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
        for index: Int in steps.indices {
            Benchmark.check("Save Person: \(steps[index]), memory, per row", nanoseconds: best[0][index] * 1_000)
            // A file's commits wait on the disk, which varies more between runners than the processor does.
            Benchmark.check("Save Person: \(steps[index]), file, per row", nanoseconds: best[1][index] * 1_000, tolerance: 0.8)
        }
        #expect(sink > 0)
    }

    // MARK: Listing

    /// Times a context's list fetch over 10,000 Person rows in a file, against the Swift route it replaces, a context
    /// fetching every value and filtering or sorting them:
    /// - translating `age > 50 && lastName.starts(with: "L")`, a tenth of the rows, to SQL, once per fetch;
    /// - filtering, per row scanned, with no drafts and with 50 drafts;
    /// - sorting every value by `lastName`, with the `SWIFT` collation, per row;
    /// - the first page, filtered, sorted and limited to 50, per fetch, with no drafts, with 50 drafts, and with 50
    ///   drafts after a commit to an unrelated row.
    @Test func listPerson() throws {
        let count: Int = 10_000
        let path: String = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).sqlite").path(percentEncoded: false)
        defer {
            for suffix: String in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
        }
        let database: Database = try Database(at: URL(filePath: path))
        var people: [Person] = []
        for index: Int in 0..<count {
            var person: Person = SQLTests.person
            person.id = UUID()
            person.age = index % 100
            person.lastName = index % 5 == 0 ? "Lovelace \(index)" : "Hopper \(index)"
            people.append(person)
        }
        let seeding: Database.Context = Database.Context(database)
        for person: Person in people { seeding.insert(person) }
        try seeding.save()
        // Indexes of the library's own naming, on no row, hold the table at its cap, so the fetches below read every
        // row, as each shape's first fetch does, and cost no save anything. Counted as asked for in this launch, so
        // none gives way. Dropped before the indexed fetches.
        let fillers: [String] = (0..<Database.indexesPerTable).map { (index: Int) -> String in "Person(filler \(index))" }
        database.connection.withLock { (connection: inout Database.Connection) -> Void in
            for filler: String in fillers {
                #expect(sqlite3_exec(connection.handle, #"CREATE INDEX "\#(filler)" ON "Person" (id) WHERE 0"#, nil, nil, nil) == SQLITE_OK)
            }
        }
        database.indexes.withLock { (requests: inout Database.IndexRequests) -> Void in
            for filler: String in fillers { requests.asked[filler] = true }
        }
        let predicate: Predicate<Person> = #Predicate<Person> { $0.age > 50 && $0.lastName.starts(with: "L") }
        let byName: SortDescriptor<Person> = SortDescriptor(\Person.lastName)
        let context: Database.Context = Database.Context(database)
        // 50 edits spread through the rows, so they sort and filter among the container's.
        let drafted: Database.Context = Database.Context(database)
        for index: Int in stride(from: 0, to: count, by: count / 50) {
            var edited: Person = people[index]
            edited.age += 1
            drafted.insert(edited)
        }
        var sink: Int = 0

        let translate: Double = try nanoseconds(10_000) { sink &+= try PredicateSQL(predicate, on: "document").arguments.count }
        let ageAbove: Predicate<Person> = #Predicate<Person> { $0.age > 50 }
        let translateRange: Double = try nanoseconds(10_000) { sink &+= try PredicateSQL(ageAbove, on: "document").arguments.count }
        let surname: String = "Hopper 7"
        let bySurname: Predicate<Person> = #Predicate<Person> { $0.lastName == surname }
        let translateEquality: Double = try nanoseconds(10_000) { sink &+= try PredicateSQL(bySurname, on: "document").arguments.count }
        let translateSort: Double = nanoseconds(10_000) { sink &+= SortDescriptor(\Person.lastName).sql(on: "document")?.utf8.count ?? 0 }
        let filter: Double = try nanoseconds(5) { sink &+= try context.fetch(Person.self, where: predicate).count } / Double(count)
        let filterDrafts: Double = try nanoseconds(5) { sink &+= try drafted.fetch(Person.self, where: predicate).count } / Double(count)
        let filterSwift: Double = try nanoseconds(1) {
            for person: Person in try context.fetch(Person.self) {
                if try predicate.evaluate(person) { sink &+= 1 }
            }
        } / Double(count)
        let sort: Double = try nanoseconds(1) { sink &+= try context.fetch(Person.self, sortedBy: [byName]).count } / Double(count)
        let sortSwift: Double = try nanoseconds(1) { sink &+= try context.fetch(Person.self).sorted(using: byName).count } / Double(count)
        let page: Double = try nanoseconds(20) {
            sink &+= try context.fetch(Person.self, where: predicate, sortedBy: [byName], limit: 50).count
        } / 1_000
        let pageDrafts: Double = try nanoseconds(20) {
            sink &+= try drafted.fetch(Person.self, where: predicate, sortedBy: [byName], limit: 50).count
        } / 1_000
        let pageSwift: Double = try nanoseconds(1) {
            let shown: [Person] = try context.fetch(Person.self).filter { (person: Person) throws -> Bool in try predicate.evaluate(person) }
            sink &+= shown.sorted(using: byName).prefix(50).count
        } / 1_000
        // A save to an unrelated row invalidates the cached server merges.
        var other: Person = people[1]
        let committing: Database.Context = Database.Context(database)
        // 200 commits a run: a file commit's time varies with the disk, and 20 varied by half between two runs.
        let commit: Double = try nanoseconds(200) {
            other.age = (other.age + 1) % 100
            committing.insert(other)
            try committing.save()
        } / 1_000
        let pageAfterCommit: Double = try nanoseconds(20) {
            other.age = (other.age + 1) % 100
            committing.insert(other)
            try committing.save()
            sink &+= try drafted.fetch(Person.self, where: predicate, sortedBy: [byName], limit: 50).count
        } / 1_000 - commit

        // A page sorted by a field, and a lookup by one: read through every row while the table is at its cap, then
        // through a second opening of the file, as a later launch, with the cap's fillers dropped: the first fetch of
        // each shape reads every row, the second builds its index first, and the ones after read through it.
        let older: Predicate<Person> = #Predicate<Person> { $0.age > 50 }
        let name: String = people[7].lastName
        let named: Predicate<Person> = #Predicate<Person> { $0.lastName == name }
        let scanPage: Double = try nanoseconds(20) { sink &+= try context.fetch(Person.self, where: older, sortedBy: [byName], limit: 50).count } / 1_000
        let scanLookup: Double = try nanoseconds(20) { sink &+= try context.fetch(Person.self, where: named).count } / 1_000
        database.connection.withLock { (connection: inout Database.Connection) -> Void in
            for filler: String in fillers { #expect(sqlite3_exec(connection.handle, #"DROP INDEX "\#(filler)""#, nil, nil, nil) == SQLITE_OK) }
        }
        let relaunched: Database = try Database(at: URL(filePath: path))
        let indexing: Database.Context = Database.Context(relaunched)
        // Infers the type once, as any context's first fetch does, and asks for no index.
        sink &+= try indexing.fetch(Person.self, limit: 1).count
        /// One run of `body`, in µs: a shape's first and second fetches happen once.
        func once(_ body: () throws -> Void) rethrows -> Double {
            let components: (seconds: Int64, attoseconds: Int64) = try ContinuousClock().measure(body).components
            return Double(components.seconds) * 1e6 + Double(components.attoseconds) / 1e12
        }
        let firstPage: Double = try once { sink &+= try indexing.fetch(Person.self, where: older, sortedBy: [byName], limit: 50).count }
        let secondPage: Double = try once { sink &+= try indexing.fetch(Person.self, where: older, sortedBy: [byName], limit: 50).count }
        // The second fetch only asked: the next commit builds the index, once.
        let build: Double = try once { try relaunched.commit() }
        let indexedPage: Double = try nanoseconds(200) { sink &+= try indexing.fetch(Person.self, where: older, sortedBy: [byName], limit: 50).count } / 1_000
        let indexedDrafts: Database.Context = Database.Context(relaunched)
        for index: Int in stride(from: 0, to: count, by: count / 50) {
            var edited: Person = people[index]
            edited.age += 1
            indexedDrafts.insert(edited)
        }
        let indexedPageDrafts: Double = try nanoseconds(200) { sink &+= try indexedDrafts.fetch(Person.self, where: older, sortedBy: [byName], limit: 50).count } / 1_000
        // Where the page sorts with Swift's own order, as on Linux, its index begins with the name and serves the
        // lookup. On Apple platforms it sorts localized, and the lookup, which compares as Swift does, wants its own,
        // which the next commit builds.
        let firstLookup: Double = try once { sink &+= try indexing.fetch(Person.self, where: named).count }
        let secondLookup: Double = try once { sink &+= try indexing.fetch(Person.self, where: named).count }
        try relaunched.commit()
        let indexedLookup: Double = try nanoseconds(200) { sink &+= try indexing.fetch(Person.self, where: named).count } / 1_000
        // A count of the older people, against listing them all to count them. Its second run asks for an index on age,
        // which the next commit builds, and SQLite then counts in alone, without reading a row.
        for _ in 0..<2 { sink &+= try indexing.fetchCount(Person.self, where: older) }
        try relaunched.commit()
        let counted: Double = try nanoseconds(20) { sink &+= try indexing.fetchCount(Person.self, where: older) } / 1_000
        let countByListing: Double = try nanoseconds(5) { sink &+= try indexing.fetch(Person.self, where: older).count } / 1_000
        // What the index costs a write: the same commit of one row as above, now with the page's index to keep.
        let committingIndexed: Database.Context = Database.Context(relaunched)
        let commitIndexed: Double = try nanoseconds(200) {
            other.age = (other.age + 1) % 100
            committingIndexed.insert(other)
            try committingIndexed.save()
        } / 1_000

        print("""
            List Person, \(count) rows in a file, best of 5
              Translate the predicate        \(Int(translate.rounded())) ns per fetch; age > 50 \(Int(translateRange.rounded())) ns, lastName == name \(Int(translateEquality.rounded())) ns, sort by lastName \(Int(translateSort.rounded())) ns
              Filter, per row                \(Int(filter.rounded())) ns, 50 drafts \(Int(filterDrafts.rounded())) ns  (Swift: fetch all, evaluate \(Int(filterSwift.rounded())) ns)
              Sort all, per row              \(Int(sort.rounded())) ns  (Swift: fetch all, sorted \(Int(sortSwift.rounded())) ns)
              First page of 50, per fetch    \(Int(page.rounded())) µs, 50 drafts \(Int(pageDrafts.rounded())) µs, after a commit \(Int(pageAfterCommit.rounded())) µs  (Swift: \(Int(pageSwift.rounded())) µs)
              Page of 50 older, by name      every row \(Int(scanPage.rounded())) µs; first fetch \(Int(firstPage.rounded())) µs, second \(Int(secondPage.rounded())) µs, the commit building its index \(Int(build.rounded())) µs, then \(Int(indexedPage.rounded())) µs, with 50 drafts \(Int(indexedPageDrafts.rounded())) µs
              Count older                    \(Int(counted.rounded())) µs  (listing them all: \(Int(countByListing.rounded())) µs)
              Save one row                   \(Int(commit.rounded())) µs, with the page's index \(Int(commitIndexed.rounded())) µs
              Lookup by name                 every row \(Int(scanLookup.rounded())) µs; first fetch \(Int(firstLookup.rounded())) µs, second \(Int(secondLookup.rounded())) µs, then \(Int(indexedLookup.rounded())) µs
            """)
        Benchmark.check("List Person: translate the predicate", nanoseconds: translate)
        Benchmark.check("List Person: filter, per row", nanoseconds: filter)
        Benchmark.check("List Person: filter with 50 drafts, per row", nanoseconds: filterDrafts)
        Benchmark.check("List Person: sort all, per row", nanoseconds: sort)
        Benchmark.check("List Person: first page of 50", nanoseconds: page * 1_000)
        Benchmark.check("List Person: first page of 50 with 50 drafts", nanoseconds: pageDrafts * 1_000)
        Benchmark.check("List Person: first page of 50 after a commit", nanoseconds: pageAfterCommit * 1_000, tolerance: 0.8)
        Benchmark.check("List Person: page by name, every row", nanoseconds: scanPage * 1_000)
        // Timed once each: a shape's second fetch builds its index, the main-thread stall an app sees.
        Benchmark.check("List Person: page by name, second fetch", nanoseconds: secondPage * 1_000, tolerance: 1.0)
        Benchmark.check("List Person: page by name, the commit building its index", nanoseconds: build * 1_000, tolerance: 1.0)
        Benchmark.check("List Person: page by name, indexed", nanoseconds: indexedPage * 1_000)
        Benchmark.check("List Person: page by name, indexed with 50 drafts", nanoseconds: indexedPageDrafts * 1_000)
        Benchmark.check("List Person: count older, indexed", nanoseconds: counted * 1_000)
        Benchmark.check("List Person: lookup by name, indexed", nanoseconds: indexedLookup * 1_000)
        Benchmark.check("List Person: save one row, file", nanoseconds: commit * 1_000, tolerance: 0.8)
        Benchmark.check("List Person: save one row with the page's index, file", nanoseconds: commitIndexed * 1_000, tolerance: 0.8)
        #expect(sink > 0)
    }

    // MARK: Watching

    /// Times a list a view keeps, `Database.Records`, over 10,000 notes in memory showing the first 50 by title, as a
    /// user types into one note:
    /// - reading it again with nothing changed;
    /// - a keystroke in a shown note's body, which no list reads: the draft, then the read, which reads that note alone;
    /// - a keystroke in its title, which the list sorts by: the draft, then the read, which runs the page again;
    /// - the draft alone, in a table a list reads and in one no list reads, for the cost of telling the list.
    @Test func watchNotes() throws {
        let count: Int = 10_000
        let database: Database = try Database()
        let seeding: Database.Context = Database.Context(database)
        for index: Int in 0..<count { seeding.insert(Note(id: "n\(index)", title: "Note \(100_000 + index)")) }
        try seeding.save()
        let context: Database.Context = Database.Context(database)
        let notes: Database.Records<Note> = Database.Records(in: context, sortedBy: [SortDescriptor(\Note.title)], batchSize: 50)
        var sink: Int = 0
        let first: Double = nanoseconds(20) {
            sink &+= Database.Records<Note>(in: context, sortedBy: [SortDescriptor(\Note.title)], batchSize: 50).wrappedValue.count
        }
        sink &+= notes.wrappedValue.count
        let unchanged: Double = nanoseconds(1_000) { sink &+= notes.wrappedValue.count }
        var typed: Note = Note(id: "n3", title: "Note 100003")
        var keystrokes: Int = 0
        let body: Double = nanoseconds(1_000) {
            keystrokes += 1
            typed.body = "Body \(keystrokes)"
            context.insert(typed)
            sink &+= notes.wrappedValue.count
        }
        let title: Double = nanoseconds(200) {
            keystrokes += 1
            typed.title = "Note 100003 \(keystrokes)"
            context.insert(typed)
            sink &+= notes.wrappedValue.count
        }
        let watchedDraft: Double = nanoseconds(1_000) {
            keystrokes += 1
            typed.title = "Note 100003 \(keystrokes)"
            context.insert(typed)
        }
        let unwatched: Database.Context = Database.Context(database)
        let unwatchedDraft: Double = nanoseconds(1_000) {
            keystrokes += 1
            typed.title = "Note 100003 \(keystrokes)"
            unwatched.insert(typed)
        }
        print("""
            Watch Notes, \(count) rows in memory, the first 50 by title, best of 5
              First read                     \(Int((first / 1_000).rounded())) µs
              Read with nothing changed      \(Int(unchanged.rounded())) ns
              Keystroke in a body, then read \(Int((body / 1_000).rounded())) µs
              Keystroke in a title, then read \(Int((title / 1_000).rounded())) µs
              The keystroke's draft alone    \(Int((watchedDraft / 1_000).rounded())) µs a list reads its table, \(Int((unwatchedDraft / 1_000).rounded())) µs none does
            """)
        Benchmark.check("Watch Notes: first read", nanoseconds: first)
        Benchmark.check("Watch Notes: read with nothing changed", nanoseconds: unchanged)
        Benchmark.check("Watch Notes: keystroke in a body, then read", nanoseconds: body)
        Benchmark.check("Watch Notes: keystroke in a title, then read", nanoseconds: title)
        Benchmark.check("Watch Notes: draft in a watched table", nanoseconds: watchedDraft)
        Benchmark.check("Watch Notes: draft in an unwatched table", nanoseconds: unwatchedDraft)
        #expect(sink > 0)
    }

    // MARK: Overheads

    /// `@Asset` on a 1,000-row file, each row with its own 1 KiB file:
    /// - opening the file, which reads every row's top-level strings for the files still named, per row, beside
    ///   opening the same rows with no files;
    /// - saving one row with new bytes, which copies its file into the folder;
    /// - the first page of 50, each asset's name resolved to its file's URL.
    @Test func assetPages() throws {
        struct Page: Codable, Identifiable {
            var id: Int
            var title: String
            @Asset var scan: Data? = nil
        }
        struct Plain: Codable, Identifiable {
            var id: Int
            var title: String
        }
        let count: Int = 1_000
        let folder: URL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pages: URL = folder.appending(path: "Pages.sqlite")
        let plain: URL = folder.appending(path: "Plain.sqlite")
        func bytes(_ seed: Int) -> Data {
            withUnsafeBytes(of: seed) { (raw: UnsafeRawBufferPointer) -> Data in Data(repeating: UInt8(truncatingIfNeeded: seed), count: 1_016) + Data(raw) }
        }
        do {
            let database: Database = try Database(at: pages)
            for index: Int in 0..<count { database.mainContext.insert(Page(id: index, title: "Page \(index)", scan: bytes(index))) }
            try database.mainContext.save()
            try database.close()
            let other: Database = try Database(at: plain)
            for index: Int in 0..<count { other.mainContext.insert(Plain(id: index, title: "Page \(index)")) }
            try other.mainContext.save()
            try other.close()
        }

        let open: Double = try Benchmark.nanoseconds(20) { try Database(at: pages).close() }
        let openPlain: Double = try Benchmark.nanoseconds(20) { try Database(at: plain).close() }
        let database: Database = try Database(at: pages)
        var seed: Int = count
        let save: Double = try Benchmark.nanoseconds(50) {
            seed += 1
            database.mainContext.insert(Page(id: 0, title: "Page 0", scan: bytes(seed)))
            try database.mainContext.save()
        }
        var sink: Int = 0
        let page: Double = try Benchmark.nanoseconds(100) {
            sink &+= try database.mainContext.fetch(Page.self, sortedBy: [SortDescriptor(\Page.id)], limit: 50).count
        }

        print("""
            Asset Pages (\(count) rows, 1 KiB each)
              Open, per row          \(Int((open / Double(count)).rounded())) ns, with no files \(Int((openPlain / Double(count)).rounded())) ns
              Save one new file      \(Int((save / 1_000).rounded())) µs
              First page of 50       \(Int((page / 1_000).rounded())) µs
            """)
        Benchmark.check("Asset Pages: open, per row", nanoseconds: open / Double(count), tolerance: 0.8)
        Benchmark.check("Asset Pages: save one new file", nanoseconds: save, tolerance: 0.8)
        Benchmark.check("Asset Pages: first page of 50", nanoseconds: page)
        #expect(sink > 0)
    }

    /// Relationships on a file of shelves holding 10 books each, at 100, 1,000 and 10,000 shelves, so a time that
    /// grows with every reference in the file shows as the larger size costing more per query:
    /// - linking one book to a shelf and saving;
    /// - a shelf's 10 books, and their count, and that count for each of up to 1,000 fetched shelves, which reads
    ///   `$books` through the closure that captures its holder;
    /// - shelves whose books include one titled a value, and books on a given shelf, by predicate;
    /// - deleting a shelf whose 10 books cascade, and letting go of a book's only tag under `.deleteOrphans`, each
    ///   saved.
    @Test func relationships() throws {
        typealias Shelf = ReferencesTests.Shelf
        typealias Book = ReferencesTests.Book
        typealias Tag = ReferencesTests.Tag
        var lines: [String] = []
        for shelves: Int in [100, 1_000, 10_000] {
            let folder: URL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let database: Database = try Database(at: folder.appending(path: "Shelves.sqlite"))
            let context: Database.Context = database.mainContext
            for shelf: Int in 0..<shelves {
                for book: Int in 0..<10 {
                    var value: Book = Book(id: "b\(shelf)-\(book)")
                    value.title = "Title \(shelf)-\(book)"
                    try context.insert(value, into: Shelf(id: "s\(shelf)").books)
                }
            }
            // Shelves to delete and tagged books to untag, 5 rounds of 20 each, as `Benchmark.nanoseconds` runs.
            for doomed: Int in 0..<100 {
                for book: Int in 0..<10 { try context.insert(Book(id: "d\(doomed)-\(book)"), into: Shelf(id: "d\(doomed)").books) }
                try context.insert(Tag(id: "t\(doomed)"), into: Book(id: "tagged\(doomed)").tags)
            }
            try context.save()
            let shelf: Shelf = Shelf(id: "s7")
            var sink: Int = 0
            var next: Int = 0
            let link: Double = try Benchmark.nanoseconds(20) {
                next += 1
                try context.insert(Book(id: "new\(next)"), into: shelf.books)
                try context.save()
            }
            let fetch: Double = try Benchmark.nanoseconds(200) { sink &+= try context.fetch(shelf.books).count }
            let count: Double = try Benchmark.nanoseconds(200) { sink &+= try context.fetchCount(shelf.books) }
            let fetched: [Shelf] = try context.fetch(Shelf.self, where: #Predicate { $0.id.starts(with: "s") }, limit: 1_000)
            let eachCount: Double = try Benchmark.nanoseconds(1) {
                for shelf: Shelf in fetched { sink &+= try context.fetchCount(shelf.books) }
            } / Double(fetched.count)
            let title: String = "Title 3-4"
            let byTitle: Double = try Benchmark.nanoseconds(20) {
                sink &+= try context.fetch(Shelf.self, where: #Predicate { $0.books.contains { $0.title == title } }).count
            }
            let onShelf: Double = try Benchmark.nanoseconds(20) {
                sink &+= try context.fetchCount(Book.self, where: #Predicate { $0.shelf == shelf })
            }
            next = 0
            let cascade: Double = try Benchmark.nanoseconds(20) {
                context.delete(Shelf.self, id: "d\(next)")
                try context.save()
                next += 1
            }
            next = 0
            let orphan: Double = try Benchmark.nanoseconds(20) {
                try context.remove(Tag(id: "t\(next)"), from: Book(id: "tagged\(next)").tags)
                try context.save()
                next += 1
            }
            #expect(try context.fetch(Book.self, id: "d99-9") == nil && context.fetch(Tag.self, id: "t99") == nil)
            #expect(sink > 0)
            let µs: (Double) -> Int = { (nanoseconds: Double) -> Int in Int((nanoseconds / 1_000).rounded()) }
            lines.append("""
                  \(shelves) shelves: link \(µs(link)) µs, fetch 10 \(µs(fetch)) µs, count \(µs(count)) µs, \
                count per fetched shelf \(µs(eachCount)) µs, shelves by a book's title \(µs(byTitle)) µs, \
                books on a shelf \(µs(onShelf)) µs, cascade 10 \(µs(cascade)) µs, orphan \(µs(orphan)) µs
                """)
            Benchmark.check("Relationships \(shelves): link one and save", nanoseconds: link, tolerance: 0.8)
            Benchmark.check("Relationships \(shelves): fetch a shelf's books", nanoseconds: fetch)
            Benchmark.check("Relationships \(shelves): count a shelf's books", nanoseconds: count)
            Benchmark.check("Relationships \(shelves): count per fetched shelf", nanoseconds: eachCount)
            Benchmark.check("Relationships \(shelves): shelves by a book's title", nanoseconds: byTitle)
            Benchmark.check("Relationships \(shelves): books on a shelf", nanoseconds: onShelf)
            Benchmark.check("Relationships \(shelves): delete a shelf, cascading to 10 books", nanoseconds: cascade, tolerance: 0.8)
            Benchmark.check("Relationships \(shelves): let go of an orphan", nanoseconds: orphan, tolerance: 0.8)
        }
        print("Relationships\n" + lines.joined(separator: "\n"))
    }

    /// Downloading 1,000 references, against 1,000 books of the same size on the wire, per row: a reference is a
    /// synced row like any other, so it should cost about what a book does.
    @Test func relationshipDownloads() async throws {
        typealias Book = ReferencesTests.Book
        typealias Shelf = ReferencesTests.Shelf
        let count: Int = 1_000
        let encoder: JSONEncoder = JSONEncoder()
        var times: [String: Double] = [:]
        for kind: String in ["books", "references"] {
            var best: Double = .infinity
            for _ in 0..<3 {
                let server: TestServer = TestServer()
                for index: Int in 0..<count {
                    let book: Book = Book(id: "b\(index)")
                    if kind == "books" {
                        server.write(String(decoding: try encoder.encode(book), as: UTF8.self), id: book.id, type: Database.tableName(for: Book.self))
                    } else {
                        let reference: Relationship.Reference = Relationship.Reference(
                            source: Shelf(id: "s\(index / 10)").$books.address.source, target: book.$shelf.address.source
                        )
                        server.write(String(decoding: try encoder.encode(reference), as: UTF8.self), id: reference.id.uuidString,
                                     type: Database.tableName(for: Relationship.Reference.self))
                    }
                }
                let device: TestDevice = try TestDevice(server)
                let elapsed: Duration = try await ContinuousClock().measure { try await device.pull() }
                best = min(best, Benchmark.nanoseconds(elapsed) / Double(count))
            }
            times[kind] = best
        }
        let books: Double = times["books", default: 0], references: Double = times["references", default: 0]
        print("Relationship downloads, per row: book \(Int(books.rounded())) ns, reference \(Int(references.rounded())) ns")
        Benchmark.check("Relationship downloads: a book", nanoseconds: books)
        Benchmark.check("Relationship downloads: a reference", nanoseconds: references)
    }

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
        let intKey: Double = nanoseconds(iterations) {
            if case .number(let text) = JSONRepresentation(1_042) { sink &+= text.utf8.count }
        }
        let stringKey: Double = nanoseconds(iterations) {
            if case .string(let text) = JSONRepresentation("record-1042") { sink &+= text.utf8.count }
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
        Benchmark.check("Overheads: empty transaction", nanoseconds: transaction)
        Benchmark.check("Overheads: key from a UUID id", nanoseconds: uuidFast)
        Benchmark.check("Overheads: key from an Int id", nanoseconds: intFast)
        Benchmark.check("Overheads: key from a String id", nanoseconds: stringFast)
        #expect(sink > 0)
    }

    // MARK: Measuring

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
        Benchmark.check("\(name) JSONBEncoder", nanoseconds: encodeJSONB)
        Benchmark.check("\(name) JSONBDecoder", nanoseconds: decodeJSONB)
        #expect(sink > 0)
    }

    /// The best of five runs, in nanoseconds per iteration.
    private func nanoseconds(_ iterations: Int, _ body: () throws -> Void) rethrows -> Double {
        try Benchmark.nanoseconds(iterations, body)
    }

    /// How many times slower `time` is than `baseline`, such as "2.4×".
    private func ratio(_ time: Double, _ baseline: Double) -> String {
        "\((time / baseline * 10).rounded() / 10)×"
    }
}
