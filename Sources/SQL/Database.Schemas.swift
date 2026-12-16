public import Versioning
import Synchronization

extension Database {
    /// The schema of the model type each table holds, by table name.
    ///
    /// Rows remember the schema that wrote them by id (`Row.schema`); this is the schema each table's rows are
    /// read as now. A row whose schema id differs was written by another version of the type.
    public typealias Schemas = [String: JSONSchema]

    /// The table that holds values of `type`: its name as Swift writes it, without the module, so nested types
    /// keep their parent (`Order.Line`) and cannot collide.
    ///
    /// This is the one place table names come from, so raw writes, such as a sync download, must use it too.
    public static func tableName<T>(for type: T.Type) -> String {
        let name: String = String(reflecting: type)
        guard let dot: String.Index = name.firstIndex(of: ".") else { return name }
        return String(name[name.index(after: dot)...])
    }

    /// The schemas registered so far.
    public var schemas: Schemas {
        registered.withLock { $0 }
    }

    /// Records `type`'s schema, inferred by `JSONSchema(for:)`, for its table.
    /// - Returns: The schema, which replaces any the table had.
    @discardableResult
    public func register<T: Decodable>(_ type: T.Type) throws -> JSONSchema {
        // Inferred outside the lock, which guards only the dictionary.
        let schema: JSONSchema = try JSONSchema(for: type)
        register(schema, forTable: Database.tableName(for: type))
        return schema
    }

    /// Records `schema` for `table`, replacing any it had.
    public func register(_ schema: JSONSchema, forTable table: String) {
        registered.withLock { $0[table] = schema }
    }
}
