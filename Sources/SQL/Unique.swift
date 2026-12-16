/// Marks a property's column `UNIQUE`: inserting a second row with the same value fails.
///
///     struct User: Codable, Identifiable {
///         var id: UUID
///         @Unique var ssn: String
///     }
///
/// The wrapper encodes as its plain value, so it is invisible to `JSONEncoder` and other coders.
/// ``RowEncoder`` sees it and adds ``Row/Column/Options/unique`` to the column.
///
/// SQLite indexes `UNIQUE` columns automatically, so `@Unique` replaces `@Indexed` rather than joining it.
/// `NULL` never conflicts, so an optional `@Unique` column may hold any number of `nil`s.
@propertyWrapper
public struct Unique<Value> {
    public var wrappedValue: Value

    public init(wrappedValue: Value) {
        self.wrappedValue = wrappedValue
    }
}

extension Unique: Sendable where Value: Sendable {}
extension Unique: Equatable where Value: Equatable {}
extension Unique: Hashable where Value: Hashable {}

extension Unique: Encodable where Value: Encodable {
    public func encode(to encoder: any Encoder) throws {
        if let column: ColumnEncoding = encoder as? ColumnEncoding {
            column.options.insert(.unique)
            // Synthesized Codable encodes the wrapper, not an Optional, so report optionality here.
            column.isOptional = Value.self is any ExpressibleByNilLiteral.Type
        }
        var container: any SingleValueEncodingContainer = encoder.singleValueContainer()
        try container.encode(wrappedValue)
    }
}

extension Unique: Decodable where Value: Decodable {
    public init(from decoder: any Decoder) throws {
        wrappedValue = try decoder.singleValueContainer().decode(Value.self)
    }
}
