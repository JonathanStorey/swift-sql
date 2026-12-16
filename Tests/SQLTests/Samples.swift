import Foundation

/// A typical flat record.
struct Person: Codable, Equatable, Identifiable {
    var id: UUID
    var firstName: String
    var lastName: String
    var nickname: String?
    var age: Int
    var isActive: Bool
    var createdAt: Date
}

var person: Person {
    Person(
        id: UUID(uuidString: "E621E1F8-C36C-495A-93FC-0C247A3E6E5F")!,
        firstName: "Ada",
        lastName: "Lovelace",
        nickname: nil,
        age: 36,
        isActive: true,
        createdAt: Date(timeIntervalSinceReferenceDate: 721_692_800.25)
    )
}

/// A nested document: objects inside arrays inside objects.
struct Order: Codable, Equatable, Identifiable {
    struct Line: Codable, Equatable {
        var sku: String
        var quantity: Int
        var price: Double
    }
    struct Address: Codable, Equatable {
        var street: String
        var city: String
        var postalCode: String
    }

    var id: Int
    var customer: Person
    var shipping: Address
    var lines: [Line]
    var tags: [String]
    var notes: String?
}

var order: Order {
    Order(
        id: 1_042,
        customer: person,
        shipping: Order.Address(street: "1 Main St", city: "Paris", postalCode: "75001"),
        lines: [
            Order.Line(sku: "A-1", quantity: 2, price: 9.99),
            Order.Line(sku: "B-22", quantity: 1, price: 120.5),
            Order.Line(sku: "C-333", quantity: 12, price: 0.25),
        ],
        tags: ["gift", "priority"],
        notes: "Leave at the \"front\" door.\nThanks!"
    )
}

/// Every kind of value the encoder handles, including the edge cases.
struct Everything: Codable, Equatable {
    enum Status: String, Codable { case active, archived }

    var plain: String
    var escaped: String
    var unicode: String
    var empty: String
    var long: String
    var smallest: Int64
    var largest: UInt64
    var negative: Int8
    var tenth: Double
    var tiny: Double
    var huge: Double
    var negativeZero: Double
    var single: Float
    var flag: Bool
    var date: Date
    var data: Data
    var url: URL
    var status: Status
    var missing: Int?
    var present: Int?
    var matrix: [[Int]]
    var emptyArray: [String]
    var dictionary: [String: Int]
    var emptyDictionary: [String: Int]
    var nested: Order.Address
}

var everything: Everything {
    Everything(
        plain: "hello",
        escaped: "quote \" backslash \\ tab \t newline \n bell \u{07}",
        unicode: "café ☕️ 日本 👩‍👩‍👧",
        empty: "",
        long: String(repeating: "abcdefghij", count: 30),
        smallest: .min,
        largest: .max,
        negative: -8,
        tenth: 0.1,
        tiny: 5e-324,
        huge: 1.7976931348623157e308,
        negativeZero: -0.0,
        single: 1.5,
        flag: false,
        date: Date(timeIntervalSinceReferenceDate: 787_654_321.123456789),
        data: Data([0, 1, 2, 254, 255]),
        url: URL(string: "https://example.com/a?b=c&d=e")!,
        status: .archived,
        missing: nil,
        present: 7,
        matrix: [[1, 2], [], [3]],
        emptyArray: [],
        dictionary: ["one": 1, "two": 2],
        emptyDictionary: [:],
        nested: Order.Address(street: "2 Side", city: "Lyon", postalCode: "69001")
    )
}
