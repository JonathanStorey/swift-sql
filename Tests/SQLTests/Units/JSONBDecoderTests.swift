import Foundation
@testable import SQL
import Testing
import Versioning

@Suite struct JSONBDecoderTests {
    let sqlite: SQLite = SQLite()

    // MARK: Round trips

    @Test func person() throws {
        try roundTrip(SQLTests.person)
    }

    @Test func order() throws {
        try roundTrip(SQLTests.order)
    }

    @Test func everything() throws {
        try roundTrip(SQLTests.everything)
    }

    @Test func topLevelValues() throws {
        try roundTrip([SQLTests.order, SQLTests.order])
        try roundTrip(42)
        try roundTrip("hi")
        try roundTrip(Int?.none)
        try roundTrip([Decimal(string: "19.99")!, Decimal(42), Decimal(string: "-0.000123456789012345678901234567")!])
    }

    /// Decodes both our JSONB and SQLite's own `jsonb()` of `JSONEncoder` text, which stores escaped strings
    /// (such as base64's `\/`) as escaped text.
    private func roundTrip<T: Codable & Equatable>(_ value: T, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let ours: Data = try JSONBEncoder().encode(value)
        #expect(try JSONBDecoder().decode(T.self, from: ours) == value, sourceLocation: sourceLocation)
        let json: String = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        let sqlites: Data = sqlite.jsonb(json)
        #expect(try JSONBDecoder().decode(T.self, from: sqlites) == value, sourceLocation: sourceLocation)
    }

    // MARK: SQLite's other forms

    @Test func json5() throws {
        struct Values: Decodable, Equatable {
            var hex: Int
            var negativeHex: Int
            var half: Double
            var whole: Double
            var plus: Int
            var quote: String
            var infinity: Double
            var escapes: String
            var surrogates: String
        }
        let blob: Data = sqlite.jsonb(#"{"hex":0x1F,"negativeHex":-0x10,"half":.5,"whole":5.,"plus":+7,"quote":'it\'s',"infinity":Infinity,"escapes":"a\tbé\x41","surrogates":"😀"}"#)
        let expected: Values = Values(hex: 31, negativeHex: -16, half: 0.5, whole: 5, plus: 7, quote: "it's", infinity: .infinity, escapes: "a\tbéA", surrogates: "😀")
        #expect(try JSONBDecoder().decode(Values.self, from: blob) == expected)
    }

    // MARK: JSONRepresentation

    /// The direct read gives what `JSONRepresentation.init(from:)` gives through `JSONDecoder`, number spelling
    /// included, from our JSONB and from SQLite's.
    @Test func representationMatchesJSONDecoder() throws {
        let texts: [String] = [
            #"{"id":"n1","title":"Groceries","body":"","likes":3}"#,
            #"[null,true,false,0,-0,7,-42,9223372036854775807,-9223372036854775808,18446744073709551615]"#,
            #"[123456789012345678901234567890,0.5,-2.25,0.1,1e2,2.50,8.0,1E-7,3.14159265358979323846264338327950288]"#,
            #"{"nested":{"list":[{"a":[]},{}],"text":"tab\tquote\"slash\/é😀\u00e9"},"empty":""}"#,
        ]
        for text: String in texts {
            let expected: JSONRepresentation = try JSONDecoder().decode(JSONRepresentation.self, from: Data(text.utf8))
            #expect(try JSONBDecoder().decode(JSONRepresentation.self, from: JSONBEncoder().encode(parsing: text)) == expected, "\(text)")
            #expect(try JSONBDecoder().decode(JSONRepresentation.self, from: sqlite.jsonb(text)) == expected, "\(text) through SQLite")
        }
    }

    @Test func representationKeepsKeyOrder() throws {
        let text: String = #"{"b":1,"a":{"d":2,"c":3}}"#
        #expect(try JSONBDecoder().decode(JSONRepresentation.self, from: JSONBEncoder().encode(parsing: text)).description == text)
    }

    @Test func representationReadsJSON5() throws {
        let blob: Data = sqlite.jsonb(#"{"hex":0x1F,"half":.5,"whole":5.,"plus":+7,"quote":'it\'s'}"#)
        let expected: JSONRepresentation = ["hex": 31, "half": 0.5, "whole": 5, "plus": 7, "quote": "it's"]
        #expect(try JSONBDecoder().decode(JSONRepresentation.self, from: blob) == expected)
    }

    @Test func representationAsAProperty() throws {
        struct Holder: Codable, Equatable {
            var name: String
            var extra: JSONRepresentation
        }
        let holder: Holder = Holder(name: "x", extra: ["list": [1, "two", nil], "flag": true])
        #expect(try JSONBDecoder().decode(Holder.self, from: JSONBEncoder().encode(holder)) == holder)
    }

    @Test func keysInAnyOrder() throws {
        struct Written: Encodable {
            var b: Int = 1
            var a: String = "x"
            var c: Bool = true
        }
        struct Read: Decodable, Equatable {
            var c: Bool
            var a: String
        }
        let blob: Data = try JSONBEncoder().encode(Written())
        #expect(try JSONBDecoder().decode(Read.self, from: blob) == Read(c: true, a: "x"))
    }

    @Test func numbersConvertWhenExact() throws {
        let blob: Data = try JSONBEncoder().encode([1.0, 2.5])
        #expect(try JSONBDecoder().decode([Double].self, from: try JSONBEncoder().encode([1, 2])) == [1, 2])
        #expect(try JSONBDecoder().decode([Int].self, from: try JSONBEncoder().encode([1.0])) == [1])
        #expect(throws: DecodingError.self) { try JSONBDecoder().decode([Int].self, from: blob) }
    }

    @Test func failedElementCanBeRetried() throws {
        // A heterogeneous array, decoded by trying one type and then another.
        struct Mixed: Decodable {
            var values: [String] = []
            init(from decoder: any Decoder) throws {
                var container: any UnkeyedDecodingContainer = try decoder.unkeyedContainer()
                while !container.isAtEnd {
                    if let text: String = try? container.decode(String.self) {
                        values.append(text)
                    } else {
                        values.append(String(try container.decode(Int.self)))
                    }
                }
            }
        }
        let blob: Data = sqlite.jsonb(#"["a",1,"b",2]"#)
        #expect(try JSONBDecoder().decode(Mixed.self, from: blob).values == ["a", "1", "b", "2"])
    }

    // MARK: Errors

    @Test func missingKey() throws {
        let blob: Data = try JSONBEncoder().encode(["firstName": "Ada"])
        let error: DecodingError? = #expect(throws: DecodingError.self) { try JSONBDecoder().decode(Person.self, from: blob) }
        #expect(kind(error) == "keyNotFound")
    }

    @Test func nullForNonOptional() throws {
        struct Value: Decodable { var a: Int }
        let blob: Data = try JSONBEncoder().encode(["a": Int?.none])
        let error: DecodingError? = #expect(throws: DecodingError.self) { try JSONBDecoder().decode(Value.self, from: blob) }
        #expect(kind(error) == "valueNotFound")
    }

    @Test func wrongType() throws {
        struct Value: Decodable { var a: Int }
        let blob: Data = try JSONBEncoder().encode(["a": "x"])
        let error: DecodingError? = #expect(throws: DecodingError.self) { try JSONBDecoder().decode(Value.self, from: blob) }
        #expect(kind(error) == "typeMismatch")
    }

    @Test func overflow() throws {
        let blob: Data = try JSONBEncoder().encode(300)
        let error: DecodingError? = #expect(throws: DecodingError.self) { try JSONBDecoder().decode(Int8.self, from: blob) }
        #expect(kind(error) == "dataCorrupted")
        #expect(try JSONBDecoder().decode(Int64.self, from: try JSONBEncoder().encode(Int64.min)) == .min)
    }

    @Test func corruptedData() throws {
        let blob: Data = try JSONBEncoder().encode(SQLTests.person)
        #expect(throws: DecodingError.self) { try JSONBDecoder().decode(Person.self, from: blob.dropLast()) }
        #expect(throws: DecodingError.self) { try JSONBDecoder().decode(Person.self, from: blob + [0]) }
        #expect(throws: DecodingError.self) { try JSONBDecoder().decode(Person.self, from: Data()) }
    }

    private func kind(_ error: DecodingError?) -> String {
        switch error {
        case .keyNotFound?: "keyNotFound"
        case .valueNotFound?: "valueNotFound"
        case .typeMismatch?: "typeMismatch"
        case .dataCorrupted?: "dataCorrupted"
        default: "none"
        }
    }
}
