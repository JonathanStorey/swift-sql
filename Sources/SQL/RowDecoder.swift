import Foundation

/// Decodes a `Decodable` value from a ``Row``, reading one column per top-level key.
///
///     let user: User = try RowDecoder().decode(User.self, from: row)
///
/// A missing column decodes like `NULL`, so `Optional` properties become `nil` and anything else
/// throws `DecodingError.valueNotFound`. Values convert back the same way ``RowEncoder`` stores them,
/// including nested values from ``Row/Value/json(_:)`` columns.
public struct RowDecoder {
    /// Shared by every nested JSON value this decoder reads; creating one per value is costly.
    private let jsonDecoder: JSONDecoder = JSONDecoder()

    public init() {}

    public func decode<T: Decodable>(_ type: T.Type, from row: Row) throws -> T {
        try T(from: RowDecoding(row: row, jsonDecoder: jsonDecoder))
    }
}

/// The top-level `Decoder`. A row is keyed by column, so only `container(keyedBy:)` succeeds.
///
/// A class so its containers share `lastIndex`, the cursor behind the positional lookup in `index(of:)`.
private final class RowDecoding: Decoder {
    let row: Row
    let codingPath: [any CodingKey] = []
    let userInfo: [CodingUserInfoKey: Any] = [:]

    /// The index of the most recently found column; `-1` before the first lookup.
    private var lastIndex: Int = -1

    let jsonDecoder: JSONDecoder

    init(row: Row, jsonDecoder: JSONDecoder) {
        self.row = row
        self.jsonDecoder = jsonDecoder
    }

    /// The index of the column named `name`, or `nil` when the row has no such column.
    ///
    /// Synthesized `init(from:)` asks for keys in declaration order, which is the order ``RowEncoder``
    /// wrote them and `SELECT *` returns them. So the last column found (for the `contains`, `decodeNil`,
    /// `decode` sequence of an optional) and the one after it are checked first, making a whole row O(n).
    /// Any other order falls back to a scan.
    func index(of name: String) -> Int? {
        let columns: [Row.Column] = row.columns
        if lastIndex >= 0 && columns[lastIndex].name == name {
            return lastIndex
        }
        let next: Int = lastIndex + 1
        if next < columns.count && columns[next].name == name {
            lastIndex = next
            return next
        }
        guard let index: Int = columns.firstIndex(where: { $0.name == name }) else { return nil }
        lastIndex = index
        return index
    }

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        KeyedDecodingContainer(RowKeyedDecodingContainer<Key>(decoding: self))
    }

    func unkeyedContainer() throws -> any UnkeyedDecodingContainer {
        throw DecodingError.typeMismatch(Row.self, .init(codingPath: [], debugDescription: "A row can only be decoded as a keyed container."))
    }

    func singleValueContainer() throws -> any SingleValueDecodingContainer {
        throw DecodingError.typeMismatch(Row.self, .init(codingPath: [], debugDescription: "A row can only be decoded as a keyed container."))
    }
}

/// Reads one column per key. Every `decode` overload hands its column to a ``ColumnDecoding``.
private struct RowKeyedDecodingContainer<Key: CodingKey>: KeyedDecodingContainerProtocol {
    let decoding: RowDecoding
    var codingPath: [any CodingKey] { [] }
    var allKeys: [Key] { decoding.row.columns.compactMap { Key(stringValue: $0.name) } }

    /// The column's value, or `nil` when the row has no such column.
    private func value(_ key: Key) -> Row.Value? {
        decoding.index(of: key.stringValue).map { decoding.row.values[$0] }
    }

    func contains(_ key: Key) -> Bool { value(key) != nil }
    func decodeNil(forKey key: Key) throws -> Bool { (value(key) ?? .null) == .null }

    /// A missing column reads as `.null`.
    private func column(_ key: Key) -> ColumnDecoding {
        ColumnDecoding(value: value(key) ?? .null, key: key, jsonDecoder: decoding.jsonDecoder)
    }

    func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool { try column(key).decode(type) }
    func decode(_ type: String.Type, forKey key: Key) throws -> String { try column(key).decode(type) }
    func decode(_ type: Double.Type, forKey key: Key) throws -> Double { try column(key).decode(type) }
    func decode(_ type: Float.Type, forKey key: Key) throws -> Float { try column(key).decode(type) }
    func decode(_ type: Int.Type, forKey key: Key) throws -> Int { try column(key).decode(type) }
    func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 { try column(key).decode(type) }
    func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 { try column(key).decode(type) }
    func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 { try column(key).decode(type) }
    func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 { try column(key).decode(type) }
    func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt { try column(key).decode(type) }
    func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 { try column(key).decode(type) }
    func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 { try column(key).decode(type) }
    func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 { try column(key).decode(type) }
    func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 { try column(key).decode(type) }
    func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T { try column(key).decode(type) }

    func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type, forKey key: Key) throws -> KeyedDecodingContainer<NestedKey> {
        try column(key).container(keyedBy: type)
    }

    func nestedUnkeyedContainer(forKey key: Key) throws -> any UnkeyedDecodingContainer {
        try column(key).unkeyedContainer()
    }

    func superDecoder() throws -> any Decoder {
        throw DecodingError.typeMismatch(Row.self, .init(codingPath: [], debugDescription: "Rows do not support super decoders."))
    }

    func superDecoder(forKey key: Key) throws -> any Decoder {
        throw DecodingError.typeMismatch(Row.self, .init(codingPath: [key], debugDescription: "Rows do not support super decoders."))
    }
}

/// Decodes one column's value. It is its own single-value container, so `Optional` and ``Indexed``
/// re-enter through `singleValueContainer()` and read the same column.
private struct ColumnDecoding: Decoder, SingleValueDecodingContainer {
    let value: Row.Value
    let key: any CodingKey
    let jsonDecoder: JSONDecoder
    /// Built only when read, which in practice means only when reporting an error.
    var codingPath: [any CodingKey] { [key] }
    var userInfo: [CodingUserInfoKey: Any] { [:] }

    // MARK: Decoder

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        throw DecodingError.typeMismatch(type, .init(codingPath: codingPath, debugDescription: "A column cannot hold nested values."))
    }

    func unkeyedContainer() throws -> any UnkeyedDecodingContainer {
        throw DecodingError.typeMismatch([Any].self, .init(codingPath: codingPath, debugDescription: "A column cannot hold arrays."))
    }

    func singleValueContainer() throws -> any SingleValueDecodingContainer {
        self
    }

    // MARK: Values

    /// `valueNotFound` for NULL, `typeMismatch` for any other storage class.
    private func mismatch(_ type: Any.Type) -> DecodingError {
        let context: DecodingError.Context = .init(codingPath: codingPath, debugDescription: "Expected \(type), found \(value).")
        return value == .null ? .valueNotFound(type, context) : .typeMismatch(type, context)
    }

    /// Every integer type lands here, with an exact range check.
    private func decode<I: FixedWidthInteger>(integer type: I.Type) throws -> I {
        guard case .integer(let integer) = value else { throw mismatch(type) }
        guard let result: I = I(exactly: integer) else {
            throw DecodingError.dataCorrupted(.init(codingPath: codingPath, debugDescription: "\(integer) does not fit in \(type)."))
        }
        return result
    }

    func decodeNil() -> Bool { value == .null }
    func decode(_ type: Bool.Type) throws -> Bool { try decode(integer: Int64.self) != 0 }
    func decode(_ type: Int.Type) throws -> Int { try decode(integer: type) }
    func decode(_ type: Int8.Type) throws -> Int8 { try decode(integer: type) }
    func decode(_ type: Int16.Type) throws -> Int16 { try decode(integer: type) }
    func decode(_ type: Int32.Type) throws -> Int32 { try decode(integer: type) }
    func decode(_ type: Int64.Type) throws -> Int64 { try decode(integer: type) }
    func decode(_ type: UInt.Type) throws -> UInt { try decode(integer: type) }
    func decode(_ type: UInt8.Type) throws -> UInt8 { try decode(integer: type) }
    func decode(_ type: UInt16.Type) throws -> UInt16 { try decode(integer: type) }
    func decode(_ type: UInt32.Type) throws -> UInt32 { try decode(integer: type) }
    func decode(_ type: UInt64.Type) throws -> UInt64 { try decode(integer: type) }
    func decode(_ type: Float.Type) throws -> Float { Float(try decode(Double.self)) }

    func decode(_ type: Double.Type) throws -> Double {
        switch value {
        case .real(let real): real
        case .integer(let integer): Double(integer)  // SQLite can hand back whole numbers as integers.
        default: throw mismatch(type)
        }
    }

    func decode(_ type: String.Type) throws -> String {
        switch value {
        case .text(let text), .json(let text): text
        default: throw mismatch(type)
        }
    }

    /// Primitives requested generically (through `Optional` or a wrapper) are routed to their overloads,
    /// and Foundation types are read back from their native column representation.
    ///
    /// Types are matched by metatype identity (a pointer comparison) rather than `is` casts; see `RowEncoder`.
    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        switch ObjectIdentifier(type) {
        case ObjectIdentifier(Bool.self): return try decode(Bool.self) as! T
        case ObjectIdentifier(String.self): return try decode(String.self) as! T
        case ObjectIdentifier(Double.self): return try decode(Double.self) as! T
        case ObjectIdentifier(Float.self): return try decode(Float.self) as! T
        case ObjectIdentifier(Int.self): return try decode(Int.self) as! T
        case ObjectIdentifier(Int8.self): return try decode(Int8.self) as! T
        case ObjectIdentifier(Int16.self): return try decode(Int16.self) as! T
        case ObjectIdentifier(Int32.self): return try decode(Int32.self) as! T
        case ObjectIdentifier(Int64.self): return try decode(Int64.self) as! T
        case ObjectIdentifier(UInt.self): return try decode(UInt.self) as! T
        case ObjectIdentifier(UInt8.self): return try decode(UInt8.self) as! T
        case ObjectIdentifier(UInt16.self): return try decode(UInt16.self) as! T
        case ObjectIdentifier(UInt32.self): return try decode(UInt32.self) as! T
        case ObjectIdentifier(UInt64.self): return try decode(UInt64.self) as! T
        case ObjectIdentifier([UInt8].self):
            guard case .blob(let bytes) = value else { throw mismatch(type) }
            return bytes as! T
        case ObjectIdentifier(Data.self):
            guard case .blob(let bytes) = value else { throw mismatch(type) }
            return Data(bytes) as! T
        case ObjectIdentifier(Date.self):
            switch value {
            case .date(let date): return date as! T
            // A raw stored date: seconds since 2001, Date's own value.
            case .real(let seconds): return Date(timeIntervalSinceReferenceDate: seconds) as! T
            case .integer(let seconds): return Date(timeIntervalSinceReferenceDate: Double(seconds)) as! T
            default: throw mismatch(type)
            }
        case ObjectIdentifier(UUID.self):
            guard let uuid: UUID = UUID(uuidString: try decode(String.self)) else {
                throw DecodingError.dataCorrupted(.init(codingPath: codingPath, debugDescription: "Invalid UUID: \(value)."))
            }
            return uuid as! T
        case ObjectIdentifier(URL.self):
            guard let url: URL = URL(string: try decode(String.self)) else {
                throw DecodingError.dataCorrupted(.init(codingPath: codingPath, debugDescription: "Invalid URL: \(value)."))
            }
            return url as! T
        case ObjectIdentifier(Decimal.self):
            let decimal: Decimal?
            switch value {
            case .text(let text): decimal = Decimal(string: text)
            case .integer(let integer): decimal = Decimal(integer)
            default: throw mismatch(type)
            }
            guard let decimal else {
                throw DecodingError.dataCorrupted(.init(codingPath: codingPath, debugDescription: "Invalid decimal: \(value)."))
            }
            return decimal as! T
        default:
            // Nested values were stored as JSON by RowEncoder.
            if case .json(let json) = value {
                return try jsonDecoder.decode(T.self, from: Data(json.utf8))
            }
            return try T(from: self)
        }
    }
}
