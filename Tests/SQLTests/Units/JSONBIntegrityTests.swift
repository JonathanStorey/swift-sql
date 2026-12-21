import Foundation
@testable import SQL
import Testing

@Suite struct JSONBIntegrityTests {
    @Test func integerWidthsMatchSQLiteBytes() throws {
        let sqlite = SQLite()
        let encoder = JSONBEncoder()
        func check<T: FixedWidthInteger & Encodable>(_ value: T) throws {
            #expect(try encoder.encode(value) == sqlite.jsonb(String(value)))
        }
        for value in Int8.min...Int8.max { try check(value) }
        for value in UInt8.min...UInt8.max { try check(value) }
        // Cross every decimal width and the 11/12-byte JSONB header boundary.
        var power: Int128 = 1
        for width in 1...39 {
            for value in [power - 1, power, power + 1] {
                try check(value)
                try check(-value)
                try check(UInt128(value))
            }
            if width < 39 { power *= 10 }
        }
        try check(Int128.min)
        try check(UInt128.max)
    }

    @Test func integerArraysMatchSQLite() throws {
        let sqlite = SQLite()
        func check<T: FixedWidthInteger & Codable>(_ type: T.Type) throws {
            let values: [T] = [.min, 0, 1, .max]
            let text = "[" + values.map { String($0) }.joined(separator: ",") + "]"
            let expected = sqlite.jsonb(text)
            let encoded = try JSONBEncoder().encode(values)
            let inspection = sqlite.inspect(encoded)
            #expect(inspection.isValid)
            #expect(inspection.json == sqlite.inspect(expected).json)
            #expect(try JSONBDecoder().decode([T].self, from: expected) == values)
            let nested = try JSONBEncoder().encode([[], values, []])
            #expect(sqlite.inspect(nested).json == sqlite.inspect(sqlite.jsonb("[[],\(text),[]]")).json)
        }
        try check(Int.self)
        try check(Int8.self)
        try check(Int16.self)
        try check(Int32.self)
        try check(Int64.self)
        try check(Int128.self)
        try check(UInt.self)
        try check(UInt8.self)
        try check(UInt16.self)
        try check(UInt32.self)
        try check(UInt64.self)
        try check(UInt128.self)
    }

    @Test func sqliteIntegerBoundaries() throws {
        let sqlite = SQLite()
        func check<T: FixedWidthInteger & Codable>(_ value: T, _ token: String) throws {
            let decoded = try JSONBDecoder().decode(T.self, from: sqlite.jsonb(token))
            #expect(decoded == value)
            // SQLite canonical integer tokens use the same minimal scalar header.
            #expect(try JSONBEncoder().encode(decoded) == sqlite.jsonb(String(value)))
        }
        try check(Int64.min, "-9223372036854775808.0")
        try check(Int64.max, "92233720368547758070e-1")
        try check(UInt64.max, "1844674407370955161.5e1")
        try check(UInt64.max, "0xFFFFFFFFFFFFFFFF")
        try check(Int128.min, "\(Int128.min).00")
        try check(UInt128.max, "\(UInt128.max)e0")
        try check(Int8.min, "-1.28E+2")
        try check(UInt8.max, ".255e3")
        try check(UInt64.zero, "-0.0e9999999999999999999999")
        try check(Int64(9_007_199_254_740_993), "900719925474099300e-2")
    }

    @Test func rejectFractionsAndOverflowFromSQLite() {
        let sqlite = SQLite()
        let decoder = JSONBDecoder()
        for token in ["1.00000000000000000001", "9007199254740993.5", "1e-999", "1e999",
                      "1e-9223372036854775808", "1e9223372036854775807",
                      "-9223372036854775809.0", "9223372036854775808.0"] {
            let bytes = sqlite.jsonb(token)
            #expect(throws: DecodingError.self) { try decoder.decode(Int64.self, from: bytes) }
        }
        for token in ["-1.0", "18446744073709551616.0"] {
            let bytes = sqlite.jsonb(token)
            #expect(throws: DecodingError.self) { try decoder.decode(UInt64.self, from: bytes) }
        }
    }

    struct Containers: Encodable {
        enum Key: CodingKey { case left, right, child }
        let interleaved: Bool
        let keyed: Bool

        func encode(to encoder: any Encoder) throws {
            var root = encoder.container(keyedBy: Key.self)
            if keyed {
                var left = root.nestedContainer(keyedBy: Key.self, forKey: .left)
                if interleaved { try root.encode(1, forKey: .right) }
                _ = left.nestedUnkeyedContainer(forKey: .child)
            } else {
                var left = root.nestedUnkeyedContainer(forKey: .left)
                if interleaved { try root.encode(1, forKey: .right) }
                _ = left.nestedContainer(keyedBy: Key.self)
            }
            if !interleaved { try root.encode(1, forKey: .right) }
        }
    }

    @Test(arguments: [true, false])
    func compareContainersAgainstSQLite(keyed: Bool) throws {
        let sqlite = SQLite()
        let json = keyed ? #"{"left":{"child":[]},"right":1}"# : #"{"left":[{}],"right":1}"#
        let reference = sqlite.inspect(sqlite.jsonb(json))
        let output = try JSONBEncoder().encode(Containers(interleaved: false, keyed: keyed))
        let actual = sqlite.inspect(output)
        #expect(reference.isValid && actual.isValid)
        #expect(actual.json == reference.json)
        #expect(throws: EncodingError.self) {
            try JSONBEncoder().encode(Containers(interleaved: true, keyed: keyed))
        }
    }

    struct DelayedSuper: Encodable {
        func encode(to encoder: any Encoder) throws {
            var root = encoder.container(keyedBy: Containers.Key.self)
            let child = root.superEncoder(forKey: .left)
            try root.encode(1, forKey: .right)
            var scalar = child.singleValueContainer()
            try scalar.encode(2)
        }
    }

    @Test func delayedSuperEncoderThrows() {
        #expect(throws: EncodingError.self) { try JSONBEncoder().encode(DelayedSuper()) }
    }
}

// MARK: Codec regressions (JSON-001, JSON-002)

extension JSONBIntegrityTests {
    /// JSON-001: an integral token written as a decimal decodes exactly, never through Double.
    @Test func wideIntegralFloatingTokenIsExact() throws {
        let data: Data = SQLite().jsonb("9007199254740993.0")
        #expect(try JSONBDecoder().decode(Int64.self, from: data) == 9_007_199_254_740_993)
    }

    struct Interleaved: Encodable {
        enum Key: String, CodingKey { case left, right, child }
        func encode(to encoder: any Encoder) throws {
            var root: KeyedEncodingContainer<Key> = encoder.container(keyedBy: Key.self)
            var left: KeyedEncodingContainer<Key> = root.nestedContainer(keyedBy: Key.self, forKey: .left)
            try root.encode(1, forKey: .right)
            var array: any UnkeyedEncodingContainer = left.nestedUnkeyedContainer(forKey: .child)
            try array.encode(2)
        }
    }

    /// JSON-002: writing to a container after a later sibling throws instead of producing invalid JSONB.
    @Test func outOfOrderContainerThrows() {
        #expect(throws: EncodingError.self) { try JSONBEncoder().encode(Interleaved()) }
    }
}
