import Foundation
import SQL

/// One property for every kind of value RowEncoder supports, so tests and benchmarks cover the full surface:
/// integers, floating point, Bool, String, Decimal, UUID, URL, Data, Date, raw-value enums, `@Indexed`,
/// optionals both set and `nil`, and nested values stored as JSON (a struct, an optional struct, an array, a dictionary).
struct AllTypes: Codable, Identifiable, Equatable {
    enum Status: String, Codable { case active, archived }

    struct Address: Codable, Equatable {
        var street: String
        var city: String
        var since: Date
    }

    var id: UUID
    @Indexed var code: String
    var isEnabled: Bool
    var small: Int8
    var count: Int
    var large: UInt32
    var ratio: Double
    var scale: Float
    var price: Decimal
    var createdAt: Date
    var website: URL
    var avatar: Data
    var status: Status
    var nickname: String?
    var deletedAt: Date?
    var address: Address
    var previous: Address?
    var tags: [String]
    var scores: [String: Int]
}

var allTypes: AllTypes {
    let date: Date = Date(timeIntervalSinceReferenceDate: 787_654_321.123456789)
    return AllTypes(
        id: UUID(uuidString: "0F4E2D4C-8B1A-4C7E-9D2B-3A5F6E7D8C9B")!,
        code: "A-1",
        isEnabled: true,
        small: -8,
        count: 42,
        large: 4_000_000_000,
        ratio: 0.1,
        scale: 1.5,
        price: Decimal(string: "19.99")!,
        createdAt: date,
        website: URL(string: "https://example.com/a")!,
        avatar: Data([0, 1, 2, 255]),
        status: .archived,
        nickname: "Ace",
        deletedAt: nil,
        address: AllTypes.Address(street: "1 Main", city: "Paris", since: date),
        previous: nil,
        tags: ["swift", "sql"],
        scores: ["math": 90, "art": 85]
    )
}
