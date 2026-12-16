/// A type whose values are stored as rows of a SQL table.
///
/// `Codable` converts values to and from ``Row`` through ``RowEncoder`` and ``RowDecoder``.
/// `Identifiable` supplies the primary key, stored in the `id` column.
public protocol RowRepresentable: Codable, Identifiable {
    /// The name of the table that holds this type's rows.
    static var tableName: String { get }
}

extension RowRepresentable {
    /// The type's own name, such as `"User"`.
    public static var tableName: String { String(describing: Self.self) }
}
