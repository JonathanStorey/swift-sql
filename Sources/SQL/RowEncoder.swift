import Foundation

/// Encodes a flat `Encodable` value into a ``Row``, one column per top-level key.
///
///     let row: Row = try RowEncoder().encode(user)
///
/// Besides each value, the encoder records what a table needs on ``Row/Column``:
/// - `affinity` from the Swift type: integers and `Bool` are `.integer`, `Double`/`Float` are `.real`,
///   `Date` is a ``Row/Value/date(_:)`` value with `.real` affinity,
///   `String`/`UUID`/`URL`/`Decimal` are `.text`, `Data`/`[UInt8]` are `.blob`. A `nil` optional keeps the affinity
///   of its declared type, and `RawRepresentable` enums use their raw value's.
/// - `.notNull` unless the property is `Optional` or its value is `nil`.
/// - `.primaryKey` on the `id` column of an `Identifiable` value.
/// - `.indexed` for properties wrapped in ``Indexed``.
///
/// A property that encodes as a keyed or unkeyed container, such as a struct, an array or a dictionary,
/// is stored as a ``Row/Value/json(_:)`` column with `.blob` affinity. Its JSON uses sorted keys
/// and Date's own representation, matching ``RowDecoder``.
public struct RowEncoder {
    /// Shared by every nested value this encoder stores as JSON; creating one per value is costly.
    private let jsonEncoder: JSONEncoder

    public init() {
        jsonEncoder = JSONEncoder()
        jsonEncoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    }

    public func encode<T: Encodable>(_ value: T) throws -> Row {
        let encoding: RowEncoding = RowEncoding(isIdentifiable: value is any Identifiable, jsonEncoder: jsonEncoder)
        try value.encode(to: encoding)
        return Row(columns: encoding.columns, values: encoding.values)
    }
}

/// The top-level `Encoder`. A row is keyed by column, so only `container(keyedBy:)` succeeds.
private final class RowEncoding: Encoder {
    let isIdentifiable: Bool
    let jsonEncoder: JSONEncoder
    var columns: [Row.Column] = []
    var values: [Row.Value] = []
    let codingPath: [any CodingKey] = []
    let userInfo: [CodingUserInfoKey: Any] = [:]

    init(isIdentifiable: Bool, jsonEncoder: JSONEncoder) {
        self.isIdentifiable = isIdentifiable
        self.jsonEncoder = jsonEncoder
    }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
        KeyedEncodingContainer(RowKeyedEncodingContainer<Key>(encoding: self, codingPath: []))
    }

    func unkeyedContainer() -> any UnkeyedEncodingContainer {
        ColumnEncoding(codingPath: [], isSupported: false)
    }

    func singleValueContainer() -> any SingleValueEncodingContainer {
        ColumnEncoding(codingPath: [], isSupported: false)
    }
}

/// Appends one column per key to a ``RowEncoding``.
///
/// Every `encode` and `encodeIfPresent` overload lands in `append(_:forKey:)`. Overriding `encodeIfPresent`
/// is what turns a `nil` optional into a `.null` column instead of silently skipping it.
private struct RowKeyedEncodingContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
    /// `nil` when this container sits inside a column, which a flat row cannot represent; every encode then throws.
    let encoding: RowEncoding?
    let codingPath: [any CodingKey]

    /// - Parameter affinity: The column's affinity when `value` turns out to be `nil`,
    ///   taken from the static type that `encodeIfPresent` was called with.
    private func append<T: Encodable>(_ value: T, forKey key: Key, affinity: Row.Column.Affinity? = nil) throws {
        let path: [any CodingKey] = codingPath + [key]
        guard let encoding else {
            throw EncodingError.invalidValue(value, .init(codingPath: path, debugDescription: "A column cannot hold nested values."))
        }
        let name: String = key.stringValue
        guard !encoding.columns.contains(where: { $0.name == name }) else {
            throw EncodingError.invalidValue(value, .init(codingPath: path, debugDescription: "Column \(name) was encoded twice."))
        }

        let column: ColumnEncoding = ColumnEncoding(codingPath: path, jsonEncoder: encoding.jsonEncoder)
        try column.encode(value)
        guard let rowValue: Row.Value = column.value else {
            throw EncodingError.invalidValue(value, .init(codingPath: path, debugDescription: "No value was encoded for column \(name)."))
        }

        var options: Set<Row.Column.Option> = column.options
        let isOptional: Bool = column.isOptional || T.self is any ExpressibleByNilLiteral.Type
        if !isOptional && rowValue != .null { options.insert(.notNull) }
        if encoding.isIdentifiable && name == "id" { options.insert(.primaryKey) }

        encoding.columns.append(Row.Column(name, affinity: column.affinity ?? affinity, options: options))
        encoding.values.append(rowValue)
    }

    func encodeNil(forKey key: Key) throws { try append(String?.none, forKey: key) }
    func encode(_ value: Bool, forKey key: Key) throws { try append(value, forKey: key) }
    func encode(_ value: String, forKey key: Key) throws { try append(value, forKey: key) }
    func encode(_ value: Double, forKey key: Key) throws { try append(value, forKey: key) }
    func encode(_ value: Float, forKey key: Key) throws { try append(value, forKey: key) }
    func encode(_ value: Int, forKey key: Key) throws { try append(value, forKey: key) }
    func encode(_ value: Int8, forKey key: Key) throws { try append(value, forKey: key) }
    func encode(_ value: Int16, forKey key: Key) throws { try append(value, forKey: key) }
    func encode(_ value: Int32, forKey key: Key) throws { try append(value, forKey: key) }
    func encode(_ value: Int64, forKey key: Key) throws { try append(value, forKey: key) }
    func encode(_ value: UInt, forKey key: Key) throws { try append(value, forKey: key) }
    func encode(_ value: UInt8, forKey key: Key) throws { try append(value, forKey: key) }
    func encode(_ value: UInt16, forKey key: Key) throws { try append(value, forKey: key) }
    func encode(_ value: UInt32, forKey key: Key) throws { try append(value, forKey: key) }
    func encode(_ value: UInt64, forKey key: Key) throws { try append(value, forKey: key) }
    func encode<T: Encodable>(_ value: T, forKey key: Key) throws { try append(value, forKey: key) }

    func encodeIfPresent(_ value: Bool?, forKey key: Key) throws { try append(value, forKey: key, affinity: .integer) }
    func encodeIfPresent(_ value: String?, forKey key: Key) throws { try append(value, forKey: key, affinity: .text) }
    func encodeIfPresent(_ value: Double?, forKey key: Key) throws { try append(value, forKey: key, affinity: .real) }
    func encodeIfPresent(_ value: Float?, forKey key: Key) throws { try append(value, forKey: key, affinity: .real) }
    func encodeIfPresent(_ value: Int?, forKey key: Key) throws { try append(value, forKey: key, affinity: .integer) }
    func encodeIfPresent(_ value: Int8?, forKey key: Key) throws { try append(value, forKey: key, affinity: .integer) }
    func encodeIfPresent(_ value: Int16?, forKey key: Key) throws { try append(value, forKey: key, affinity: .integer) }
    func encodeIfPresent(_ value: Int32?, forKey key: Key) throws { try append(value, forKey: key, affinity: .integer) }
    func encodeIfPresent(_ value: Int64?, forKey key: Key) throws { try append(value, forKey: key, affinity: .integer) }
    func encodeIfPresent(_ value: UInt?, forKey key: Key) throws { try append(value, forKey: key, affinity: .integer) }
    func encodeIfPresent(_ value: UInt8?, forKey key: Key) throws { try append(value, forKey: key, affinity: .integer) }
    func encodeIfPresent(_ value: UInt16?, forKey key: Key) throws { try append(value, forKey: key, affinity: .integer) }
    func encodeIfPresent(_ value: UInt32?, forKey key: Key) throws { try append(value, forKey: key, affinity: .integer) }
    func encodeIfPresent(_ value: UInt64?, forKey key: Key) throws { try append(value, forKey: key, affinity: .integer) }
    func encodeIfPresent<T: Encodable>(_ value: T?, forKey key: Key) throws {
        try append(value, forKey: key, affinity: Row.Column.Affinity(for: T.self))
    }

    func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type, forKey key: Key) -> KeyedEncodingContainer<NestedKey> {
        KeyedEncodingContainer(RowKeyedEncodingContainer<NestedKey>(encoding: nil, codingPath: codingPath + [key]))
    }

    func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer {
        ColumnEncoding(codingPath: codingPath + [key], isSupported: false)
    }

    func superEncoder() -> any Encoder {
        ColumnEncoding(codingPath: codingPath, isSupported: false)
    }

    func superEncoder(forKey key: Key) -> any Encoder {
        ColumnEncoding(codingPath: codingPath + [key], isSupported: false)
    }
}

/// Encodes one column's value. It is its own single-value container, so `Optional`, ``Indexed``
/// and other wrappers that re-enter through `singleValueContainer()` write to the same column.
///
/// Internal rather than private so that ``Indexed`` can mark its column.
final class ColumnEncoding: Encoder, SingleValueEncodingContainer, UnkeyedEncodingContainer {
    let codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any] = [:]
    /// `false` for containers a flat row cannot represent; every encode then throws.
    let isSupported: Bool

    private(set) var value: Row.Value?
    private(set) var affinity: Row.Column.Affinity?
    var options: Set<Row.Column.Option> = []
    var isOptional: Bool = false
    /// Set when the value asks for a keyed or unkeyed container: it is nested and will be stored as JSON.
    private var isNested: Bool = false

    /// Unkeyed containers are never supported, so nothing is ever counted.
    var count: Int { 0 }

    /// Stores nested values as JSON; `nil` only for unsupported containers, which never store anything.
    private let jsonEncoder: JSONEncoder?

    init(codingPath: [any CodingKey], jsonEncoder: JSONEncoder? = nil, isSupported: Bool = true) {
        self.codingPath = codingPath
        self.jsonEncoder = jsonEncoder
        self.isSupported = isSupported
    }

    // MARK: Encoder

    // A nested value: mark it, and hand back a container that throws on first use.
    // `encode(_:)` catches that and stores the whole value as JSON instead.

    func container<NestedKey: CodingKey>(keyedBy type: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> {
        isNested = true
        return KeyedEncodingContainer(RowKeyedEncodingContainer<NestedKey>(encoding: nil, codingPath: codingPath))
    }

    func unkeyedContainer() -> any UnkeyedEncodingContainer {
        isNested = true
        return ColumnEncoding(codingPath: codingPath, isSupported: false)
    }

    func singleValueContainer() -> any SingleValueEncodingContainer {
        self
    }

    // MARK: UnkeyedEncodingContainer (always unsupported)

    func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> {
        container(keyedBy: keyType)
    }

    func nestedUnkeyedContainer() -> any UnkeyedEncodingContainer {
        unkeyedContainer()
    }

    func superEncoder() -> any Encoder {
        ColumnEncoding(codingPath: codingPath, isSupported: false)
    }

    // MARK: Values

    /// The single place every value lands.
    private func store(_ value: Row.Value, affinity: Row.Column.Affinity?) throws {
        guard isSupported else {
            throw EncodingError.invalidValue(value, .init(codingPath: codingPath, debugDescription: "A column holds a single value; arrays and nested values are not supported."))
        }
        self.value = value
        self.affinity = affinity
    }

    /// Every integer type lands here; SQLite integers are 64-bit signed.
    private func store<I: BinaryInteger>(integer: I) throws {
        guard let value: Int64 = Int64(exactly: integer) else {
            throw EncodingError.invalidValue(integer, .init(codingPath: codingPath, debugDescription: "\(integer) does not fit in a 64-bit SQLite integer."))
        }
        try store(.integer(value), affinity: .integer)
    }

    func encodeNil() throws { try store(.null, affinity: nil) }
    func encode(_ value: Bool) throws { try store(.integer(value ? 1 : 0), affinity: .integer) }
    func encode(_ value: String) throws { try store(.text(value), affinity: .text) }
    func encode(_ value: Double) throws { try store(.real(value), affinity: .real) }
    func encode(_ value: Float) throws { try store(.real(Double(value)), affinity: .real) }
    func encode(_ value: Int) throws { try store(integer: value) }
    func encode(_ value: Int8) throws { try store(integer: value) }
    func encode(_ value: Int16) throws { try store(integer: value) }
    func encode(_ value: Int32) throws { try store(integer: value) }
    func encode(_ value: Int64) throws { try store(integer: value) }
    func encode(_ value: UInt) throws { try store(integer: value) }
    func encode(_ value: UInt8) throws { try store(integer: value) }
    func encode(_ value: UInt16) throws { try store(integer: value) }
    func encode(_ value: UInt32) throws { try store(integer: value) }
    func encode(_ value: UInt64) throws { try store(integer: value) }

    /// Primitives arriving generically (through `Optional` or a wrapper) are routed to their overloads,
    /// and Foundation types get a native column representation. Anything else encodes itself into this column.
    func encode<T: Encodable>(_ value: T) throws {
        switch value {
        case let value as Bool: try encode(value)
        case let value as String: try encode(value)
        case let value as Double: try encode(value)
        case let value as Float: try encode(value)
        case let value as Int: try encode(value)
        case let value as Int8: try encode(value)
        case let value as Int16: try encode(value)
        case let value as Int32: try encode(value)
        case let value as Int64: try encode(value)
        case let value as UInt: try encode(value)
        case let value as UInt8: try encode(value)
        case let value as UInt16: try encode(value)
        case let value as UInt32: try encode(value)
        case let value as UInt64: try encode(value)
        case let value as [UInt8]: try store(.blob(value), affinity: .blob)
        case let value as Data: try store(.blob([UInt8](value)), affinity: .blob)
        // Affinity matches the default storage, seconds since 2001 as REAL.
        case let value as Date: try store(.date(value), affinity: .real)
        case let value as UUID: try store(.text(value.uuidString), affinity: .text)
        case let value as URL: try store(.text(value.absoluteString), affinity: .text)
        // Text keeps every digit; REAL would round to about 15 significant digits.
        case let value as Decimal: try store(.text(value.description), affinity: .text)
        default:
            do {
                try value.encode(to: self)
            } catch where isNested && self.value == nil {
                // The value needs a nested container; it is stored as JSON below.
            }
            // `self.value` is already set when a wrapper such as `Optional` re-entered and stored the JSON.
            if isNested && self.value == nil, let jsonEncoder {
                try store(.json(String(decoding: try jsonEncoder.encode(value), as: UTF8.self)), affinity: .blob)
            }
        }
    }
}

extension Row.Column.Affinity {
    /// The affinity ``RowEncoder`` gives values of `type`, or `nil` for types it cannot know without a value.
    ///
    /// `RawRepresentable` types (such as `enum Status: String`) use their raw value's affinity.
    fileprivate init?(for type: Any.Type) {
        switch type {
        case is Bool.Type, is Int.Type, is Int8.Type, is Int16.Type, is Int32.Type, is Int64.Type,
            is UInt.Type, is UInt8.Type, is UInt16.Type, is UInt32.Type, is UInt64.Type:
            self = .integer
        case is Double.Type, is Float.Type, is Date.Type:
            self = .real
        case is String.Type, is UUID.Type, is URL.Type, is Decimal.Type:
            self = .text
        case is [UInt8].Type, is Data.Type:
            self = .blob
        case let rawRepresentable as any RawRepresentable.Type:
            // Opens the existential metatype to reach its associated `RawValue`.
            func rawValueType<R: RawRepresentable>(of type: R.Type) -> Any.Type { R.RawValue.self }
            self.init(for: rawValueType(of: rawRepresentable))
        default:
            return nil
        }
    }
}
