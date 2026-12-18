import Synchronization
import Versioning

extension Database {
    /// The schema of each type inferred in this process, keyed by the type itself, with its id, its table, the type
    /// itself, so saving can decode a merged value as the type that will read it, and the merge its own rules make.
    ///
    /// A type's schema depends only on the type, never on a database, so it cannot change while the app runs:
    /// inferring it once per type per launch is enough for every database and every context. The id is kept beside
    /// the schema because `JSONSchema.id` writes and hashes the whole schema on every access. The type is
    /// `SendableMetatype` because every context, on any thread, reads it. The merge records the type's `Mergeable`
    /// values and `Identifiable` elements once, so each merge of its rows follows them at no extra cost.
    typealias Schemas = Mutex<[ObjectIdentifier: (id: JSONSchema.ID, table: String, schema: JSONSchema, type: any (Codable & SendableMetatype).Type, merge: DefaultMerge<JSONRepresentation>)]>

    /// Every schema inferred in this process. Read it through its subscripts, `schemas[type:]` and `schemas[id:]`.
    static let schemas: Schemas = Mutex([:])

    /// Makes `types` known to every database in this process, so rows of them merge by their own rules even before
    /// the app first reads or writes one, such as when a sync runs at launch.
    ///
    ///     Database.register(Person.self, Note.self)
    ///
    /// A type is registered anyway the first time it is fetched, inserted, or deleted, so registering is never
    /// required, and registering again does nothing. Call it as soon as a type is known: at launch for the types an
    /// app syncs, or later for a type learned while running.
    ///
    /// A type whose schema cannot be inferred is a programmer error and traps, as it does when inserting. Stored enums
    /// must be raw-value enums that conform to `CaseIterable`, and dictionaries must be keyed by `String`.
    public static func register<each T: Codable & SendableMetatype>(_ types: repeat (each T).Type) {
        for type in repeat each types {
            do {
                _ = try schemas[type: type]
            } catch {
                preconditionFailure("""
                    \(type) cannot be stored: \(error)
                    Stored enums must be raw-value enums that conform to CaseIterable, and dictionaries must be keyed by String.
                    """)
            }
        }
    }
}

extension Mutex where Value == [ObjectIdentifier: (id: JSONSchema.ID, table: String, schema: JSONSchema, type: any (Codable & SendableMetatype).Type, merge: DefaultMerge<JSONRepresentation>)] {
    /// The schema of `type`, with its id and table, inferred and kept the first time it is asked for, as
    /// `Dictionary.subscript(_:default:)` supplies a missing value.
    ///
    ///     let schema = try Database.schemas[type: Person.self]
    ///
    /// - Throws: `DecodingError` when the type has no schema; nothing is kept, so asking again throws again.
    subscript<T: Codable & SendableMetatype>(type type: T.Type) -> (id: JSONSchema.ID, table: String, schema: JSONSchema, type: any (Codable & SendableMetatype).Type, merge: DefaultMerge<JSONRepresentation>) {
        get throws {
            let key: ObjectIdentifier = ObjectIdentifier(type)
            if let kept: Value.Value = withLock({ $0[key] }) { return kept }
            // Inferred outside the lock, which guards only the dictionary. Two callers inferring the same type at
            // once keep equal values.
            let schema: JSONSchema = try JSONSchema(for: type)
            let kept: Value.Value = (
                id: schema.id, table: Database.tableName(for: type), schema: schema, type: type,
                merge: DefaultMerge(favoring: .ours, for: type)
            )
            withLock { $0[key] = kept }
            return kept
        }
    }

    /// The schema with `id`, with its table and type, or nil when no type in this process has it, for a caller that
    /// knows only a row's `schema`, such as saving. It scans every kept schema, which an app has a handful of. Two
    /// types of one shape share an id, so either may be found; their JSON is the same.
    subscript(id id: JSONSchema.ID) -> Value.Value? {
        withLock { schemas in schemas.values.first { $0.id == id } }
    }

    /// The schema whose type is stored in `table`, or nil when no type in this process is, for a caller that knows
    /// only a table, such as a sync. It scans every kept schema, which an app has a handful of.
    subscript(table table: String) -> Value.Value? {
        withLock { schemas in schemas.values.first { $0.table == table } }
    }
}
