import Foundation
@testable import SQL
import Testing
import Versioning

/// A value made of the types SwiftData's predicates struggle with: raw-value enums of text and integers, optional
/// enums, lists of enums, a `RawRepresentable` struct, a nested struct holding an optional enum and a list of enums,
/// a list of such structs, an optional `Bool`, a `URL`, and a property renamed by its `CodingKeys`.
struct Ticket: Codable, Equatable, Identifiable, Sendable {
    /// A raw value that is not the case's name.
    enum Status: String, Codable, CaseIterable, Sendable {
        case open, inProgress = "in_progress", closed
    }

    /// Ordered by its own `<`, which SQL cannot know, though its raw values happen to agree.
    enum Priority: Int, Codable, CaseIterable, Comparable, Sendable {
        case low = 1, medium, high
        static func < (lhs: Priority, rhs: Priority) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// Encoded as its raw value, as `RawRepresentable`'s default `Codable` writes it.
    struct Handle: RawRepresentable, Codable, Hashable, Sendable {
        var rawValue: String
    }

    struct Place: Codable, Equatable, Sendable {
        enum Kind: String, Codable, CaseIterable, Sendable { case home, work }
        var kind: Kind?
        var name: String
        var statuses: [Status]
    }

    var id: Int
    var status: Status
    var previous: Status?
    var priority: Priority
    var handle: Handle
    var isPinned: Bool?
    var statuses: [Status]
    var labels: Set<Status>
    var place: Place?
    var places: [Place]
    var link: URL?
    var displayName: String

    enum CodingKeys: String, CodingKey {
        case id, status, previous, priority, handle, isPinned, statuses, labels, place, places, link
        case displayName = "display_name"
    }
}

@Suite struct ValueTypePredicateTests {
    static let tickets: [Ticket] = [
        Ticket(id: 1, status: .open, previous: nil, priority: .high, handle: Ticket.Handle(rawValue: "ada"), isPinned: true,
               statuses: [.open, .closed], labels: [.open], place: Ticket.Place(kind: .home, name: "Oslo", statuses: [.open]),
               places: [Ticket.Place(kind: .work, name: "Bergen", statuses: [])], link: URL(string: "https://example.com/a"), displayName: "Ada"),
        Ticket(id: 2, status: .inProgress, previous: .open, priority: .low, handle: Ticket.Handle(rawValue: "bob"), isPinned: nil,
               statuses: [], labels: [], place: nil, places: [], link: nil, displayName: "Bob"),
        Ticket(id: 3, status: .closed, previous: .inProgress, priority: .medium, handle: Ticket.Handle(rawValue: "Émile"), isPinned: false,
               statuses: [.inProgress], labels: [.closed, .inProgress], place: Ticket.Place(kind: nil, name: "Tromsø", statuses: [.closed, .open]),
               places: [Ticket.Place(kind: nil, name: "Oslo", statuses: [.closed]), Ticket.Place(kind: .home, name: "Bodø", statuses: [.open])],
               link: URL(string: "https://example.com/c"), displayName: "Émile"),
        Ticket(id: 4, status: .open, previous: .closed, priority: .low, handle: Ticket.Handle(rawValue: "dee"), isPinned: true,
               statuses: [.closed], labels: [.open, .closed], place: Ticket.Place(kind: .work, name: "Oslo", statuses: []),
               places: [Ticket.Place(kind: .work, name: "Oslo", statuses: [.inProgress])], link: nil, displayName: "dee"),
    ]

    static func database() throws -> Database {
        let database: Database = try Database()
        try database.transaction { (connection: inout Database.Connection) -> Void in
            for ticket: Ticket in tickets { try connection.write(ticket) }
        }
        return database
    }

    static func check(_ predicate: Predicate<Ticket>, in database: Database, sourceLocation: SourceLocation = #_sourceLocation) throws {
        try PredicateTests.check(predicate, among: tickets, in: database, sourceLocation: sourceLocation)
    }

    @Test func enums() throws {
        let database: Database = try ValueTypePredicateTests.database()
        let open: Ticket.Status = .open
        let wanted: [Ticket.Status] = [.open, .closed]
        let closed: Ticket.Status = .closed
        // The comparisons SwiftData refuses or crashes on: an enum against a case, its raw value, and an optional one.
        // `#Predicate` cannot name a case itself (a key path cannot refer to an enum case), so each is captured.
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.status == open }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.status != closed }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.status.rawValue == "in_progress" }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.status.rawValue.starts(with: "in") }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.previous == nil }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.previous == open }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.previous != open }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.previous?.rawValue == "closed" }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { wanted.contains($0.status) }, in: database)
    }

    @Test func listsOfEnums() throws {
        let database: Database = try ValueTypePredicateTests.database()
        let closed: Ticket.Status = .closed
        let inProgress: Ticket.Status = .inProgress
        let pair: [Ticket.Status] = [.open, .closed]
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.statuses.contains(closed) }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.statuses.contains { $0 == inProgress } }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.statuses.contains { $0.rawValue.starts(with: "c") } }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.statuses.allSatisfy { $0 != closed } }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.statuses == pair }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.labels.contains(closed) }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.labels.count == 2 }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.statuses.first == closed }, in: database)
    }

    @Test func nestedTypes() throws {
        let database: Database = try ValueTypePredicateTests.database()
        let home: Ticket.Place.Kind = .home
        let open: Ticket.Status = .open
        let place: Ticket.Place = Ticket.Place(kind: .work, name: "Oslo", statuses: [])
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.place?.kind == home }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.place?.kind == nil }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.place?.kind?.rawValue == "work" }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.place?.name == "Oslo" }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.place?.statuses.contains(open) == true }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.place == place }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.places.contains { $0.kind == home } }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.places.contains { $0.kind == nil && $0.name == "Oslo" } }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.places.contains { $0.statuses.contains(open) } }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.places.allSatisfy { $0.statuses.isEmpty == false } }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { ticket in ticket.places.contains { $0.name == (ticket.place?.name ?? "") } }, in: database)
    }

    @Test func otherValues() throws {
        let database: Database = try ValueTypePredicateTests.database()
        let handle: Ticket.Handle = Ticket.Handle(rawValue: "Émile")
        let link: URL = URL(string: "https://example.com/a")!
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.handle == handle }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.handle.rawValue < "c" }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.isPinned == true }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.isPinned == nil }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.isPinned ?? false }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { !($0.isPinned ?? true) }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.isPinned! }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.link == link }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.link == nil }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.displayName == "Émile" }, in: database)
        try ValueTypePredicateTests.check(#Predicate<Ticket> { $0.displayName.count == 3 }, in: database)
    }

    @Test func refusals() {
        // An enum's own `<`, which SQL cannot know, and a set of enums compared whole.
        let low: Ticket.Priority = .low
        let priorities: [Ticket.Priority] = [.high, .medium]
        PredicateTests.refuses(#Predicate<Ticket> { $0.priority > low })
        // KNOWN GAP, refused rather than answered wrong: swift-versioning's `Path(keyPath:)` finds no path for an
        // integer raw-value enum whose raw value equals another property's unique placeholder number (`low` is 1, as
        // `id`'s placeholder is), so nothing reading `priority` translates until that lookup is fixed.
        PredicateTests.refuses(#Predicate<Ticket> { $0.priority == low })
        PredicateTests.refuses(#Predicate<Ticket> { $0.priority.rawValue >= 2 })
        PredicateTests.refuses(#Predicate<Ticket> { priorities.contains($0.priority) })
        let open: Set<Ticket.Status> = [.open]
        PredicateTests.refuses(#Predicate<Ticket> { $0.labels == open })
    }

    @Test func sorting() throws {
        let database: Database = try ValueTypePredicateTests.database()
        try PredicateTests.check(SortDescriptor(\Ticket.displayName), among: ValueTypePredicateTests.tickets, in: database)
        try PredicateTests.check(SortDescriptor(\Ticket.handle.rawValue), among: ValueTypePredicateTests.tickets, in: database)
        try PredicateTests.check(SortDescriptor(\Ticket.place?.name), among: ValueTypePredicateTests.tickets, in: database)
        // An enum sorts by its own `<`, so SQL leaves it to Swift.
        #expect(SortDescriptor(\Ticket.priority).sql(on: "document") == nil)
    }
}
