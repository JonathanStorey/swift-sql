import Foundation
import Synchronization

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
/// - `.indexed` and `.unique` for properties wrapped in ``Indexed`` and ``Unique``.
///
/// A property that encodes as a keyed or unkeyed container, such as a struct, an array or a dictionary,
/// is stored as a ``Row/Value/json(_:)`` column with `.blob` affinity and the `.json` option. A `nil` optional of a
/// type with no native column (anything but the types above) gets the same column, so its rows match. Its JSON uses sorted keys
/// and Date's own representation, matching ``RowDecoder``.
public struct RowEncoder {
    /// Each type's schema, learned from its first encoded value and shared by every later row of that type.
    ///
    /// Static because a schema depends only on the type, not on any encoder or database. Later encodes of the type
    /// only produce values, checking each key against the schema; anything that does not match (a custom
    /// `encode(to:)` with different keys, a NULL in a `NOT NULL` column) falls back to the full path, whose result
    /// replaces the schema. The lock is held only for a dictionary lookup or store, never while encoding.
    private static let schemas: Mutex<[ObjectIdentifier: Row.Schema]> = Mutex([:])

    /// Shared by every nested value this encoder stores as JSON; creating one per value is costly.
    private let jsonEncoder: JSONEncoder

    public init() {
        jsonEncoder = JSONEncoder()
        jsonEncoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    }

    public func encode<T: Encodable>(_ value: T) throws -> Row {
        let type: ObjectIdentifier = ObjectIdentifier(T.self)
        let schema: Row.Schema? = Self.schemas.withLock { (schemas: inout [ObjectIdentifier: Row.Schema]) -> Row.Schema? in
            schemas[type]
        }
        let encoding: RowEncoding = RowEncoding(type: T.self, schema: schema, jsonEncoder: jsonEncoder)
        do {
            try value.encode(to: encoding)
        } catch is NestedContainer {
            // Only reaches here when the value itself is not keyed, or nests outside a column.
            throw EncodingError.invalidValue(value, .init(codingPath: [], debugDescription: "A row must be a keyed container of columns; nesting is only supported inside a column."))
        }

        // Every key matched the schema: the row shares it.
        if let schema: Row.Schema = encoding.schema, encoding.values.count == schema.count {
            return Row(columns: schema, values: encoding.values)
        }
        // A schema that ran out of keys early still describes the columns that were encoded.
        let columns: Row.Schema = encoding.schema.map { Array($0.prefix(encoding.values.count)) } ?? encoding.columns
        Self.schemas.withLock { (schemas: inout [ObjectIdentifier: Row.Schema]) -> Void in
            schemas[type] = columns
        }
        return Row(columns: columns, values: encoding.values)
    }
}

/// Thrown by containers a row cannot hold, on first use. Cheap on purpose: a column catches it and stores
/// its value as JSON instead, so building an `EncodingError` with context there would be wasted work.
private struct NestedContainer: Error {}

/// The top-level `Encoder`. A row is keyed by column, so only `container(keyedBy:)` succeeds.
private final class RowEncoding: Encoder {
    /// The encoded type, to find out (only on the full path) whether `id` is its primary key.
    let type: Any.Type
    /// The type's known schema while every key so far has matched it; `nil` once encoding takes the full path.
    var schema: Row.Schema?
    let jsonEncoder: JSONEncoder
    /// Built on the full path only; with a schema, the row uses the schema's columns.
    var columns: Row.Schema = []
    var values: [Row.Value] = []
    /// Encodes every column in turn, reset before each one: one allocation per row instead of one per column.
    let column: ColumnEncoding
    let codingPath: [any CodingKey] = []
    let userInfo: [CodingUserInfoKey: Any] = [:]

    /// Whether `id` is the primary key. A runtime conformance check, so only made when a schema is being built.
    lazy var isIdentifiable: Bool = type is any Identifiable.Type

    init(type: Any.Type, schema: Row.Schema?, jsonEncoder: JSONEncoder) {
        self.type = type
        self.schema = schema
        self.jsonEncoder = jsonEncoder
        column = ColumnEncoding(jsonEncoder: jsonEncoder)
        // Room up front, instead of regrowing the arrays four or five times while appending.
        values.reserveCapacity(schema?.count ?? 16)
        if schema == nil { columns.reserveCapacity(16) }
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
    /// - Parameter isJSON: Whether a `nil` value's column is a JSON column, also from the static type.
    private func append<T: Encodable>(_ value: T, forKey key: Key, affinity: Row.Column.Affinity? = nil, isJSON: Bool = false) throws {
        guard let encoding else { throw NestedContainer() }
        let name: String = key.stringValue
        let column: ColumnEncoding = encoding.column
        let position: Int = encoding.values.count

        // With a known schema, the column at this position must have this key's name. If it does not, the columns
        // so far are copied from the schema, and this key and the rest take the full path.
        var known: Row.Column? = nil
        if let schema: Row.Schema = encoding.schema {
            if position < schema.count, schema[position].name == name {
                known = schema[position]
            } else {
                encoding.columns = Array(schema.prefix(position))
                encoding.schema = nil
            }
        }
        // Names in a schema are unique, so only the full path can meet a duplicate.
        if known == nil, encoding.columns.contains(where: { $0.name == name }) {
            throw EncodingError.invalidValue(value, .init(codingPath: codingPath + [key], debugDescription: "Column \(name) was encoded twice."))
        }

        // Encoded exactly once on either path, so a value's `encode(to:)` never runs twice.
        column.reset(key: key)
        try column.encode(value)
        guard let rowValue: Row.Value = column.value else {
            throw EncodingError.invalidValue(value, .init(codingPath: codingPath + [key], debugDescription: "No value was encoded for column \(name)."))
        }

        // Fast path: the value fits the known column (no NULL in a NOT NULL column, JSON only in a JSON column),
        // so the row needs only the value. Otherwise the schema no longer describes this row: switch to the full path.
        if let known: Row.Column = known, let schema: Row.Schema = encoding.schema {
            let fits: Bool = switch rowValue {
            case .null: !known.options.contains(.notNull)
            case .json: known.options.contains(.json)
            default: !known.options.contains(.json)
            }
            if fits {
                encoding.values.append(rowValue)
                return
            }
            encoding.columns = Array(schema.prefix(position))
            encoding.schema = nil
        }

        var options: Row.Column.Options = column.options
        // The cast is a runtime conformance lookup, so it only runs when the answer matters.
        if rowValue != .null && !column.isOptional && !(T.self is any ExpressibleByNilLiteral.Type) {
            options.insert(.notNull)
        }
        switch rowValue {
        case .json: options.insert(.json)
        case .null where isJSON: options.insert(.json)
        default: break
        }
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
        if let affinity: Row.Column.Affinity = Row.Column.Affinity(for: T.self) {
            try append(value, forKey: key, affinity: affinity)
        } else {
            // No native column for T, so it is a nested value stored as JSON: a `nil` gets the column a value would.
            try append(value, forKey: key, affinity: .blob, isJSON: true)
        }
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

/// Encodes one column's value. It is its own single-value container, so `Optional`, ``Indexed``, ``Unique``
/// and other wrappers that re-enter through `singleValueContainer()` write to the same column.
///
/// Internal rather than private so that ``Indexed`` and ``Unique`` can mark its column.
final class ColumnEncoding: Encoder, SingleValueEncodingContainer, UnkeyedEncodingContainer {
    /// The path above this column; empty for the columns of a row.
    private let path: [any CodingKey]
    /// The column being encoded. Kept apart from `path` so no array is built per column: `codingPath` is only read
    /// for errors and nested containers.
    private var key: (any CodingKey)?
    var codingPath: [any CodingKey] { key.map { path + [$0] } ?? path }
    let userInfo: [CodingUserInfoKey: Any] = [:]
    /// `false` for containers a flat row cannot represent; every encode then throws.
    let isSupported: Bool

    private(set) var value: Row.Value?
    private(set) var affinity: Row.Column.Affinity?
    var options: Row.Column.Options = []
    var isOptional: Bool = false
    /// Set when the value asks for a keyed or unkeyed container: it is nested and will be stored as JSON.
    private var isNested: Bool = false

    /// Unkeyed containers are never supported, so nothing is ever counted.
    var count: Int { 0 }

    /// Stores nested values as JSON; `nil` only for unsupported containers, which never store anything.
    private let jsonEncoder: JSONEncoder?

    init(codingPath: [any CodingKey] = [], jsonEncoder: JSONEncoder? = nil, isSupported: Bool = true) {
        self.path = codingPath
        self.jsonEncoder = jsonEncoder
        self.isSupported = isSupported
    }

    /// Clears everything the previous column left behind, so one instance can encode every column of a row.
    func reset(key: any CodingKey) {
        self.key = key
        value = nil
        affinity = nil
        options = []
        isOptional = false
        isNested = false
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
        guard isSupported else { throw NestedContainer() }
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
    ///
    /// Callers in other modules reach this unspecialized, so the type is matched by comparing metatype
    /// identities (a pointer comparison) instead of trying `as?` casts, each a runtime cast, until one fits.
    func encode<T: Encodable>(_ value: T) throws {
        switch ObjectIdentifier(T.self) {
        case ObjectIdentifier(Bool.self): try encode(value as! Bool)
        case ObjectIdentifier(String.self): try encode(value as! String)
        case ObjectIdentifier(Double.self): try encode(value as! Double)
        case ObjectIdentifier(Float.self): try encode(value as! Float)
        case ObjectIdentifier(Int.self): try encode(value as! Int)
        case ObjectIdentifier(Int8.self): try encode(value as! Int8)
        case ObjectIdentifier(Int16.self): try encode(value as! Int16)
        case ObjectIdentifier(Int32.self): try encode(value as! Int32)
        case ObjectIdentifier(Int64.self): try encode(value as! Int64)
        case ObjectIdentifier(UInt.self): try encode(value as! UInt)
        case ObjectIdentifier(UInt8.self): try encode(value as! UInt8)
        case ObjectIdentifier(UInt16.self): try encode(value as! UInt16)
        case ObjectIdentifier(UInt32.self): try encode(value as! UInt32)
        case ObjectIdentifier(UInt64.self): try encode(value as! UInt64)
        case ObjectIdentifier([UInt8].self): try store(.blob(value as! [UInt8]), affinity: .blob)
        case ObjectIdentifier(Data.self): try store(.blob([UInt8](value as! Data)), affinity: .blob)
        // Affinity matches the default storage, seconds since 2001 as REAL.
        case ObjectIdentifier(Date.self): try store(.date(value as! Date), affinity: .real)
        case ObjectIdentifier(UUID.self): try store(.text((value as! UUID).uuidString), affinity: .text)
        case ObjectIdentifier(URL.self): try store(.text((value as! URL).absoluteString), affinity: .text)
        // Text keeps every digit; REAL would round to about 15 significant digits.
        case ObjectIdentifier(Decimal.self): try store(.text((value as! Decimal).description), affinity: .text)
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
