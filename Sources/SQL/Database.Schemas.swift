import Foundation
import Versioning

extension Database {
    /// What a connection knows about a type it stores: its schema's id, its table, the schema, the type itself, so a
    /// merged value can be decoded as the type that will read it, and the merge its own rules make.
    ///
    /// The id is kept beside the schema because `JSONSchema.id` writes and hashes the whole schema on every access.
    /// The merge records the type's `Mergeable` values and `Identifiable` elements once, so each merge of its rows
    /// follows them at no extra cost.
    typealias Schema = (id: JSONSchema.ID, table: String, schema: JSONSchema, assets: Assets?, type: any (Codable & SendableMetatype).Type, merge: DefaultMerge<JSONRepresentation>)

    /// The schema of `type`, inferred from the type alone, and nothing is kept. `directory` is the folder its
    /// `@Asset` files are copied into, a connection's ``Connection/assetsDirectory``; without one, they stay where
    /// they are.
    ///
    ///     let schema: Database.Schema = try Database.schema(for: Person.self)
    ///
    /// - Throws: `DecodingError` when the type has no schema, such as an enum with associated values, or an `@Asset`
    ///   is nested inside another value.
    static func schema<T: Codable & SendableMetatype>(for type: T.Type, directory: URL? = nil) throws -> Schema {
        let schema: JSONSchema = try JSONSchema(for: type)
        let table: String = tableName(for: type)
        return (id: schema.id, table: table, schema: schema, assets: try Assets(schema, directory: directory), type: type, merge: DefaultMerge(favoring: .ours, for: type))
    }

    /// Makes `types` known to the database ahead of their first use, as an app may at launch: optional, and
    /// registering again checks for changes made through other connections.
    ///
    ///     let database: Database = try Database(at: url)
    ///     try database.register(Note.self, Person.self)
    ///
    /// Nothing needs it. Saving a context registers each type it saves, a context reads any row settled in memory, and
    /// server data never needs a type. What it buys is settling ahead of time, in one transaction: every row of each
    /// type's table that is not yet settled, one written by another version of the app, downloaded before the type
    /// was known, or waiting to merge, is merged, validated, and stamped by the connection. From
    /// then on, each download of those types settles as it arrives, so reads and uploads find their rows ready. When
    /// nothing has changed since the last launch, that is one pass over each table that decodes and writes nothing.
    ///
    /// A type whose schema cannot be inferred is a programmer error and traps. Stored enums must be raw-value enums
    /// that conform to `CaseIterable`, and dictionaries must be keyed by `String`.
    /// - Throws: A database error. Registrations from before the call remain in effect.
    public func register<each T: Codable & SendableMetatype>(_ types: repeat (each T).Type) throws {
        // As existential metatypes, so the transaction's closure captures an array rather than a pack.
        var all: [any (Codable & SendableMetatype).Type] = []
        // Unannotated: the loop variable is each pack element in turn, which a written type would make an existential.
        for type in repeat each types { all.append(type) }
        try transaction { (connection: inout Connection) throws -> Void in
            for type: any (Codable & SendableMetatype).Type in all {
                try connection.register(connection.schema(for: type))
            }
        }
    }
}

extension Database.Connection {
    /// Look up or infer a schema without reading rows. Only the writer registers it.
    func schema<T: Codable & SendableMetatype>(for type: T.Type) -> Database.Schema {
        let key: ObjectIdentifier = ObjectIdentifier(type)
        if let kept: Database.Schema = schemas[key] { return kept }
        do {
            return try Database.schema(for: type, directory: assetsDirectory)
        } catch {
            preconditionFailure("""
                \(type) cannot be stored: \(error)
                Stored enums must be raw-value enums that conform to CaseIterable, and dictionaries must be keyed by String.
                """)
        }
    }

    /// A context caches type information without reconciling its drafts as durable rows.
    mutating func draftSchema<T: Codable & SendableMetatype>(for type: T.Type) -> Database.Schema {
        let key: ObjectIdentifier = ObjectIdentifier(type)
        if let kept: Database.Schema = schemas[key] { return kept }
        let entry: Database.Schema = schema(for: type)
        schemas[key] = entry
        return entry
    }

    /// In the writer transaction, refresh a type when another connection committed since
    /// the last pass. SQLite leaves main.data_version unchanged for our own commits.
    mutating func register(_ entry: Database.Schema) throws {
        let key: ObjectIdentifier = ObjectIdentifier(entry.type)
        let version: Int64 = try dataVersion(of: "main")
        if schemas[key] != nil, reconciledVersions[key] == version { return }
        try reconcile(entry)
        if entry.assets != nil { try countAssets(in: entry.table) }
        schemas[key] = entry
        reconciledVersions[key] = version
    }
}
