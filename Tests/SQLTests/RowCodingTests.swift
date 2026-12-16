import Foundation
import SQL
import Testing

private struct User: Codable, Identifiable, Equatable {
    var id: UUID
    @Indexed var ssn: String
    var firstName: String
    var lastName: String
    var nickname: String?
    var age: Int
    var isActive: Bool
    var createdAt: Date
}

private var user: User {
    User(
        id: UUID(uuidString: "E621E1F8-C36C-495A-93FC-0C247A3E6E5F")!,
        ssn: "123-45-6789",
        firstName: "Ada",
        lastName: "Lovelace",
        nickname: nil,
        age: 36,
        isActive: true,
        createdAt: Date(timeIntervalSince1970: 1_700_000_000)
    )
}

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
        .real(1_700_000_000),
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

@Test func nestedValuesThrow() {
    struct Address: Codable { var street: String }
    struct Customer: Codable { var address: Address }
    #expect(throws: EncodingError.self) { try RowEncoder().encode(Customer(address: Address(street: "Main"))) }
}

@Test func arraysThrow() {
    struct Tagged: Codable { var tags: [String] }
    #expect(throws: EncodingError.self) { try RowEncoder().encode(Tagged(tags: ["a"])) }
}

@Test func typeMismatchThrows() {
    struct Number: Codable { var value: Int }
    let row: Row = ["value": "text"]
    #expect(throws: DecodingError.self) { try RowDecoder().decode(Number.self, from: row) }
}
