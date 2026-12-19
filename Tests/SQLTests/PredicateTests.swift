import Foundation
@testable import SQL
import Testing
import Versioning

/// A value with a property of every kind a predicate reads.
struct Item: Codable, Equatable, Identifiable, Sendable {
    struct Stop: Codable, Equatable, Hashable, Sendable {
        var city: String
        var minutes: Int
    }

    struct Address: Codable, Equatable, Sendable {
        var city: String
        var zip: String?
    }

    /// `CaseIterable`, so a placeholder can hold a real case.
    enum Kind: String, Codable, CaseIterable, Sendable {
        case task, note
    }

    var id: Int
    var title: String
    var subtitle: String?
    var rank: Int
    var score: Double
    var price: Decimal
    var due: Date?
    var isDone: Bool
    var kind: Kind
    var owner: UUID
    var tags: [String]
    var labels: Set<String>
    var counts: [String: Int]
    var scores: [Int]
    var stops: [Stop]
    var address: Address?

    /// Computed, so no predicate can read it in SQL.
    var titleLength: Int { title.count }
}

/// Predicates and sorts run by SQLite, each checked against Swift: the rows SQL selects must be exactly the values
/// `Predicate.evaluate` accepts, and the order SQL sorts in exactly the order `sorted(using:)` gives.
@Suite struct PredicateTests {
    static let owners: [UUID] = [
        UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!,
        UUID(uuidString: "9B000000-0000-0000-0000-000000000000")!,
        UUID(uuidString: "A1000000-0000-0000-0000-000000000000")!,
    ]
    static let day: Date = Date(timeIntervalSinceReferenceDate: 1_000.5)
    /// Two prices a `Double` cannot tell apart, past 15 digits.
    static let big: Decimal = Decimal(string: "100000000000000000001")!
    static let bigger: Decimal = Decimal(string: "100000000000000000002")!

    /// Edge cases on purpose: an NFD "café" equal to the NFC one, text holding "\r\n", a nil subtitle, empty lists,
    /// negative numbers, and a `nil` address.
    static let items: [Item] = [
        Item(id: 1, title: "Plan", subtitle: nil, rank: 3, score: 1.5, price: Decimal(string: "9.99")!, due: day, isDone: false,
             kind: .task, owner: owners[0], tags: ["a", "b"], labels: ["a"], counts: ["x": 1], scores: [3, 9],
             stops: [Item.Stop(city: "Oslo", minutes: 10), Item.Stop(city: "b", minutes: 3)], address: Item.Address(city: "Oslo", zip: nil)),
        Item(id: 2, title: "cafe\u{301}", subtitle: "none", rank: -1, score: 2.0, price: big, due: nil, isDone: true,
             kind: .note, owner: owners[1], tags: [], labels: [], counts: [:], scores: [],
             stops: [], address: nil),
        Item(id: 3, title: "café", subtitle: "", rank: 0, score: -0.5, price: bigger, due: day.addingTimeInterval(-60), isDone: false,
             kind: .note, owner: owners[2], tags: ["b", "Oslo"], labels: ["b", "c"], counts: ["x": 2, "y": 0], scores: [12],
             stops: [Item.Stop(city: "Bergen", minutes: 7)], address: Item.Address(city: "Bergen", zip: "5003")),
        Item(id: 4, title: "a\r\nb", subtitle: "Plan", rank: 2, score: 0.25, price: 10, due: day.addingTimeInterval(60), isDone: true,
             kind: .task, owner: owners[0], tags: ["a"], labels: ["a", "b"], counts: ["y": 5], scores: [1, 2, 3],
             stops: [Item.Stop(city: "Oslo", minutes: 20)], address: Item.Address(city: "Oslo", zip: "0150")),
        Item(id: 5, title: "Zebra", subtitle: "Émile", rank: 5, score: 3.75, price: Decimal(string: "-2.5")!, due: nil, isDone: false,
             kind: .task, owner: owners[1], tags: ["b"], labels: [], counts: [:], scores: [7, 7],
             stops: [Item.Stop(city: "b", minutes: 1), Item.Stop(city: "Oslo", minutes: 2)], address: Item.Address(city: "Tromsø", zip: nil)),
    ]

    /// A database holding ``items``, and the table they are in.
    static func database() throws -> Database {
        let database: Database = try Database()
        try database.transaction { (connection: inout Database.Connection) -> Void in
            for item: Item in items { try connection.write(item) }
        }
        return database
    }

    /// Checks that SQLite selects, by `predicate`, exactly the items Swift's `evaluate` accepts: a value whose
    /// evaluation throws is not selected.
    static func check(_ predicate: Predicate<Item>, in database: Database, sourceLocation: SourceLocation = #_sourceLocation) throws {
        try check(predicate, among: items, in: database, sourceLocation: sourceLocation)
    }

    /// Checks that SQLite selects, by `predicate`, exactly the `values`, all stored in `database`, that Swift's
    /// `evaluate` accepts.
    static func check<T: Codable & Identifiable>(
        _ predicate: Predicate<T>, among values: [T], in database: Database, sourceLocation: SourceLocation = #_sourceLocation
    ) throws where T.ID: Hashable {
        let query: PredicateSQL = try PredicateSQL(predicate, on: "document")
        let rows: [Database.Row] = try database.transaction { (connection: inout Database.Connection) throws -> [Database.Row] in
            try connection.fetch(in: Database.tableName(for: T.self), where: query)
        }
        let selected: Set<T.ID> = Set(try rows.map { (row: Database.Row) throws -> T.ID in try JSONBDecoder().decode(T.self, from: row.value!).id })
        let expected: Set<T.ID> = Set(values.filter { (value: T) -> Bool in (try? predicate.evaluate(value)) ?? false }.map(\.id))
        #expect(selected == expected, "\(query.condition)", sourceLocation: sourceLocation)
    }

    /// Checks that SQLite refuses `predicate`, which it cannot run as Swift does.
    static func refuses<T: Decodable>(_ predicate: Predicate<T>, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(throws: DatabaseError.self, sourceLocation: sourceLocation) { try PredicateSQL(predicate, on: "document") }
    }

    @Test func equality() throws {
        let database: Database = try PredicateTests.database()
        let owner: UUID = PredicateTests.owners[0]
        let kind: Item.Kind = .task
        let address: Item.Address = Item.Address(city: "Oslo", zip: nil)
        let none: String? = nil
        try PredicateTests.check(#Predicate<Item> { $0.title == "Plan" }, in: database)
        // NFC against a title stored as NFD: equal in Swift, so equal in SQL through the SWIFT collation.
        try PredicateTests.check(#Predicate<Item> { $0.title == "café" }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.title != "café" }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.subtitle == nil }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.subtitle != nil }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.subtitle == none }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.subtitle == "" }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.kind == kind }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.owner == owner }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.isDone }, in: database)
        try PredicateTests.check(#Predicate<Item> { !$0.isDone }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.isDone == false }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.tags == ["a", "b"] }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.tags != [] }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.address == address }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.address == nil }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.due == nil }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.score == 2.0 }, in: database)
    }

    @Test func decimals() throws {
        let database: Database = try PredicateTests.database()
        let big: Decimal = PredicateTests.big
        let price: Decimal = Decimal(string: "9.99")!
        // Equal as `Double`s, unequal as `Decimal`s.
        try PredicateTests.check(#Predicate<Item> { $0.price == big }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.price != big }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.price > big }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.price <= price }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.price < 0 }, in: database)
    }

    @Test func ordering() throws {
        let database: Database = try PredicateTests.database()
        let day: Date = PredicateTests.day
        let owner: UUID = PredicateTests.owners[1]
        let past: Date = .distantPast
        try PredicateTests.check(#Predicate<Item> { $0.rank > 2 }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.rank <= 0 }, in: database)
        try PredicateTests.check(#Predicate<Item> { 1 < $0.rank }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.score < 1.5 }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.score >= $0.score }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.title < "a" }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.title > "cafe" }, in: database)
        try PredicateTests.check(#Predicate<Item> { ($0.due ?? past) > day }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.due! >= day }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.owner < owner }, in: database)
        try PredicateTests.check(#Predicate<Item> { (1...3).contains($0.rank) }, in: database)
        try PredicateTests.check(#Predicate<Item> { (1..<3).contains($0.rank) }, in: database)
        try PredicateTests.check(#Predicate<Item> { ("a"..."c").contains($0.title) }, in: database)
        // An ordering inside `!` or `||` is `1` or `0`, never `NULL`, so a missing date reads as false.
        try PredicateTests.check(#Predicate<Item> { !(($0.due ?? past) > day) }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.rank < 0 || $0.due! > day }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.due! > day && $0.rank < 0 }, in: database)
    }

    @Test func logic() throws {
        let database: Database = try PredicateTests.database()
        try PredicateTests.check(#Predicate<Item> { $0.isDone && $0.rank > 0 }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.isDone || $0.rank > 4 }, in: database)
        try PredicateTests.check(#Predicate<Item> { !($0.isDone || $0.rank > 4) }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.isDone ? $0.rank > 1 : $0.rank < 1 }, in: database)
        try PredicateTests.check(#Predicate<Item> { ($0.isDone ? $0.rank : $0.rank * 10) > 20 }, in: database)
        try PredicateTests.check(#Predicate<Item> { ($0.subtitle ?? "none") == "none" }, in: database)
        try PredicateTests.check(#Predicate<Item> { _ in true }, in: database)
        try PredicateTests.check(#Predicate<Item> { _ in false }, in: database)
    }

    @Test func arithmetic() throws {
        let database: Database = try PredicateTests.database()
        try PredicateTests.check(#Predicate<Item> { $0.rank * 2 + 1 > 5 }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.rank - 1 == 1 }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.rank / 2 == 1 }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.rank % 2 == 1 }, in: database)
        try PredicateTests.check(#Predicate<Item> { -$0.rank < 0 }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.score * 2.0 > 3.0 }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.score + $0.score == 4.0 }, in: database)
    }

    @Test func counting() throws {
        let database: Database = try PredicateTests.database()
        // "a\r\nb" is three characters: SQL counts as `String.count` does.
        try PredicateTests.check(#Predicate<Item> { $0.title.count == 3 }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.title.count == 4 }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.subtitle?.isEmpty == true }, in: database)
        try PredicateTests.check(#Predicate<Item> { ($0.subtitle?.count ?? 0) > 3 }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.tags.count == 2 }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.tags.isEmpty }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.labels.count > 1 }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.counts.count == 1 }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.counts.isEmpty }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.stops.count >= $0.tags.count }, in: database)
    }

    @Test func lists() throws {
        let database: Database = try PredicateTests.database()
        let ranks: [Int] = [1, 3]
        let subtitles: [String?] = ["Plan", nil]
        let titles: [String] = ["café", "Zebra"]
        try PredicateTests.check(#Predicate<Item> { $0.tags.contains("a") }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.labels.contains("b") }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.tags.contains($0.title) }, in: database)
        try PredicateTests.check(#Predicate<Item> { ranks.contains($0.rank) }, in: database)
        try PredicateTests.check(#Predicate<Item> { subtitles.contains($0.subtitle) }, in: database)
        // NFD "café" is in the list, as Swift compares text.
        try PredicateTests.check(#Predicate<Item> { titles.contains($0.title) }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.stops.contains { $0.city == "Oslo" } }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.stops.contains { $0.city == "Oslo" && $0.minutes > 15 } }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.stops.allSatisfy { $0.minutes > 5 } }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.labels.contains { $0 == "c" } }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.labels.allSatisfy { $0 < "c" } }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.scores.contains { $0 > 8 } }, in: database)
        try PredicateTests.check(#Predicate<Item> { item in item.stops.contains { stop in item.tags.contains(stop.city) } }, in: database)
        try PredicateTests.check(#Predicate<Item> { ($0.scores.max() ?? 0) > 8 }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.scores.min() == 7 }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.scores.min() == nil }, in: database)
    }

    @Test func subscripts() throws {
        let database: Database = try PredicateTests.database()
        try PredicateTests.check(#Predicate<Item> { $0.tags.first == "a" }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.tags.first == nil }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.stops.first?.city == "b" }, in: database)
        // Past the end, Swift throws and SQL reads `NULL`: neither selects the value.
        try PredicateTests.check(#Predicate<Item> { $0.tags[1] == "b" }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.tags[0] < "b" }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.counts["x"] == 1 }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.counts["x"] == nil }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.counts["y", default: 0] == 0 }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.address?.city == "Oslo" }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.address?.zip == nil }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.address!.city == "Oslo" }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.address!.zip == "0150" }, in: database)
    }

    @Test func text() throws {
        let database: Database = try PredicateTests.database()
        try PredicateTests.check(#Predicate<Item> { $0.title.contains("la") }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.title.contains("") }, in: database)
        // An NFD "café" holds "é", not "e", as Swift compares characters.
        try PredicateTests.check(#Predicate<Item> { $0.title.contains("e") }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.title.contains("é") }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.title.starts(with: "caf") }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.title.starts(with: "Pl") }, in: database)
        // "a\r\nb" does not start with "a\r": "\r\n" is one character.
        try PredicateTests.check(#Predicate<Item> { $0.title.starts(with: "a\r") }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.title.starts(with: "a") }, in: database)
        try PredicateTests.check(#Predicate<Item> { $0.subtitle?.contains("mil") == true }, in: database)
    }

    @Test func refusals() {
        // Computed, a set's or dictionary's unordered JSON, a `Double` division, text's min, an array's `last`, which a
        // placeholder's one element would read as `first`, and a subscript by a stored index.
        PredicateTests.refuses(#Predicate<Item> { $0.titleLength > 3 })
        PredicateTests.refuses(#Predicate<Item> { $0.labels == ["a"] })
        PredicateTests.refuses(#Predicate<Item> { $0.counts == [:] })
        PredicateTests.refuses(#Predicate<Item> { $0.score / 2.0 > 1.0 })
        PredicateTests.refuses(#Predicate<Item> { $0.tags.min() == "a" })
        PredicateTests.refuses(#Predicate<Item> { $0.tags.last == "b" })
        PredicateTests.refuses(#Predicate<Item> { $0.tags[$0.rank] == "b" })
        PredicateTests.refuses(#Predicate<Item> { $0.labels.first == "a" })
        // Where SQL's false could select a value whose `!` or subscript Swift's evaluate throws on.
        let day: Date = PredicateTests.day
        PredicateTests.refuses(#Predicate<Item> { !($0.due! > day) })
        PredicateTests.refuses(#Predicate<Item> { $0.due! > day || $0.rank < 0 })
        PredicateTests.refuses(#Predicate<Item> { $0.tags[1] != "b" })
        PredicateTests.refuses(#Predicate<Item> { $0.address!.zip == nil })
        PredicateTests.refuses(#Predicate<Item> { $0.tags[0] == "a" ? true : false })
        PredicateTests.refuses(#Predicate<Item> { $0.stops.contains { $0.city == $0.city } && ($0.address!.zip ?? "") == "" })
    }

    @Test func translatesOnce() throws {
        // The same predicate with other constants writes the same SQL, so the connection compiles it once.
        let first: PredicateSQL = try PredicateSQL(#Predicate<Item> { $0.rank > 2 && $0.title == "Plan" }, on: "document")
        let rank: Int = 4
        let title: String = "Zebra"
        let second: PredicateSQL = try PredicateSQL(#Predicate<Item> { $0.rank > rank && $0.title == title }, on: "document")
        #expect(first.condition == second.condition)
        #expect(first.condition == "((document ->> '$.rank') > ?) AND ((document ->> '$.title') IS ? COLLATE SWIFT)")
        #expect(second.arguments.count == 2)
    }

    @Test func deletionsAreNeverSelected() throws {
        let database: Database = try PredicateTests.database()
        try database.transaction { (connection: inout Database.Connection) -> Void in try connection.erase(Item.self, id: 1) }
        let query: PredicateSQL = try PredicateSQL(#Predicate<Item> { _ in true }, on: "document")
        let rows: [Database.Row] = try database.transaction { (connection: inout Database.Connection) throws -> [Database.Row] in
            try connection.fetch(in: "Item", where: query)
        }
        #expect(rows.count == PredicateTests.items.count - 1)
        let missing: [Database.Row] = try database.transaction { (connection: inout Database.Connection) throws -> [Database.Row] in
            try connection.fetch(in: "Missing", where: query)
        }
        #expect(missing.isEmpty)
    }

    // MARK: Sorting

    /// Checks that SQLite sorts ``items`` by `descriptor`, then by id, exactly as `sorted(using:)` does.
    static func check(_ descriptor: SortDescriptor<Item>, in database: Database, sourceLocation: SourceLocation = #_sourceLocation) throws {
        try check(descriptor, among: items, in: database, sourceLocation: sourceLocation)
    }

    /// Checks that SQLite sorts `values`, stored in `database` under integer ids, by `descriptor`, then by id, exactly
    /// as `sorted(using:)` does.
    static func check<T: Codable & Identifiable>(
        _ descriptor: SortDescriptor<T>, among values: [T], in database: Database, sourceLocation: SourceLocation = #_sourceLocation
    ) throws where T.ID == Int {
        let term: String? = descriptor.sql(on: "document")
        try #require(term != nil, sourceLocation: sourceLocation)
        let query: PredicateSQL = try PredicateSQL(#Predicate<T> { _ in true }, on: "document")
        let rows: [Database.Row] = try database.transaction { (connection: inout Database.Connection) throws -> [Database.Row] in
            try connection.fetch(in: Database.tableName(for: T.self), where: query, orderedBy: [term!, "id"])
        }
        let sorted: [Int] = try rows.map { (row: Database.Row) throws -> Int in try JSONBDecoder().decode(T.self, from: row.value!).id }
        let expected: [Int] = values.sorted(using: [descriptor, SortDescriptor(\T.id)]).map(\.id)
        #expect(sorted == expected, "\(term!)", sourceLocation: sourceLocation)
    }

    @Test func sorting() throws {
        let database: Database = try PredicateTests.database()
        try PredicateTests.check(SortDescriptor(\Item.rank), in: database)
        try PredicateTests.check(SortDescriptor(\Item.rank, order: .reverse), in: database)
        try PredicateTests.check(SortDescriptor(\Item.score, order: .reverse), in: database)
        try PredicateTests.check(SortDescriptor(\Item.title), in: database)
        try PredicateTests.check(SortDescriptor(\Item.title, comparator: .lexical), in: database)
        try PredicateTests.check(SortDescriptor(\Item.title, comparator: .lexical, order: .reverse), in: database)
        try PredicateTests.check(SortDescriptor(\Item.subtitle), in: database)
        try PredicateTests.check(SortDescriptor(\Item.subtitle, order: .reverse), in: database)
        try PredicateTests.check(SortDescriptor(\Item.due), in: database)
        try PredicateTests.check(SortDescriptor(\Item.due, order: .reverse), in: database)
        try PredicateTests.check(SortDescriptor(\Item.owner), in: database)
        try PredicateTests.check(SortDescriptor(\Item.price), in: database)
        try PredicateTests.check(SortDescriptor(\Item.price, order: .reverse), in: database)
        try PredicateTests.check(SortDescriptor(\Item.address?.city), in: database)
    }

    @Test func sortRefusals() {
        // Computed, and an enum, whose `<` is its own rather than its stored text's.
        #expect(SortDescriptor(\Item.titleLength).sql(on: "document") == nil)
        #expect(SortDescriptor(\Item.kind).sql(on: "document") == nil)
    }
}

extension Item.Kind: Comparable {
    static func < (lhs: Item.Kind, rhs: Item.Kind) -> Bool { lhs == .note && rhs == .task }
}
