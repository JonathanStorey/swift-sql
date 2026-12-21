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

/// A context's list fetch: its drafts and its container's rows filtered, sorted and limited together in one query.
/// Each result is checked against Swift, from a second context holding the same drafts: its fetches by id, filtered
/// by `Predicate.evaluate` and sorted by `sorted(using:)`.
@Suite struct ListFetchTests {
    /// Checks that `context` lists, by `predicate`, `sort` and `limit`, exactly the items Swift gives from `twin`'s
    /// fetches by id of `ids`: in the same order when sorted, otherwise as the same set, or any of them up to `limit`.
    static func check(
        _ context: Database.Context, against twin: Database.Context, ids: ClosedRange<Int>, where predicate: Predicate<Item>? = nil,
        sortedBy sort: [SortDescriptor<Item>] = [], limit: Int? = nil, sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let listed: [Int] = try context.fetch(Item.self, where: predicate, sortedBy: sort, limit: limit).map(\.id)
        var shown: [Item] = try ids.compactMap { (id: Int) throws -> Item? in try twin.fetch(Item.self, id: id) }
        if let predicate { shown = shown.filter { (item: Item) -> Bool in (try? predicate.evaluate(item)) ?? false } }
        let all: [Int] = (sort.isEmpty ? shown : shown.sorted(using: sort + [SortDescriptor(\Item.id)])).map(\.id)
        let expected: [Int] = limit.map { (limit: Int) -> [Int] in Array(all.prefix(limit)) } ?? all
        // A count is of every value the predicate selects, whatever the sort and limit.
        #expect(try context.fetchCount(Item.self, where: predicate) == shown.count, sourceLocation: sourceLocation)
        if !sort.isEmpty {
            #expect(listed == expected, sourceLocation: sourceLocation)
        } else if limit == nil {
            #expect(Set(listed) == Set(expected) && listed.count == expected.count, sourceLocation: sourceLocation)
        } else {
            #expect(listed.count == expected.count && Set(listed).isSubset(of: Set(all)), sourceLocation: sourceLocation)
        }
    }

    /// Runs `change` on both contexts, so they hold the same drafts.
    static func both(_ context: Database.Context, _ twin: Database.Context, _ change: (Database.Context) -> Void) {
        change(context)
        change(twin)
    }

    /// Lists ``PredicateTests/items`` in `database` under drafts that edit, delete, insert, and insert then delete,
    /// then again once the drafts are saved.
    static func listsDraftsAndSavedRowsTogether(_ database: Database) throws {
        let seeding: Database.Context = Database.Context(database)
        for item: Item in PredicateTests.items { seeding.insert(item) }
        try seeding.save()
        let context: Database.Context = Database.Context(database)
        let twin: Database.Context = Database.Context(database)
        var edited: Item = PredicateTests.items[1]
        edited.title = "Zed"
        edited.rank = 9
        var added: Item = PredicateTests.items[0]
        added.id = 6
        added.title = "Alpha"
        added.rank = 4
        var gone: Item = added
        gone.id = 7
        both(context, twin) { (context: Database.Context) -> Void in
            context.insert(edited)
            context.delete(Item.self, id: 3)
            context.insert(added)
            context.insert(gone)
            context.delete(Item.self, id: 7)
        }

        // The draft hides the row it edits, and the deletion the row it deletes.
        #expect(try context.fetch(Item.self, where: #Predicate<Item> { $0.title == "cafe\u{301}" }).isEmpty)
        #expect(try context.fetch(Item.self, where: #Predicate<Item> { $0.rank == 0 }).isEmpty)
        #expect(try context.fetch(Item.self, where: #Predicate<Item> { $0.rank == 9 }).map(\.title) == ["Zed"])
        #expect(try context.fetch(Item.self, limit: 0).isEmpty)

        for _ in 0..<2 {
            try check(context, against: twin, ids: 1...7)
            try check(context, against: twin, ids: 1...7, where: #Predicate<Item> { $0.rank > 2 })
            try check(context, against: twin, ids: 1...7, sortedBy: [SortDescriptor(\Item.title)])
            try check(context, against: twin, ids: 1...7, sortedBy: [SortDescriptor(\Item.rank, order: .reverse)], limit: 2)
            try check(context, against: twin, ids: 1...7, where: #Predicate<Item> { !$0.isDone }, sortedBy: [SortDescriptor(\Item.score)], limit: 3)
            try check(context, against: twin, ids: 1...7, where: #Predicate<Item> { $0.tags.contains("a") }, sortedBy: [SortDescriptor(\Item.title, order: .reverse)])
            try check(context, against: twin, ids: 1...7, limit: 3)
            try check(context, against: twin, ids: 1...7, sortedBy: [SortDescriptor(\Item.rank), SortDescriptor(\Item.price, order: .reverse)], limit: 10)
            // Saved, the drafts are the container's rows, and the twin's drafts change nothing.
            try context.save()
        }
    }

    @Test func listsTheSameThroughIndexes() throws {
        // Indexes on the very terms a fetch spells, so SQLite answers through them, which must change no result.
        let database: Database = try Database()
        let terms: [String] = [
            SortDescriptor(\Item.title).sql(on: Database.Connection.document)!,
            SortDescriptor(\Item.rank).sql(on: Database.Connection.document)!,
        ]
        // The table, made by the items' first write, which writing them again leaves as it is.
        let seeding: Database.Context = Database.Context(database)
        for item: Item in PredicateTests.items { seeding.insert(item) }
        try seeding.save()
        database.connection.withLock { (connection: inout Database.Connection) -> Void in
            for (index, term): (Int, String) in terms.enumerated() {
                #expect(sqlite3_exec(connection.handle, #"CREATE INDEX "Item.\#(index)" ON "Item" (\#(term))"#, nil, nil, nil) == SQLITE_OK)
            }
        }
        try ListFetchTests.listsDraftsAndSavedRowsTogether(database)
    }

    @Test func aShapeFetchedTwiceGetsTheIndexItReadsThrough() throws {
        let database: Database = try PredicateTests.database()
        let context: Database.Context = Database.Context(database)
        let document: String = Database.Connection.document
        /// The names of the indexes fetches built on the items' table.
        func built() -> [String] {
            database.connection.withLock { (connection: inout Database.Connection) -> [String] in
                var statement: OpaquePointer? = nil
                sqlite3_prepare_v2(connection.handle, #"SELECT name FROM sqlite_schema WHERE tbl_name = 'Item' AND name LIKE 'Item(%'"#, -1, &statement, nil)
                defer { sqlite3_finalize(statement) }
                var names: [String] = []
                while sqlite3_step(statement) == SQLITE_ROW { names.append(String(cString: sqlite3_column_text(statement, 0))) }
                return names
            }
        }
        /// How SQLite reads the container's rows for a fetch of this shape, as the fetch spells its query: each step
        /// of its plan, such as `SEARCH shown USING INDEX …`.
        func plan(_ predicate: Predicate<Item>?, _ sort: [SortDescriptor<Item>]) throws -> [String] {
            let condition: String = try predicate.map { (predicate: Predicate<Item>) throws -> String in
                " AND " + (try PredicateSQL(predicate, on: document).condition)
            } ?? ""
            let order: String = sort.isEmpty ? "" : " ORDER BY " + sort.map { (descriptor: SortDescriptor<Item>) -> String in descriptor.sql(on: document)! }.joined(separator: ", ") + ", id LIMIT 2"
            let sql: String = #"EXPLAIN QUERY PLAN SELECT \#(document) FROM "Item" AS shown WHERE \#(document) IS NOT NULL AND \#(document) != x'00'"# + condition + order
            return database.connection.withLock { (connection: inout Database.Connection) -> [String] in
                var statement: OpaquePointer? = nil
                sqlite3_prepare_v2(connection.handle, sql, -1, &statement, nil)
                defer { sqlite3_finalize(statement) }
                var steps: [String] = []
                while sqlite3_step(statement) == SQLITE_ROW { steps.append(String(cString: sqlite3_column_text(statement, 3))) }
                return steps
            }
        }
        /// Fetches the shape twice, checking that neither fetch builds anything and the next commit builds one index, in
        /// place of another when `replacing`, that both list the same, and that the shape reads through an index,
        /// without a sort of its own.
        func twice(_ predicate: Predicate<Item>?, _ sort: [SortDescriptor<Item>], replacing: Bool = false, sourceLocation: SourceLocation = #_sourceLocation) throws {
            let before: Int = built().count - (replacing ? 1 : 0)
            let first: [Int] = try context.fetch(Item.self, where: predicate, sortedBy: sort, limit: sort.isEmpty ? nil : 2).map(\.id)
            #expect(built().count == before + (replacing ? 1 : 0), sourceLocation: sourceLocation)
            let second: [Int] = try context.fetch(Item.self, where: predicate, sortedBy: sort, limit: sort.isEmpty ? nil : 2).map(\.id)
            #expect(built().count == before + (replacing ? 1 : 0), sourceLocation: sourceLocation)
            try database.commit()
            #expect(built().count == before + 1, sourceLocation: sourceLocation)
            #expect(sort.isEmpty ? Set(second) == Set(first) : second == first, sourceLocation: sourceLocation)
            let steps: [String] = try plan(predicate, sort)
            #expect(steps.contains { (step: String) -> Bool in step.contains("USING INDEX Item(") }, "\(steps)", sourceLocation: sourceLocation)
            #expect(!steps.contains { (step: String) -> Bool in step.contains("TEMP B-TREE") }, "\(steps)", sourceLocation: sourceLocation)
        }

        let title: String = "Plan"
        // A page of the open items by title: their test, then the sort and the id that breaks its ties.
        try twice(#Predicate<Item> { $0.isDone == false }, [SortDescriptor(\Item.title)])
        // A shape whose columns begin the page's index, which serves it: no index of its own.
        for _ in 0..<2 { _ = try context.fetch(Item.self, where: #Predicate<Item> { $0.isDone == false }) }
        try database.commit()
        #expect(built().count == 1)
        #expect(try plan(#Predicate<Item> { $0.isDone == false }, []).contains { (step: String) -> Bool in step.contains("USING INDEX Item(") })
        // A lookup of text, compared as Swift compares it, through the index's collation.
        try twice(#Predicate<Item> { $0.title == title }, [])
        // Structural comparison alone scans. A selective scalar term can still use its index.
        let tags = ["café"]
        let scan = try plan(#Predicate<Item> { $0.tags == tags }, [])
        #expect(scan.contains { $0.contains("SCAN shown") })
        let search = try plan(#Predicate<Item> { $0.title == title && $0.tags == tags }, [])
        #expect(search.contains { $0.contains("SEARCH shown USING INDEX") })
        // A range, a stored Bool tested alone, and the constant on the left.
        try twice(#Predicate<Item> { 1 < $0.rank && $0.isDone }, [])
        // A sort alone, in reverse.
        try twice(nil, [SortDescriptor(\Item.rank, order: .reverse)])
        // Sorts alone up to the cap: a date, optional text, a Decimal's exact text, and text in reverse.
        let more: [[SortDescriptor<Item>]] = [
            [SortDescriptor(\Item.due)], [SortDescriptor(\Item.subtitle)], [SortDescriptor(\Item.price)], [SortDescriptor(\Item.title, order: .reverse)],
        ]
        for sort: [SortDescriptor<Item>] in more.prefix(Database.indexesPerTable - 4) { try twice(nil, sort) }
        #expect(built().count == Database.indexesPerTable)

        // Past the cap, while every index serves a shape asked for in this launch, a shape reads without one.
        let byScore: [SortDescriptor<Item>] = [SortDescriptor(\Item.score)]
        for _ in 0..<2 { _ = try context.fetch(Item.self, sortedBy: byScore, limit: 2) }
        try database.commit()
        #expect(built().count == Database.indexesPerTable)
        #expect(!built().contains { (name: String) -> Bool in name.contains("score") })

        // A later launch, which has asked for nothing yet, asks for the page's shape once, then the new shape twice:
        // an index no fetch asked for in this launch gives way, never the page's.
        database.indexes.withLock { (requests: inout Database.IndexRequests) -> Void in requests = (asked: [:], wanted: [:]) }
        let page: [String] = built().filter { (name: String) -> Bool in name.contains("title") && name.contains("isDone") }
        _ = try context.fetch(Item.self, where: #Predicate<Item> { $0.isDone == false }, sortedBy: [SortDescriptor(\Item.title)], limit: 2)
        try twice(nil, byScore, replacing: true)
        #expect(built().count == Database.indexesPerTable)
        #expect(built().contains { (name: String) -> Bool in name.contains("score") })
        #expect(page.count == 1 && built().contains(page[0]))
        // A fetch with nothing to search reads every row, and asks for nothing.
        for _ in 0..<2 { _ = try context.fetch(Item.self, where: #Predicate<Item> { $0.tags.contains("a") }) }
        try database.commit()
        #expect(built().count == Database.indexesPerTable)
    }

    @Test func aFileOpenedUnderAnotherCollationVersionRebuildsItsTextIndexes() throws {
        let path: String = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).sqlite").path(percentEncoded: false)
        defer {
            for suffix: String in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
        }
        /// The file's `user_version`, which holds the collation version its text indexes were built under.
        func version(of database: Database) -> Int32 {
            database.connection.withLock { (connection: inout Database.Connection) -> Int32 in
                var statement: OpaquePointer? = nil
                sqlite3_prepare_v2(connection.handle, "PRAGMA user_version", -1, &statement, nil)
                defer { sqlite3_finalize(statement) }
                return sqlite3_step(statement) == SQLITE_ROW ? sqlite3_column_int(statement, 0) : -1
            }
        }
        /// How many indexes fetches built on the items' table.
        func indexes(of database: Database) -> Int {
            database.connection.withLock { (connection: inout Database.Connection) -> Int in
                var statement: OpaquePointer? = nil
                sqlite3_prepare_v2(connection.handle, #"SELECT count(*) FROM sqlite_schema WHERE tbl_name = 'Item' AND name LIKE 'Item(%'"#, -1, &statement, nil)
                defer { sqlite3_finalize(statement) }
                return sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int64(statement, 0)) : -1
            }
        }
        let byTitle: [SortDescriptor<Item>] = [SortDescriptor(\Item.title)]
        var listed: [Int] = []
        do {
            // A new file is stamped as it opens, and gets an index on text from a fetch repeated.
            let database: Database = try Database(at: URL(filePath: path))
            #expect(version(of: database) == Database.collationVersion)
            let seeding: Database.Context = Database.Context(database)
            for item: Item in PredicateTests.items { seeding.insert(item) }
            try seeding.save()
            let context: Database.Context = Database.Context(database)
            for _ in 0..<2 { listed = try context.fetch(Item.self, sortedBy: byTitle).map(\.id) }
            try database.commit()
            // On Apple platforms the title's default sort is localized, so this is a LOCALIZED_STANDARD index there.
            #expect(indexes(of: database) == 1)
            // As an OS update or another locale leaves it: built under another version.
            database.connection.withLock { (connection: inout Database.Connection) -> Void in
                #expect(sqlite3_exec(connection.handle, "PRAGMA user_version = 7", nil, nil, nil) == SQLITE_OK)
            }
        }
        // Opened again, its text indexes are rebuilt and the file stamped with this version; it lists as before.
        let reopened: Database = try Database(at: URL(filePath: path))
        #expect(version(of: reopened) == Database.collationVersion)
        #expect(indexes(of: reopened) == 1)
        #expect(try Database.Context(reopened).fetch(Item.self, sortedBy: byTitle).map(\.id) == listed)
        // The rebuilt index is well formed for the collation as it orders now.
        reopened.connection.withLock { (connection: inout Database.Connection) -> Void in
            var statement: OpaquePointer? = nil
            sqlite3_prepare_v2(connection.handle, "PRAGMA integrity_check", -1, &statement, nil)
            defer { sqlite3_finalize(statement) }
            #expect(sqlite3_step(statement) == SQLITE_ROW && String(cString: sqlite3_column_text(statement, 0)) == "ok")
        }
    }

    @Test func listsDraftsAndSavedRowsInMemory() throws {
        try ListFetchTests.listsDraftsAndSavedRowsTogether(try Database())
    }

    @Test func listsDraftsAndSavedRowsInAFile() throws {
        try ReadingTests.onDisk { (database: Database) throws -> Void in try ListFetchTests.listsDraftsAndSavedRowsTogether(database) }
    }

    @Test func draftsKeepTheirOwnFilterAndSortValues() throws {
        let database: Database = try PredicateTests.database()
        let context: Database.Context = Database.Context(database)
        let twin: Database.Context = Database.Context(database)
        var mine: Item = PredicateTests.items[0]
        mine.title = "Mine"
        ListFetchTests.both(context, twin) { (context: Database.Context) -> Void in
            context.insert(mine)
            context.delete(Item.self, id: 5)
        }
        // Read once, so the context has brought its drafts up to date for this commit.
        #expect(try context.fetch(Item.self, where: #Predicate<Item> { $0.rank > 10 }).isEmpty)

        // The container moves under both drafts: item 1's rank, which the draft did not change, and item 5's title,
        // which the deletion here conflicts with.
        var theirs: Item = PredicateTests.items[0]
        theirs.rank = 50
        var renamed: Item = PredicateTests.items[4]
        renamed.title = "Renamed"
        let other: Database.Context = Database.Context(database)
        other.insert(theirs)
        other.insert(renamed)
        try other.save()
        // The draft keeps its own rank until save.
        let listed: [Item] = try context.fetch(Item.self, where: #Predicate<Item> { $0.rank > 10 })
        #expect(listed.isEmpty)
        try ListFetchTests.check(context, against: twin, ids: 1...5)
        try ListFetchTests.check(context, against: twin, ids: 1...5, sortedBy: [SortDescriptor(\Item.rank)])
        try ListFetchTests.check(context, against: twin, ids: 1...5, where: #Predicate<Item> { $0.title == "Renamed" })

        // Repeated queries see the same draft.
        try ListFetchTests.check(context, against: twin, ids: 1...5, sortedBy: [SortDescriptor(\Item.rank)])
        // And after another commit.
        other.delete(Item.self, id: 1)
        try other.save()
        try ListFetchTests.check(context, against: twin, ids: 1...5, sortedBy: [SortDescriptor(\Item.title)])
    }

    @Test func aMergeWaitingInTheContainerIsSettledInMemory() throws {
        // A download that reached a launch which had not registered its type, over an edit made here: the row waits
        // to merge, 3 → 5 here and 3 → 4 there, which the type sums to 6.
        let sync: SyncTests = SyncTests()
        let database: Database = try sync.synced()
        var local: SyncTests.Tally = sync.original
        local.title = "Ours"
        local.views.rawValue = 5
        try sync.edit(local, in: database)
        sync.forget(in: database)
        var server: SyncTests.Tally = sync.original
        server.views.rawValue = 4
        try sync.download(server, tag: 2, in: database)
        #expect(try sync.stored(in: database)?.needsMerge == true)

        let context: Database.Context = Database.Context(database)
        let merged: SyncTests.Tally = SyncTests.Tally(id: 1, title: "Ours", views: SyncTests.Tally.Views(rawValue: 6))
        #expect(try context.fetch(SyncTests.Tally.self) == [merged])
        #expect(try context.fetch(SyncTests.Tally.self, where: #Predicate<SyncTests.Tally> { $0.views.rawValue == 6 }) == [merged])
        #expect(try context.fetch(SyncTests.Tally.self, where: #Predicate<SyncTests.Tally> { $0.views.rawValue == 5 }).isEmpty)
        // Settled in memory only: the container still waits, as a fetch by id leaves it.
        #expect(try sync.stored(in: database)?.needsMerge == true)
        #expect(try context.fetch(SyncTests.Tally.self, id: 1) == merged)
        #expect(try context.fetchCount(SyncTests.Tally.self) == 1)
        #expect(try context.drafts.fetch(id: sync.key, in: sync.table) == nil)
        #expect(try sync.stored(in: database)?.needsMerge == true)

        // First write checks out the resolved 6. The draft masks the cached merge until rollback.
        var edited = merged
        edited.views.rawValue += 1
        context.insert(edited)
        let draft = try #require(try context.drafts.fetch(id: sync.key, in: sync.table))
        #expect(try JSONBDecoder().decode(SyncTests.Tally.self, from: #require(draft.base)) == merged)
        #expect(try context.fetch(SyncTests.Tally.self) == [edited])
        #expect(try context.fetchCount(SyncTests.Tally.self, where: #Predicate { $0.views.rawValue == 6 }) == 0)
        context.rollback()
        #expect(try context.fetch(SyncTests.Tally.self) == [merged])

        // The writer settles the pending merge exactly once when the type becomes known.
        try database.register(SyncTests.Tally.self)
        #expect(try sync.stored(in: database)?.needsMerge == false)
        #expect(try context.fetch(SyncTests.Tally.self) == [merged])
    }

    @Test func whatSQLiteCannotRunIsRefused() throws {
        let context: Database.Context = Database.Context(try PredicateTests.database())
        #expect(throws: DatabaseError.self) { try context.fetch(Item.self, where: #Predicate<Item> { $0.titleLength > 2 }) }
        #expect(throws: DatabaseError.self) { try context.fetch(Item.self, sortedBy: [SortDescriptor(\Item.kind)]) }
        #expect(throws: DatabaseError.self) { try context.fetch(Item.self, sortedBy: [SortDescriptor(\Item.titleLength)]) }
    }

    // MARK: Edge cases

    @Test func aNegativeLimitIsRefusedBeforeAnythingIsRead() throws {
        let context: Database.Context = Database.Context(try PredicateTests.database())
        #expect(throws: DatabaseError.self) { try context.fetch(Item.self, limit: -1) }
        #expect(try context.fetch(Item.self, limit: 0).isEmpty)
        #expect(try context.fetch(Item.self, limit: 1).count == 1)
    }

    @Test func aConstantListBindsOnceForEveryArm() throws {
        // Every source at once: tally 1 waits in the container to merge (3 to 5 here, 3 to 4 there, so 6), tallies 2
        // and 3 are the container's, a draft replaces 3, and a new draft adds 4.
        let sync: SyncTests = SyncTests()
        let database: Database = try sync.synced()
        var local: SyncTests.Tally = sync.original
        local.views.rawValue = 5
        try sync.edit(local, in: database)
        sync.forget(in: database)
        var server: SyncTests.Tally = sync.original
        server.views.rawValue = 4
        try sync.download(server, tag: 2, in: database)
        try sync.download(SyncTests.Tally(id: 2, title: "Two", views: SyncTests.Tally.Views(rawValue: 9)), tag: 1, in: database)
        try sync.download(SyncTests.Tally(id: 3, title: "Three", views: SyncTests.Tally.Views(rawValue: 3)), tag: 1, in: database)
        let context: Database.Context = Database.Context(database)
        context.insert(SyncTests.Tally(id: 3, title: "Three", views: SyncTests.Tally.Views(rawValue: 7)))
        context.insert(SyncTests.Tally(id: 4, title: "Four", views: SyncTests.Tally.Views(rawValue: 3)))

        let wanted: [Int] = [3, 6, 9]
        let byViews: Predicate<SyncTests.Tally> = #Predicate<SyncTests.Tally> { wanted.contains($0.views.rawValue) }
        let byTitle: [SortDescriptor<SyncTests.Tally>] = [SortDescriptor(\SyncTests.Tally.title)]
        // "Four" is the new draft, "Title" the merge settled in memory, "Two" the container's; the draft of 3 hides
        // the container's 3, whose 3 views would match.
        #expect(try context.fetch(SyncTests.Tally.self, where: byViews, sortedBy: byTitle).map(\.id) == [4, 1, 2])
        #expect(try context.fetch(SyncTests.Tally.self, where: byViews, sortedBy: byTitle, limit: 2).map(\.id) == [4, 1])
        #expect(try context.fetchCount(SyncTests.Tally.self, where: byViews) == 3)
        let titles: [String] = ["Two", "Three"]
        #expect(try context.fetch(SyncTests.Tally.self, where: #Predicate<SyncTests.Tally> { titles.contains($0.title) }, sortedBy: byTitle).map(\.id) == [3, 2])
    }

    @Test func aValueThatDoesNotDecodeIsSkippedButCounted() throws {
        let database: Database = try PredicateTests.database()
        // Another version of the app wrote item 6 with a title this one cannot read.
        let unreadable: Database.Row = Database.Row(
            id: .number("6"), schema: nil, modified: Date(), ours: try JSONBEncoder().encode(parsing: #"{"id":6,"title":7}"#)
        )
        try database.insert(unreadable, into: "Item")
        let context: Database.Context = Database.Context(database)
        // Listing decodes, so it skips the value; counting does not, so it counts every stored value.
        #expect(try context.fetch(Item.self).count == PredicateTests.items.count)
        #expect(try context.fetchCount(Item.self) == PredicateTests.items.count + 1)
        #expect(try context.fetch(Item.self, id: 6) == nil)
    }

    @Test func aRepeatedShapeIsIndexedByTheNextCommitNeverByItsFetch() throws {
        let database: Database = try PredicateTests.database()
        let context: Database.Context = Database.Context(database)
        let byTitle: [SortDescriptor<Item>] = [SortDescriptor(\Item.title)]
        /// How many indexes fetches built on the items' table.
        func built() -> Int {
            database.connection.withLock { (connection: inout Database.Connection) -> Int in
                var statement: OpaquePointer? = nil
                sqlite3_prepare_v2(connection.handle, #"SELECT count(*) FROM sqlite_schema WHERE tbl_name = 'Item' AND name LIKE 'Item(%'"#, -1, &statement, nil)
                defer { sqlite3_finalize(statement) }
                return sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int64(statement, 0)) : -1
            }
        }
        let first: [Int] = try context.fetch(Item.self, sortedBy: byTitle).map(\.id)
        // The shape's second fetch, while another thread holds the writer as a save does: it reads without waiting,
        // and builds nothing.
        let holding: DispatchSemaphore = DispatchSemaphore(value: 0)
        let release: DispatchSemaphore = DispatchSemaphore(value: 0)
        let finished: DispatchSemaphore = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            database.connection.withLock { (_: inout Database.Connection) -> Void in
                holding.signal()
                _ = release.wait(timeout: .now() + 5)
            }
            finished.signal()
        }
        #expect(holding.wait(timeout: .now() + 5) == .success)
        let second: [Int] = try context.fetch(Item.self, sortedBy: byTitle).map(\.id)
        release.signal()
        #expect(finished.wait(timeout: .now() + 5) == .success)
        #expect(second == first)
        // More fetches with the writer free still build nothing: a fetch never pays for an index.
        #expect(try context.fetch(Item.self, sortedBy: byTitle).map(\.id) == first)
        #expect(built() == 0)
        // The next commit builds it, and the fetch after reads through it.
        try database.commit()
        #expect(built() == 1)
        #expect(try context.fetch(Item.self, sortedBy: byTitle).map(\.id) == first)
    }

    @Test func aTypeWithOnlyDraftsListsWithoutItsTable() throws {
        // Nothing of Item was ever saved, so the container has no table for it: the drafts list alone.
        let context: Database.Context = Database.Context(try Database())
        #expect(try context.fetch(Item.self).isEmpty)
        #expect(try context.fetchCount(Item.self) == 0)
        for item: Item in PredicateTests.items { context.insert(item) }
        context.delete(Item.self, id: 2)
        let byRank: [SortDescriptor<Item>] = [SortDescriptor(\Item.rank)]
        #expect(try context.fetch(Item.self, sortedBy: byRank).map(\.id) == [3, 4, 1, 5])
        #expect(try context.fetch(Item.self, where: #Predicate<Item> { $0.rank > 0 }, sortedBy: byRank, limit: 2).map(\.id) == [4, 1])
        #expect(try context.fetchCount(Item.self, where: #Predicate<Item> { $0.rank > 0 }) == 3)
        // Rolled back, nothing is left to list.
        context.rollback()
        #expect(try context.fetch(Item.self).isEmpty)
    }

    /// A value whose sort key every row shares, so the order is the ids'.
    struct Tied<ID: Codable & Hashable & Sendable>: Codable, Identifiable, Equatable, Sendable {
        var id: ID
        var group: Int
    }

    @Test func tiesBreakByTheIdsStoredOrder() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        // Text is ordered by its UTF-8 bytes: capitals first, a decomposed é ("e" then a combining accent) before
        // anything beyond ASCII, unlike `String`'s order, which counts "e\u{301}" and "é" as equal.
        let words: [String] = ["b", "a", "é", "e\u{301}", "Z", "ä", "10", "9"]
        for word: String in words { context.insert(Tied(id: word, group: 0)) }
        let byGroup: [SortDescriptor<Tied<String>>] = [SortDescriptor(\Tied<String>.group)]
        let bytes: [String] = words.sorted { (lhs: String, rhs: String) -> Bool in Array(lhs.utf8).lexicographicallyPrecedes(Array(rhs.utf8)) }
        #expect(try context.fetch(Tied<String>.self, sortedBy: byGroup).map(\.id) == bytes)
        // A UUID is ordered by its 16 bytes, saved or drafted alike.
        let uuids: [UUID] = (0..<8).map { (_: Int) -> UUID in UUID() }
        for uuid: UUID in uuids.prefix(4) { context.insert(Tied(id: uuid, group: 0)) }
        try context.save()
        for uuid: UUID in uuids.suffix(4) { context.insert(Tied(id: uuid, group: 0)) }
        let inOrder: [UUID] = uuids.sorted { (lhs: UUID, rhs: UUID) -> Bool in
            withUnsafeBytes(of: lhs.uuid) { (left: UnsafeRawBufferPointer) -> Bool in
                withUnsafeBytes(of: rhs.uuid) { (right: UnsafeRawBufferPointer) -> Bool in left.lexicographicallyPrecedes(right) }
            }
        }
        #expect(try context.fetch(Tied<UUID>.self, sortedBy: [SortDescriptor(\Tied<UUID>.group)]).map(\.id) == inOrder)
        #expect(try context.fetch(Tied<String>.self, sortedBy: byGroup).map(\.id) == bytes)
    }

    /// A value whose id is two fields, kept as JSONB.
    struct Pair: Codable, Identifiable, Equatable, Sendable {
        struct Key: Codable, Hashable, Sendable {
            var shelf: Int
            var slot: String
        }

        var id: Key
        var name: String
    }

    @Test func compositeIdsListWithTheirDrafts() throws {
        let database: Database = try Database()
        let saving: Database.Context = Database.Context(database)
        let pairs: [Pair] = [
            Pair(id: Pair.Key(shelf: 1, slot: "a"), name: "One A"),
            Pair(id: Pair.Key(shelf: 1, slot: "b"), name: "One B"),
            Pair(id: Pair.Key(shelf: 2, slot: "a"), name: "Two A"),
        ]
        for pair: Pair in pairs { saving.insert(pair) }
        try saving.save()
        let context: Database.Context = Database.Context(database)
        var renamed: Pair = pairs[1]
        renamed.name = "Zed"
        context.insert(renamed)
        context.delete(Pair.self, id: pairs[2].id)
        let byName: [SortDescriptor<Pair>] = [SortDescriptor(\Pair.name)]
        #expect(try context.fetch(Pair.self, sortedBy: byName).map(\.name) == ["One A", "Zed"])
        #expect(try context.fetchCount(Pair.self) == 2)
        #expect(try context.fetch(Pair.self, where: #Predicate<Pair> { $0.id.shelf == 1 }, sortedBy: byName).map(\.name) == ["One A", "Zed"])
        #expect(try context.fetch(Pair.self, id: pairs[1].id) == renamed)
        try context.save()
        #expect(try Database.Context(database).fetch(Pair.self, sortedBy: byName) == [pairs[0], renamed])
    }
}

extension ListFetchTests {
    @Test func syncIndexesOnlyOnContainer() throws {
        let db = try Database()
        let context = db.mainContext
        context.insert(Note(id: "n1", title: "First"))
        try context.save()
        func strings(_ sql: String, column: Int32 = 0) throws -> [String] {
            try context.drafts.connection.withLock { connection in
                let statement = try connection.statement(sql)
                defer { sqlite3_reset(statement) }
                var result: [String] = []
                while sqlite3_step(statement) == SQLITE_ROW {
                    result.append(String(cString: sqlite3_column_text(statement, column)))
                }
                return result
            }
        }
        let filter = " WHERE type='index' AND tbl_name='Note' AND sql IS NOT NULL ORDER BY name"
        #expect(try strings("SELECT name FROM main.sqlite_schema" + filter).isEmpty)
        #expect(try strings("SELECT name FROM container.sqlite_schema" + filter) == ["Note.ready", "Note.sending", "Note.waiting"])
        let plan = "EXPLAIN QUERY PLAN SELECT * FROM container.Note WHERE ours IS NOT NULL AND failure IS NULL AND "
        let ready = try strings(plan + "base IS NULL ORDER BY modified LIMIT 400", column: 3).joined()
        let waiting = try strings(plan + "base IS NOT NULL", column: 3).joined()
        #expect(ready.contains("Note.ready"))
        #expect(!ready.contains("TEMP B-TREE"))
        #expect(waiting.contains("Note.waiting"))
    }
}
