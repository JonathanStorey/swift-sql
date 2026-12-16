/// Marks a property's column for a `CREATE INDEX`.
///
///     struct User: Codable, Identifiable {
///         var id: UUID
///         @Indexed var ssn: String
///     }
///
/// The wrapper encodes as its plain value, so it is invisible to `JSONEncoder` and other coders.
/// ``RowEncoder`` sees it and adds ``Row/Column/Options/indexed`` to the column.
@propertyWrapper
public struct Indexed<Value> {
    public var wrappedValue: Value

    public init(wrappedValue: Value) {
        self.wrappedValue = wrappedValue
    }
}

extension Indexed: Sendable where Value: Sendable {}
extension Indexed: Equatable where Value: Equatable {}
extension Indexed: Hashable where Value: Hashable {}

extension Indexed: Encodable where Value: Encodable {
    public func encode(to encoder: any Encoder) throws {
        if let column: ColumnEncoding = encoder as? ColumnEncoding {
            column.options.insert(.indexed)
            // Synthesized Codable encodes the wrapper, not an Optional, so report optionality here.
            column.isOptional = Value.self is any ExpressibleByNilLiteral.Type
        }
        var container: any SingleValueEncodingContainer = encoder.singleValueContainer()
        try container.encode(wrappedValue)
    }
}

extension Indexed: Decodable where Value: Decodable {
    public init(from decoder: any Decoder) throws {
        wrappedValue = try decoder.singleValueContainer().decode(Value.self)
    }
}
