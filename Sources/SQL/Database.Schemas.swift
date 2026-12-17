import Foundation
import Versioning
import Synchronization

extension Database {
    /// The schema of the model type each table holds, by table name.
    ///
    /// Schemas are inferred on demand, the first time the database writes or reads a type, and never registered
    /// from outside: the app's own types are the only source. Rows remember the schema that wrote them by id
    /// (`Row.schema`); a row whose id differs from its table's was written by another version of the type.
    ///
    /// Each schema is kept with its id, computed once when the schema is inferred: `JSONSchema.id` writes and hashes
    /// the whole schema on every access, and every write stamps a row with it.
    typealias Schemas = [String: (schema: JSONSchema, id: UUID)]

    /// The table that holds values of `type`: its name as Swift writes it, without the module, so nested types
    /// keep their parent (`Order.Line`) and cannot collide.
    ///
    /// This is the one place table names come from.
    static func tableName<T>(for type: T.Type) -> String {
        let name: String = String(reflecting: type)
        guard let dot: String.Index = name.firstIndex(of: ".") else { return name }
        return String(name[name.index(after: dot)...])
    }

    /// The schemas registered so far.
    var schemas: Schemas {
        registered.withLock { $0 }
    }

    /// The schema of `type`'s table and its id, inferred by `JSONSchema(for:)` and recorded the first time it is
    /// asked for.
    /// A context's drafts ask the on-disk database that owns them, so every context and the commit share one
    /// registry, whichever learns a type first.
    func schema<T: Decodable>(for type: T.Type) throws -> Schemas.Value {
        if let container { return try container.schema(for: type) }
        let table: String = Database.tableName(for: type)
        if let recorded: Schemas.Value = registered.withLock({ $0[table] }) { return recorded }
        // Inferred and identified outside the lock, which guards only the dictionary. Two callers inferring the same
        // type at once record equal schemas.
        let schema: JSONSchema = try JSONSchema(for: type)
        let recorded: Schemas.Value = (schema: schema, id: schema.id)
        registered.withLock { $0[table] = recorded }
        return recorded
    }
}
