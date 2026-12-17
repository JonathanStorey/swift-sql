import Synchronization
import Versioning

extension Database {
    /// The schema of each type inferred in this process, keyed by the type itself, with its id and its table.
    ///
    /// A type's schema depends only on the type, never on a database, so it cannot change while the app runs:
    /// inferring it once per type per launch is enough for every database and every context. The id is kept beside
    /// the schema because `JSONSchema.id` writes and hashes the whole schema on every access.
    typealias Schemas = Mutex<[ObjectIdentifier: (id: JSONSchema.ID, table: String, schema: JSONSchema)]>

    /// Every schema inferred in this process. Read it through its subscripts, `schemas[type:]` and `schemas[id:]`.
    static let schemas: Schemas = Mutex([:])
}

extension Mutex where Value == [ObjectIdentifier: (id: JSONSchema.ID, table: String, schema: JSONSchema)] {
    /// The schema of `type`, with its id and table, inferred and kept the first time it is asked for, as
    /// `Dictionary.subscript(_:default:)` supplies a missing value.
    ///
    ///     let schema = try Database.schemas[type: Person.self]
    ///
    /// - Throws: `DecodingError` when the type has no schema; nothing is kept, so asking again throws again.
    subscript<T: Decodable>(type type: T.Type) -> (id: JSONSchema.ID, table: String, schema: JSONSchema) {
        get throws {
            let key: ObjectIdentifier = ObjectIdentifier(type)
            if let kept: Value.Value = withLock({ $0[key] }) { return kept }
            // Inferred outside the lock, which guards only the dictionary. Two callers inferring the same type at
            // once keep equal values.
            let schema: JSONSchema = try JSONSchema(for: type)
            let kept: Value.Value = (id: schema.id, table: Database.tableName(for: type), schema: schema)
            withLock { $0[key] = kept }
            return kept
        }
    }

    /// The schema with `id`, or nil when no type in this process has it, for a caller that knows only a row's
    /// `schema`, such as saving. It scans every kept schema, which an app has a handful of.
    subscript(id id: JSONSchema.ID) -> JSONSchema? {
        withLock { schemas in schemas.values.first { $0.id == id }?.schema }
    }
}
