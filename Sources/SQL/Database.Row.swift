public import Foundation
public import Versioning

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

        /// A row from raw data, such as a sync download, before any model type has read it.
        public init(id: ID, schema: UUID? = nil, modified: Date = Date(), errorMessage: String? = nil, value: Data?, base: Data? = nil, tag: Data? = nil) {
            self.id = id
            self.schema = schema
            self.modified = modified
            self.errorMessage = errorMessage
            self.value = value
            self.base = base
            self.tag = tag
        }

        /// A new row holding `model`, written by the version of its type identified by `schema`.
        public init<Model: Encodable & Identifiable>(_ model: Model, schema: UUID, modified: Date = Date()) throws where Model.ID: Encodable {
            self.init(
                id: try JSONRepresentation(model.id),
                schema: schema,
                modified: modified,
                value: try JSONBEncoder().encode(model)
            )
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
