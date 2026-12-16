/// Conforms a type to ``RowRepresentable``.
///
///     @Table struct User {}            // User.tableName == "User"
///     @Table("users") struct User {}   // User.tableName == "users"
///
/// - Parameter name: The table name. When omitted, the type's own name is used,
///   matching `String(describing: Self.self)` for non-generic types.
@attached(extension, conformances: RowRepresentable, names: named(tableName))
public macro Table(_ name: String? = nil) = #externalMacro(module: "SQLMacros", type: "TableMacro")
