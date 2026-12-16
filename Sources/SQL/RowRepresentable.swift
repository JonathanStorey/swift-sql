/// A type whose values are stored as rows in a SQL table.
///
/// Conform with the ``Table(_:)`` macro rather than by hand.
public protocol RowRepresentable {
    /// The name of the table that holds this type's rows.
    static var tableName: String { get }
}
