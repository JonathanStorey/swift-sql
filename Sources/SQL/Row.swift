public import Foundation

/// One row of a SQL table: an ordered list of columns, each paired with a value.
///
///     let row: Row = ["id": 1, "name": "Ada", "nickname": nil]
///     row["name"]       // .text("Ada")
///     row["nickname"]   // .null: the column exists and is NULL
///     row["missing"]    // nil: the row has no such column
///
/// Rows of the same table share one `schema` buffer through copy-on-write,
/// so each row only stores its own `values`.
public struct Row: Sendable, Hashable {
    /// A value in one of SQLite's five storage classes, plus two logical values, JSON and dates,
    /// whose storage a database decides.
    public enum Value: Sendable, Hashable {
        case null
        case integer(Int64)
        case real(Double)
        case text(String)
        case blob([UInt8])
        /// JSON text for a nested value, such as a struct or an array. A database stores it as binary JSONB
        /// (`jsonb(?)`) and reads it back as text (`json(column)`), so SQLite's `json_*` functions can query it.
        case json(String)
        /// A date, kept exactly. A database chooses its storage, by default `.real` seconds since 2001-01-01
        /// (`timeIntervalSinceReferenceDate`, Date's own value), so it round-trips bit for bit.
        case date(Date)
    }

    /// The shape of a row: its columns, in order. ``RowEncoder`` learns one per Swift type and shares it with
    /// every row of that type; a schema can also be built by hand:
    ///
    ///     var schema: Row.Schema = [Row.Column("id", affinity: .text, options: [.primaryKey, .notNull])]
    ///     schema.append(Row.Column("name", affinity: .text))
    ///
    /// It behaves like the array of columns it holds (like `String` and `Data`, a struct that is a standard
    /// collection), and costs the same: one array, compared by `Array`'s `==`, which returns at once for a shared
    /// buffer. A table name is not part of it: the same shape can be stored in several tables.
    public struct Schema: Sendable, Hashable, RandomAccessCollection, RangeReplaceableCollection, ExpressibleByArrayLiteral {
        /// The columns, in row order.
        public private(set) var columns: [Column]

        public init() {
            columns = []
        }

        public init(_ columns: [Column]) {
            self.columns = columns
        }

        public init(arrayLiteral columns: Column...) {
            self.columns = columns
        }

        public var startIndex: Int { columns.startIndex }
        public var endIndex: Int { columns.endIndex }

        public subscript(position: Int) -> Column {
            columns[position]
        }

        /// The column named `name`, or `nil` when the schema has none.
        public subscript(name: String) -> Column? {
            columns.first { $0.name == name }
        }

        public mutating func replaceSubrange(_ range: Range<Int>, with newColumns: some Collection<Column>) {
            columns.replaceSubrange(range, with: newColumns)
        }

        // Forwarded so they keep `Array`'s speed; the defaults would go through `replaceSubrange`
        // (and `reserveCapacity` would do nothing).
        public mutating func append(_ column: Column) {
            columns.append(column)
        }

        public mutating func reserveCapacity(_ minimumCapacity: Int) {
            columns.reserveCapacity(minimumCapacity)
        }
    }

    /// The definition of a column: the same for every row of a table.
    public struct Column: Sendable, Hashable {
        /// SQLite's declared column types. A column without one is untyped, which SQLite allows.
        public enum Affinity: String, Sendable, Hashable {
            case integer = "INTEGER"
            case real = "REAL"
            case text = "TEXT"
            case blob = "BLOB"
            case numeric = "NUMERIC"
        }

        /// Constraints and traits of a column, in one byte.
        ///
        /// An `OptionSet` like `JSONEncoder.OutputFormatting`, rather than a `Set`, because every encoded row builds
        /// its columns: a `Set` is a heap allocation per column per row, an `OptionSet` is a `UInt8`.
        public struct Options: OptionSet, Sendable, Hashable {
            public let rawValue: UInt8

            public init(rawValue: UInt8) {
                self.rawValue = rawValue
            }

            public static let primaryKey: Options = Options(rawValue: 1 << 0)
            public static let notNull: Options = Options(rawValue: 1 << 1)
            public static let unique: Options = Options(rawValue: 1 << 2)
            public static let indexed: Options = Options(rawValue: 1 << 3)
            /// The column holds ``Row/Value/json(_:)`` values (or NULL), which the database stores as JSONB.
            public static let json: Options = Options(rawValue: 1 << 4)
        }

        public let name: String
        public var affinity: Affinity?
        public var options: Options

        public init(_ name: String, affinity: Affinity? = nil, options: Options = []) {
            self.name = name
            self.affinity = affinity
            self.options = options
        }
    }

    /// A column paired with its value in one row. Built on demand when iterating a row; never stored.
    public struct Field: Sendable, Hashable {
        public let column: Column
        public let value: Value
    }

    /// Always the same length as `values`.
    public private(set) var schema: Schema
    public private(set) var values: [Value]

    public init() {
        schema = []
        values = []
    }

    /// - Precondition: `schema.count == values.count`.
    public init(schema: Schema, values: [Value]) {
        precondition(schema.count == values.count, "A row needs exactly one value per column.")
        self.schema = schema
        self.values = values
    }

    /// The value of the column named `name`, or `nil` when the row has no such column.
    ///
    /// Setting a value replaces the existing one or appends a new untyped column.
    /// Setting `nil` removes the column, like `Dictionary`; assign `.null` to store NULL.
    public subscript(name: String) -> Value? {
        get {
            // A linear scan on purpose: rows are narrow, and scanning a contiguous array beats hashing at that size.
            schema.firstIndex { $0.name == name }.map { values[$0] }
        }
        set {
            let index: Int? = schema.firstIndex { $0.name == name }
            switch (index, newValue) {
            case let (index?, value?):
                values[index] = value
            case let (index?, nil):
                schema.remove(at: index)
                values.remove(at: index)
            case let (nil, value?):
                schema.append(Column(name))
                values.append(value)
            case (nil, nil):
                break
            }
        }
    }
}

extension Row: RandomAccessCollection {
    public var startIndex: Int { 0 }
    public var endIndex: Int { values.count }

    public subscript(position: Int) -> Field {
        Field(column: schema[position], value: values[position])
    }
}

extension Row: ExpressibleByDictionaryLiteral {
    /// Untyped schema in literal order. Duplicate names trap, like a `Dictionary` literal.
    public init(dictionaryLiteral elements: (String, Value)...) {
        precondition(Set(elements.map { $0.0 }).count == elements.count, "Duplicate column names in a Row literal.")
        self.init(schema: Schema(elements.map { Column($0.0) }), values: elements.map { $0.1 })
    }
}

extension Row.Value: ExpressibleByNilLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByStringLiteral
{
    public init(nilLiteral: ()) { self = .null }
    public init(booleanLiteral value: Bool) { self = .integer(value ? 1 : 0) }
    public init(integerLiteral value: Int64) { self = .integer(value) }
    public init(floatLiteral value: Double) { self = .real(value) }
    public init(stringLiteral value: String) { self = .text(value) }
}
