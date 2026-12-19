import Foundation
import Versioning

extension Database {
    /// What a connection knows about a type it stores: its schema's id, its table, the schema, the type itself, so a
    /// merged value can be decoded as the type that will read it, and the merge its own rules make.
    ///
    /// The id is kept beside the schema because `JSONSchema.id` writes and hashes the whole schema on every access.
    /// The merge records the type's `Mergeable` values and `Identifiable` elements once, so each merge of its rows
    /// follows them at no extra cost.
    typealias Schema = (id: JSONSchema.ID, table: String, schema: JSONSchema, type: any (Codable & SendableMetatype).Type, merge: DefaultMerge<JSONRepresentation>)

    /// The schema of `type`, inferred from the type alone: no database is involved, and nothing is kept.
    ///
    ///     let schema: Database.Schema = try Database.schema(for: Person.self)
    ///
    /// - Throws: `DecodingError` when the type has no schema, such as an enum with associated values.
    static func schema<T: Codable & SendableMetatype>(for type: T.Type) throws -> Schema {
        let schema: JSONSchema = try JSONSchema(for: type)
        let table: String = tableName(for: type)
        return (id: schema.id, table: table, schema: schema, type: type, merge: DefaultMerge(favoring: .ours, for: type))
    }

    /// Makes `types` known to the database ahead of their first use, as an app may at launch: optional, and
    /// registering again does nothing.
    ///
    ///     let database: Database = try Database(at: url)
    ///     try database.register(Note.self, Person.self)
    ///
    /// Nothing needs it. Saving a context registers each type it saves, a context reads any row settled in memory, and
    /// server data never needs a type. What it buys is settling ahead of time, in one transaction: every row of each
    /// type's table that is not yet settled, one written by another version of the app, downloaded before the type
    /// was known, or waiting to merge, is merged, validated, and stamped by ``Database/Row/reconcile(as:using:)``. From
    /// then on, each download of those types settles as it arrives, so reads and uploads find their rows ready. When
    /// nothing has changed since the last launch, that is one pass over each table that decodes and writes nothing.
    ///
    /// A type whose schema cannot be inferred is a programmer error and traps. Stored enums must be raw-value enums
    /// that conform to `CaseIterable`, and dictionaries must be keyed by `String`.
    /// - Throws: A database error, and then no type is registered.
    public func register<each T: Codable & SendableMetatype>(_ types: repeat (each T).Type) throws {
        // As existential metatypes, so the transaction's closure captures an array rather than a pack.
        var all: [any (Codable & SendableMetatype).Type] = []
        for type in repeat each types { all.append(type) }
        try transaction { (connection: inout Connection) throws -> Void in
            for type: any (Codable & SendableMetatype).Type in all { _ = try connection.schema(for: type) }
        }
    }
}

extension Database.Connection {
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
