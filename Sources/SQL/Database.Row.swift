public import Foundation
public import Versioning
import Synchronization

extension Database {
    /// One stored document and its sync state, independent of any model type.
    ///
    /// The state lives in which fields are nil, so no status can disagree with the data:
    ///
    /// | `tag` | `base` | State |
    /// |---|---|---|
    /// | nil | nil | New: never uploaded. |
    /// | set | nil | In sync: `value` is what the server has. |
    /// | set | set | Edited locally: needs upload, and `base` is the merge ancestor. |
    ///
    /// A nil `value` marks a deleted row (a tombstone), kept until the deletion has synced.
    public struct Row: Sendable, Hashable, Identifiable {
        /// The model's id in its canonical JSON form: the scalar `JSONEncoder` writes (a number or a string), so
        /// rows written from raw data and from a model produce the same key. Composite ids are objects or arrays.
        public typealias ID = JSONRepresentation

        public var id: ID
        /// The version of the model type that wrote `value`; nil when written from raw data and not yet read
        /// by a type.
        public var schema: UUID?
        /// When `value` last changed on this device.
        public var modified: Date
        /// Why the last sync or migration of this row failed; nil when healthy.
        public var errorMessage: String?
        /// The document as JSONB; nil marks a deleted row.
        public var value: Data?
        /// The server's version as JSONB, kept while `value` differs from it; nil means the same as `value`.
        public var base: Data?
        /// The server's metadata for `base`, such as an ETag or `CKRecord` system fields; nil means never synced.
        public var tag: Data?

        /// A new row holding `value`, as an app creates one: keyed by its `id`, stamped with its type's schema, and
        /// modified now.
        ///
        /// The schema is inferred from `T`'s `Decodable` conformance once per type and then cached, so only the
        /// first row of each type pays for inference.
        public init<T: Codable & Identifiable>(_ value: T) throws where T.ID: Codable {
            self.init(
                id: try JSONRepresentation(value.id),
                schema: try Row.schema(of: T.self),
                modified: Date(),
                value: try JSONBEncoder().encode(value)
            )
        }

        /// A row with every field given, as the database reads one or a sync download writes one.
        init(id: ID, schema: UUID?, modified: Date, errorMessage: String? = nil, value: Data?, base: Data? = nil, tag: Data? = nil) {
            self.id = id
            self.schema = schema
            self.modified = modified
            self.errorMessage = errorMessage
            self.value = value
            self.base = base
            self.tag = tag
        }

        /// The schema ids already inferred, by type.
        private static let schemas: Mutex<[ObjectIdentifier: UUID]> = Mutex([:])

        /// The id of the schema `JSONSchema(for:)` infers for `type`, inferred once per type.
        private static func schema<T: Decodable>(of type: T.Type) throws -> UUID {
            let key: ObjectIdentifier = ObjectIdentifier(type)
            if let schema: UUID = schemas.withLock({ $0[key] }) { return schema }
            // Inferred outside the lock: two threads may both infer a new type, and both get the same id.
            let schema: UUID = try JSONSchema(for: type).id
            schemas.withLock { $0[key] = schema }
            return schema
        }

        /// Whether the row is a tombstone for a deleted document.
        public var isDeleted: Bool { value == nil }

        /// Whether the row holds changes the server has not seen: it was never uploaded, or it was edited since.
        public var needsUpload: Bool { tag == nil || base != nil }

        /// Decodes the document as `type`.
        /// - Throws: `DecodingError.valueNotFound` for a deleted row, or the decoder's error.
        public func decode<Model: Decodable>(_ type: Model.Type = Model.self) throws -> Model {
            guard let value: Data = value else {
                throw DecodingError.valueNotFound(type, .init(codingPath: [], debugDescription: "The row \(id) is deleted."))
            }
            return try JSONBDecoder().decode(type, from: value)
        }
    }
}
