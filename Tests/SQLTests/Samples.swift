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

/// A rich model with the Swift and Foundation types apps commonly store: raw-value and associated-value enums,
/// a `RawRepresentable` struct, dictionaries keyed by strings, integers, UUIDs and enums, sets, and optionals.
struct Profile: Codable, Equatable, Identifiable {
    /// A string-backed enum.
    enum Role: String, Codable { case owner, editor, viewer }
    /// An integer-backed enum.
    enum Priority: Int, Codable { case low = 1, medium, high }
    /// An enum with associated values, which Codable writes as a keyed object.
    enum Contact: Codable, Equatable {
        case email(String)
        case phone(country: Int, number: String)
        case none
    }
    /// A `RawRepresentable` struct, which Codable writes as its raw value.
    struct Handle: RawRepresentable, Codable, Hashable {
        var rawValue: String
    }
    struct Reading: Codable, Equatable {
        var value: Double
        var unit: String
        var takenAt: Date
    }

    var id: UUID
    var handle: Handle
    var role: Role
    var priority: Priority
    var contacts: [Contact]
    var primary: Contact?
    var scores: [String: Double]
    /// Integer keys: JSON object keys as strings.
    var counts: [Int: Int]
    /// UUID keys: not string-convertible to Codable, so written as a flat key, value array.
    var aliases: [UUID: String]
    /// Enum keys, written as an array too.
    var permissions: [Role: Bool]
    var tags: Set<String>
    var balance: Decimal
    var birthday: Date?
    var avatar: Data
    var website: URL?
    var friends: [UUID]
    var readings: [Reading]
    var settings: [String: [String: Bool]]
    var level: UInt8
    var ratio: Float
    var isVerified: Bool
    var bio: String?
}

var profile: Profile {
    Profile(
        id: UUID(uuidString: "0F5B6A52-8C1D-4E36-9C3B-5B1C2D7E8F90")!,
        handle: Profile.Handle(rawValue: "@ada"),
        role: .editor,
        priority: .high,
        contacts: [.email("ada@example.com"), .phone(country: 44, number: "20 7946 0000"), .none],
        primary: .email("ada@example.com"),
        scores: ["math": 99.5, "poetry": 87.25, "engineering": 92],
        counts: [1: 10, 2: 20, 3: 30],
        aliases: [UUID(uuidString: "11111111-2222-3333-4444-555555555555")!: "Countess"],
        permissions: [.owner: false, .editor: true],
        tags: ["analytical", "engine", "notes"],
        balance: Decimal(string: "12345.6789")!,
        birthday: Date(timeIntervalSinceReferenceDate: -5_000_000_000.5),
        avatar: Data(repeating: 0xAB, count: 64),
        website: URL(string: "https://example.com/ada"),
        friends: [
            UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!,
            UUID(uuidString: "FFFFFFFF-0000-1111-2222-333333333333")!,
        ],
        readings: [
            Profile.Reading(value: 21.5, unit: "°C", takenAt: Date(timeIntervalSinceReferenceDate: 787_000_000)),
            Profile.Reading(value: 1013.25, unit: "hPa", takenAt: Date(timeIntervalSinceReferenceDate: 787_000_060)),
        ],
        settings: ["display": ["dark": true, "compact": false], "privacy": ["public": false]],
        level: 7,
        ratio: 0.75,
        isVerified: true,
        bio: nil
    )
}

/// Codable's edge cases: recursion, nested optionals, custom coding, class inheritance, and the less common
/// standard library and Foundation types.
struct EdgeCases: Codable, Equatable {
    /// A recursive enum.
    indirect enum Expression: Codable, Equatable {
        case number(Int)
        case add(Expression, Expression)
        case negate(Expression)
    }
    /// A recursive struct.
    struct Node: Codable, Equatable {
        var name: String
        var children: [Node]
    }
    /// Coded under other names.
    struct Renamed: Codable, Equatable {
        var firstName: String
        var isAdmin: Bool
        enum CodingKeys: String, CodingKey {
            case firstName = "first_name"
            case isAdmin = "admin"
        }
    }
    /// Coded by hand as a single value.
    struct Celsius: Codable, Equatable {
        var degrees: Double
        init(degrees: Double) { self.degrees = degrees }
        init(from decoder: any Decoder) throws { degrees = try decoder.singleValueContainer().decode(Double.self) }
        func encode(to encoder: any Encoder) throws {
            var container: any SingleValueEncodingContainer = encoder.singleValueContainer()
            try container.encode(degrees)
        }
    }

    var expression: Expression
    var tree: Node
    var renamed: Renamed
    var temperature: Celsius
    var circle: Circle
    var sparse: [Int?]
    var doubleOptional: Int??
    var huge: Int128
    var hugeUnsigned: UInt128
    var range: Range<Int>
    var closedRange: ClosedRange<Double>
    var duration: Duration
    var distance: Measurement<UnitLength>
    var components: DateComponents
    var timeZone: TimeZone
    var locale: Locale
    var nestedArrays: [[[String]]]
    var optionalDictionary: [String: Int?]
}

/// A base class, coded with its subclass through `superEncoder()`.
class Shape: Codable, Equatable {
    var name: String
    init(name: String) { self.name = name }
    static func == (lhs: Shape, rhs: Shape) -> Bool { lhs.isEqual(to: rhs) }
    func isEqual(to other: Shape) -> Bool { type(of: self) == type(of: other) && name == other.name }
}

final class Circle: Shape {
    var radius: Double
    private enum CodingKeys: String, CodingKey { case radius }

    init(name: String, radius: Double) {
        self.radius = radius
        super.init(name: name)
    }
    required init(from decoder: any Decoder) throws {
        let container: KeyedDecodingContainer<CodingKeys> = try decoder.container(keyedBy: CodingKeys.self)
        radius = try container.decode(Double.self, forKey: .radius)
        try super.init(from: container.superDecoder())
    }
    override func encode(to encoder: any Encoder) throws {
        var container: KeyedEncodingContainer<CodingKeys> = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(radius, forKey: .radius)
        try super.encode(to: container.superEncoder())
    }
    override func isEqual(to other: Shape) -> Bool {
        guard let other: Circle = other as? Circle else { return false }
        return radius == other.radius && super.isEqual(to: other)
    }
}

var edgeCases: EdgeCases {
    EdgeCases(
        expression: .add(.number(2), .negate(.add(.number(3), .number(4)))),
        tree: EdgeCases.Node(name: "root", children: [
            EdgeCases.Node(name: "a", children: [EdgeCases.Node(name: "a1", children: [])]),
            EdgeCases.Node(name: "b", children: []),
        ]),
        renamed: EdgeCases.Renamed(firstName: "Ada", isAdmin: true),
        temperature: EdgeCases.Celsius(degrees: -40),
        circle: Circle(name: "wheel", radius: 0.5),
        sparse: [1, nil, 3, nil],
        // An inner nil reads back as an outer nil with any decoder, so only a present value round-trips.
        doubleOptional: .some(.some(5)),
        huge: .min,
        hugeUnsigned: .max,
        range: 3..<9,
        closedRange: 0.5...1.5,
        duration: .milliseconds(1_500),
        distance: Measurement(value: 42.195, unit: .kilometers),
        components: DateComponents(year: 2026, month: 12, day: 16, hour: 17),
        timeZone: TimeZone(identifier: "America/Chicago")!,
        locale: Locale(identifier: "fr_CA"),
        nestedArrays: [[["a"], []], [], [["b", "c"]]],
        optionalDictionary: ["set": 1, "unset": nil]
    )
}
