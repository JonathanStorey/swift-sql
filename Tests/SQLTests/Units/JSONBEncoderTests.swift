import Foundation
import SQL
import Testing

/// Every blob is checked by SQLite itself: `json_valid(blob, 8)` is its strict JSONB validator, and `json(blob)`
/// is the JSON text SQLite reads it as.
@Suite struct JSONBEncoderTests {
    let sqlite: SQLite = SQLite()

    @Test func sqliteSupportsJSONB() {
        #expect(SQLite.version >= 3_045_000, "JSONB needs SQLite 3.45 or later; found \(SQLite.version).")
    }

    // MARK: Exact bytes

    @Test func scalars() throws {
        let encoder: JSONBEncoder = JSONBEncoder()
        #expect([UInt8](try encoder.encode(Int?.none)) == [0x00])
        #expect([UInt8](try encoder.encode(true)) == [0x01])
        #expect([UInt8](try encoder.encode(false)) == [0x02])
        #expect([UInt8](try encoder.encode(42)) == [0x23, 0x34, 0x32])
        #expect([UInt8](try encoder.encode(-7)) == [0x23, 0x2D, 0x37])
        #expect([UInt8](try encoder.encode(1.5)) == [0x35, 0x31, 0x2E, 0x35])
        #expect([UInt8](try encoder.encode("hi")) == [0x27, 0x68, 0x69])
        // A quote needs escaping in JSON, so the text is TEXTRAW (type 10), which SQLite escapes when rendering.
        #expect([UInt8](try encoder.encode("a\"b")) == [0x3A, 0x61, 0x22, 0x62])
        // Twelve bytes no longer fit in the header's size nibble: 0xC means a one-byte size follows.
        #expect([UInt8](try encoder.encode("abcdefghijkl")) == [0xC7, 12] + Array("abcdefghijkl".utf8))
    }

    @Test func containers() throws {
        let encoder: JSONBEncoder = JSONBEncoder()
        // Arrays and objects carry a 4-byte big-endian size (0xE), filled in when they close.
        #expect([UInt8](try encoder.encode([1, 2])) == [0xEB, 0, 0, 0, 4, 0x13, 0x31, 0x13, 0x32])
        #expect([UInt8](try encoder.encode([Int]())) == [0xEB, 0, 0, 0, 0])
        #expect([UInt8](try encoder.encode([String: Int]())) == [0xEC, 0, 0, 0, 0])
        // A value that asks for no container at all is an empty object too, as with JSONEncoder.
        #expect([UInt8](try encoder.encode(Empty())) == [0x0C])
    }

    // MARK: SQLite's reading

    @Test func keyOrderIsPreserved() throws {
        struct Pair: Encodable {
            var b: Int = 1
            var a: String = "x"
        }
        let blob: Data = try JSONBEncoder().encode(Pair())
        #expect(sqlite.inspect(blob) == (true, #"{"b":1,"a":"x"}"#))
    }

    @Test func escapedText() throws {
        let blob: Data = try JSONBEncoder().encode("quote \" slash \\ tab \t newline \n")
        #expect(sqlite.inspect(blob) == (true, #""quote \" slash \\ tab \t newline \n""#))
    }

    @Test func decimalKeepsEveryDigit() throws {
        let blob: Data = try JSONBEncoder().encode([Decimal(string: "19.99")!, Decimal(42), Decimal(string: "-0.000123456789012345678901234567")!])
        #expect(sqlite.inspect(blob) == (true, "[19.99,42,-0.000123456789012345678901234567]"))
    }

    @Test func person() throws {
        try roundTrip(SQLTests.person)
    }

    @Test func order() throws {
        try roundTrip(SQLTests.order)
    }

    @Test func everything() throws {
        try roundTrip(SQLTests.everything)
    }

    @Test func topLevelArrayOfDocuments() throws {
        try roundTrip([SQLTests.order, SQLTests.order])
    }

    /// The blob is strictly valid JSONB, and the JSON SQLite renders from it decodes to the original value.
    private func roundTrip<T: Codable & Equatable>(_ value: T, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let blob: Data = try JSONBEncoder().encode(value)
        let inspected: (isValid: Bool, json: String?) = sqlite.inspect(blob)
        #expect(inspected.isValid, "SQLite rejected the JSONB.", sourceLocation: sourceLocation)
        let json: String = try #require(inspected.json, sourceLocation: sourceLocation)
        #expect(try JSONDecoder().decode(T.self, from: Data(json.utf8)) == value, sourceLocation: sourceLocation)
    }

    // MARK: Hand-written encode(to:)

    @Test func repeatedContainerContinuesTheSameObject() throws {
        // As superclass encoding does: the parent and the child each ask for the keyed container.
        struct Twice: Encodable {
            func encode(to encoder: any Encoder) throws {
                var first: KeyedEncodingContainer<Key> = encoder.container(keyedBy: Key.self)
                try first.encode(1, forKey: "a")
                var second: KeyedEncodingContainer<Key> = encoder.container(keyedBy: Key.self)
                try second.encode(2, forKey: "b")
            }
        }
        #expect(sqlite.inspect(try JSONBEncoder().encode(Twice())) == (true, #"{"a":1,"b":2}"#))
    }

    @Test func nestedContainers() throws {
        struct Nested: Encodable {
            func encode(to encoder: any Encoder) throws {
                var outer: KeyedEncodingContainer<Key> = encoder.container(keyedBy: Key.self)
                var list: any UnkeyedEncodingContainer = outer.nestedUnkeyedContainer(forKey: "list")
                try list.encode(1)
                var inner: KeyedEncodingContainer<Key> = list.nestedContainer(keyedBy: Key.self)
                try inner.encode(true, forKey: "flag")
                try list.encodeNil()
                try outer.encode("after", forKey: "next")
            }
        }
        #expect(sqlite.inspect(try JSONBEncoder().encode(Nested())) == (true, #"{"list":[1,{"flag":true},null],"next":"after"}"#))
    }

    @Test func writingToAClosedContainerThrows() throws {
        struct OutOfOrder: Encodable {
            func encode(to encoder: any Encoder) throws {
                var outer: KeyedEncodingContainer<Key> = encoder.container(keyedBy: Key.self)
                var first: KeyedEncodingContainer<Key> = outer.nestedContainer(keyedBy: Key.self, forKey: "first")
                _ = outer.nestedContainer(keyedBy: Key.self, forKey: "second")
                try first.encode(1, forKey: "late")
            }
        }
        #expect(throws: EncodingError.self) { try JSONBEncoder().encode(OutOfOrder()) }
    }

    @Test func nonFiniteNumbersThrow() {
        #expect(throws: EncodingError.self) { try JSONBEncoder().encode(Double.nan) }
        #expect(throws: EncodingError.self) { try JSONBEncoder().encode([Float.infinity]) }
        #expect(throws: EncodingError.self) { try JSONBEncoder().encode(Decimal.nan) }
    }
}

/// A value that encodes nothing, which becomes an empty object.
private struct Empty: Encodable {
    func encode(to encoder: any Encoder) throws {}
}

/// A key written by hand in an `encode(to:)`.
private struct Key: CodingKey, ExpressibleByStringLiteral {
    let stringValue: String
    var intValue: Int? { nil }

    init(stringValue: String) { self.stringValue = stringValue }
    init(stringLiteral value: String) { self.stringValue = value }
    init?(intValue: Int) { nil }
}
