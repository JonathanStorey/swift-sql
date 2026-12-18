import Foundation
import Versioning

extension Database {
    /// What a connection knows about a type it stores: its schema's id, its table, the schema, the type itself, so a
    /// merged value can be decoded as the type that will read it, and the merge its own rules make.
    ///
    /// The id is kept beside the schema because `JSONSchema.id` writes and hashes the whole schema on every access.
    /// The merge records the type's `Mergeable` values and `Identifiable` elements once, so each merge of its rows
    /// follows them at no extra cost. `select` is the SQL that reads one row by id, built once so a typed fetch only
    /// hashes it to find its kept statement.
    typealias Schema = (id: JSONSchema.ID, table: String, schema: JSONSchema, type: any (Codable & SendableMetatype).Type, merge: DefaultMerge<JSONRepresentation>, select: String)

    /// The schema of `type`, inferred from the type alone: no database is involved, and nothing is kept.
    ///
    ///     let schema: Database.Schema = try Database.schema(for: Person.self)
    ///
    /// - Throws: `DecodingError` when the type has no schema, such as an enum with associated values.
    static func schema<T: Codable & SendableMetatype>(for type: T.Type) throws -> Schema {
        let schema: JSONSchema = try JSONSchema(for: type)
        let table: String = tableName(for: type)
        return (
            id: schema.id, table: table, schema: schema, type: type, merge: DefaultMerge(favoring: .ours, for: type),
            select: #"SELECT schema, modified, failure, ours, theirs, base, tag FROM "\#(table)" WHERE id = ?1"#
        )
    }
}

extension Database.Connection {
    /// Makes `types` known to this connection, so their rows settle as they download and reads find them settled. On
    /// a connection whose lock the caller holds, as inside ``Database/transaction(_:)``.
    ///
    ///     try database.transaction { (connection: inout Database.Connection) in
    ///         try connection.register(Person.self, Note.self)
    ///     }
    ///
    /// Registering a type settles every row of its table that is not yet: one written by another version of the app,
    /// downloaded before the type was known, or waiting to merge. Each is merged, validated, and stamped by
    /// ``Database/Row/reconcile(as:using:)``. When nothing has changed since the last launch, that is one pass over
    /// the table that decodes and writes nothing.
    ///
    /// A type is registered anyway the first time it is fetched, inserted, or deleted, so registering is never
    /// required, and registering again does nothing. Register the types an app syncs at launch, before the first
    /// download, so every download settles as it arrives.
    ///
    /// A type whose schema cannot be inferred is a programmer error and traps, as it does when inserting. Stored enums
    /// must be raw-value enums that conform to `CaseIterable`, and dictionaries must be keyed by `String`.
    /// - Throws: A database error, so the transaction rolls back and the types stay unregistered.
    public mutating func register<each T: Codable & SendableMetatype>(_ types: repeat (each T).Type) throws {
        for type in repeat each types {
            _ = try schema(for: type)
        }
    }

    /// The schema of `type`, registering it on this connection the first time it is asked for: inferred, its table
    /// settled, and kept until the connection closes or a transaction rolls back.
    ///
    /// The schema is kept only after its table is settled, so a type is either unknown here or known with every row
    /// settled; a rollback forgets every schema, since the rows it settled are unsettled again.
    mutating func schema<T: Codable & SendableMetatype>(for type: T.Type) throws -> Database.Schema {
        let key: ObjectIdentifier = ObjectIdentifier(type)
        if let kept: Database.Schema = schemas[key] { return kept }
        let schema: Database.Schema
        do {
            schema = try Database.schema(for: type)
        } catch {
            preconditionFailure("""
                \(type) cannot be stored: \(error)
                Stored enums must be raw-value enums that conform to CaseIterable, and dictionaries must be keyed by String.
                """)
        }

        try reconcile(schema)
        schemas[key] = schema
        return schema
    }
}
