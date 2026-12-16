import Foundation
import SQL
import Testing

@Test func encodesOneColumnPerPropertyInOrder() throws {
    let row: Row = try RowEncoder().encode(user)
    #expect(row.columns.map(\.name) == ["id", "ssn", "firstName", "lastName", "nickname", "age", "isActive", "createdAt"])
    #expect(row.values == [
        .text("E621E1F8-C36C-495A-93FC-0C247A3E6E5F"),
        .text("123-45-6789"),
        .text("Ada"),
        .text("Lovelace"),
        .null,
        .integer(36),
        .integer(1),
        .date(Date(timeIntervalSince1970: 1_700_000_000)),
    ])
}

@Test func recordsColumnFacts() throws {
    let columns: [Row.Column] = try RowEncoder().encode(user).columns
    #expect(columns[0] == Row.Column("id", affinity: .text, options: [.primaryKey, .notNull]))
    #expect(columns[1] == Row.Column("ssn", affinity: .text, options: [.indexed, .notNull]))
    #expect(columns[4] == Row.Column("nickname", affinity: .text))
    #expect(columns[5] == Row.Column("age", affinity: .integer, options: [.notNull]))
    #expect(columns[7] == Row.Column("createdAt", affinity: .real, options: [.notNull]))
}

@Test func optionalWithValueIsNullable() throws {
    var nicknamed: User = user
    nicknamed.nickname = "Countess"
    let column: Row.Column = try RowEncoder().encode(nicknamed).columns[4]
    #expect(column == Row.Column("nickname", affinity: .text))
}

@Test func nilOptionalsKeepTheirAffinity() throws {
    enum Status: String, Codable { case active }
    struct Optionals: Codable {
        var name: String?
        var count: Int?
        var date: Date?
        var identifier: UUID?
        var status: Status?
        var bytes: Data?
    }
    let columns: [Row.Column] = try RowEncoder().encode(Optionals()).columns
    #expect(columns.map(\.affinity) == [.text, .integer, .real, .text, .text, .blob])
    #expect(columns.allSatisfy { $0.options.isEmpty })
}

@Test func rawRepresentableEnumsEncodeAsRawValues() throws {
    enum Status: String, Codable { case active }
    struct Account: Codable, Equatable { var status: Status }
    let row: Row = try RowEncoder().encode(Account(status: .active))
    #expect(row.columns == [Row.Column("status", affinity: .text, options: [.notNull])])
    #expect(row.values == [.text("active")])
    #expect(try RowDecoder().decode(Account.self, from: row) == Account(status: .active))
}

@Test func decimalsKeepEveryDigit() throws {
    struct Price: Codable, Equatable { var amount: Decimal }
    let price: Price = Price(amount: Decimal(string: "12345678901234567890.123456789")!)
    let row: Row = try RowEncoder().encode(price)
    #expect(row.columns == [Row.Column("amount", affinity: .text, options: [.notNull])])
    #expect(row.values == [.text("12345678901234567890.123456789")])
    #expect(try RowDecoder().decode(Price.self, from: row) == price)
}

@Test func datesRoundTripExactly() throws {
    struct Event: Codable, Equatable { var at: Date; var history: [Date] }
    let date: Date = Date(timeIntervalSinceReferenceDate: 787_654_321.123456789)
    let event: Event = Event(at: date, history: [date])
    let row: Row = try RowEncoder().encode(event)
    #expect(row["at"] == .date(date))
    #expect(try RowDecoder().decode(Event.self, from: row) == event)
}

@Test func datesDecodeFromStoredSeconds() throws {
    struct Event: Codable, Equatable { var at: Date }
    let row: Row = ["at": .real(787_654_321.5)]
    #expect(try RowDecoder().decode(Event.self, from: row).at == Date(timeIntervalSinceReferenceDate: 787_654_321.5))
}

@Test func allTypesRoundTrip() throws {
    let row: Row = try RowEncoder().encode(allTypes)
    #expect(row["createdAt"] == .date(allTypes.createdAt))
    #expect(row["address"].map { if case .json = $0 { true } else { false } } == true)
    #expect(try RowDecoder().decode(AllTypes.self, from: row) == allTypes)
}

@Test func uniqueMarksTheColumn() throws {
    struct Account: Codable, Equatable {
        @Unique var email: String
        @Unique var phone: String?
    }
    let account: Account = Account(email: "ada@example.com", phone: nil)
    let row: Row = try RowEncoder().encode(account)
    #expect(row.columns == [
        Row.Column("email", affinity: .text, options: [.unique, .notNull]),
        Row.Column("phone", options: [.unique]),
    ])
    #expect(try RowDecoder().decode(Account.self, from: row) == account)
}

@Test func roundTrips() throws {
    let row: Row = try RowEncoder().encode(user)
    #expect(try RowDecoder().decode(User.self, from: row) == user)
}

@Test func missingOptionalColumnDecodesAsNil() throws {
    var row: Row = try RowEncoder().encode(user)
    row["nickname"] = nil
    #expect(row["nickname"] == nil)
    #expect(try RowDecoder().decode(User.self, from: row).nickname == nil)
}

@Test func missingRequiredColumnThrows() throws {
    var row: Row = try RowEncoder().encode(user)
    row["firstName"] = nil
    #expect(throws: DecodingError.self) { try RowDecoder().decode(User.self, from: row) }
}

@Test func nestedValuesAreStoredAsJSON() throws {
    struct Address: Codable, Equatable { var street: String; var city: String }
    struct Customer: Codable, Equatable {
        var address: Address
        var previous: Address?
        var missing: Address?
        var tags: [String]
        var scores: [String: Int]
    }
    let customer: Customer = Customer(
        address: Address(street: "1 Main", city: "Paris"),
        previous: Address(street: "2 Side", city: "Lyon"),
        missing: nil,
        tags: ["a", "b"],
        scores: ["math": 90]
    )
    let row: Row = try RowEncoder().encode(customer)
    #expect(row["address"] == .json(#"{"city":"Paris","street":"1 Main"}"#))
    #expect(row["previous"] == .json(#"{"city":"Lyon","street":"2 Side"}"#))
    #expect(row["missing"] == Row.Value.null)
    #expect(row["tags"] == .json(#"["a","b"]"#))
    #expect(row["scores"] == .json(#"{"math":90}"#))
    #expect(row.columns[0] == Row.Column("address", affinity: .blob, options: [.notNull, .json]))
    // A nil nested value gets the same column facts as a present one, so the rows of one type match.
    #expect(row.columns[2] == Row.Column("missing", affinity: .blob, options: [.json]))
    #expect(row.columns[1] == Row.Column("previous", affinity: .blob, options: [.json]))
    #expect(try RowDecoder().decode(Customer.self, from: row) == customer)
}

@Test func typeMismatchThrows() {
    struct Number: Codable { var value: Int }
    let row: Row = ["value": "text"]
    #expect(throws: DecodingError.self) { try RowDecoder().decode(Number.self, from: row) }
}
