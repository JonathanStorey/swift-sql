import Foundation
import Versioning

extension Database {
    /// One stored document and its sync state, independent of any Swift type.
    ///
    /// A row keeps up to three versions of its document, named as a three-way merge names them:
    /// - `theirs`, the server's version, which `tag` describes;
    /// - `ours`, this device's version, nil while it has no change of its own;
    /// - `base`, the server's version `ours` was made from, nil while that is still `theirs`.
    ///
    /// The state lives in which fields are nil, so no status can disagree with the data:
    ///
    /// | `tag` | `ours` | `base` | State |
    /// |---|---|---|---|
    /// | nil | set | nil | New: never uploaded. |
    /// | set | nil | nil | In sync: `theirs` is the value. |
    /// | set | set | nil | Edited here: `ours` waits to upload over `theirs`. |
    /// | set | set | set | The server moved under an edit: `ours` merges from `base` with `theirs` before it uploads. |
    ///
    /// A deletion made here is ``tombstone`` in `ours`, and one on the server is a nil `theirs` with a `tag`; a row
    /// whose ``value`` is nil is kept until its deletion has synced. A synced row holds one document, so most rows
    /// cost no more than a single value.
    ///
    /// A context's drafts have the same shape: `ours` is the app's edit, and `base` the container's value it is based
    /// on, nil when there was none; `theirs` and `tag` stay nil.
    struct Row: Sendable, Hashable, Identifiable {
        /// The value's id in its canonical JSON form: the scalar `JSONEncoder` writes (a number or a string), so
        /// rows written from raw data and from a value produce the same key. Composite ids are objects or arrays.
        typealias ID = JSONRepresentation

        /// What `ours` holds for a deletion made here: JSONB `null`, one byte no value encodes to, so a deletion is
        /// never mistaken for no change.
        static let tombstone: Data = Data([0x00])

        var id: ID
        /// A schema that fully describes ``value``: the app would write it back unchanged. Nil when unknown, as for a
        /// row downloaded from a server, until registering its type or a save validates it.
        var schema: UUID?
        /// When ``value`` last changed on this device.
        var modified: Date
        /// Why the row is stuck, such as a merge conflict; nil when healthy.
        var failure: Failure?
        /// This device's version as JSONB, or ``tombstone`` for a deletion made here; nil while it has no change of
        /// its own.
        var ours: Data?
        /// The server's version as JSONB, as of `tag`; nil when the server has none, because the row never synced or
        /// the server deleted it.
        var theirs: Data?
        /// The server's version `ours` was made from, while the server has moved on to `theirs`: the ancestor of a
        /// merge still to make. Nil while `ours` was made from `theirs`, and ``tombstone`` when it was made from
        /// nothing, such as a row created here under an id the server then sent too.
        var base: Data?
        /// The server's metadata for `theirs`, such as an ETag or `CKRecord` system fields; nil means never synced.
        var tag: Data?

        /// A new row holding `value`, as an app creates one: keyed by its `id`, modified now, and never synced.
        ///
        /// `schema` stays nil until the database writes the row and stamps it with the schema of the table's type.
        init<T: Codable & Identifiable>(_ value: T) throws where T.ID: Codable {
            self.init(
                id: try ID(id: value.id),
                schema: nil,
                modified: Date(),
                ours: try JSONBEncoder().encode(value)
            )
        }

        /// A row with every field given, as the database reads one or a sync download writes one.
        init(
            id: ID, schema: UUID?, modified: Date, failure: Failure? = nil,
            ours: Data? = nil, theirs: Data? = nil, base: Data? = nil, tag: Data? = nil
        ) {
            self.id = id
            self.schema = schema
            self.modified = modified
            self.failure = failure
            self.ours = ours
            self.theirs = theirs
            self.base = base
            self.tag = tag
        }

        /// The document as JSONB: `ours` when this device has a change, otherwise `theirs`; nil when deleted.
        var value: Data? {
            guard let ours else { return theirs }
            return ours == Self.tombstone ? nil : ours
        }

        /// Whether the row is a tombstone for a deleted document.
        var isDeleted: Bool { value == nil }

        /// Whether the row holds a change the server has not seen: it was never uploaded, or it was edited since.
        var needsUpload: Bool { ours != nil }

        /// Whether the server moved on under this device's change, so `ours` must merge with `theirs` before it
        /// uploads. Registering the row's type makes the merge, as a save makes it for a type already registered.
        var needsMerge: Bool { base != nil }

        /// The document as compact JSON text, as a server stores it, or nil when deleted.
        ///
        ///     let body: String? = try row.json   // {"id":1,"name":"Ada"}
        ///
        /// Read without a type, so every field is written, including ones the app's type does not know.
        /// - Throws: `DecodingError` when the stored JSONB is not valid.
        var json: String? {
            get throws {
                guard let value: Data = value else { return nil }
                return try JSONBDecoder().decode(JSONRepresentation.self, from: value).description
            }
        }

        /// Reads a draft or settled row without changing it. A tombstone or unreadable value is absent.
        func read<T: Decodable>(_ type: T.Type) -> T? {
            guard let value else { return nil }
            return try? JSONBDecoder().decode(type, from: value)
        }

        /// Decodes the document as `type`.
        /// - Throws: `DecodingError.valueNotFound` for a deleted row, or the decoder's error.
        func decode<T: Decodable>(_ type: T.Type = T.self) throws -> T {
            guard let value: Data = value else {
                throw DecodingError.valueNotFound(type, .init(codingPath: [], debugDescription: "The row \(id) is deleted."))
            }
            return try JSONBDecoder().decode(type, from: value)
        }
    }
}

extension JSONRepresentation {
    /// The key a row keeps for a value's `id`: the same JSON as ``init(_:)``, built directly for a `UUID`, the one
    /// common id type the encoder is slow for. `String` and `Int` ids are already nearly free through the encoder,
    /// and a cast for each would cost more than it saves.
    ///
    ///     let key: Database.Row.ID = try Database.Row.ID(id: person.id)   // .string("E621E1F8-…")
    ///
    /// The type is compared rather than cast: a failed `as? UUID` costs more than an `Int` id's whole encoding.
    /// A UUID's text, as `uuidString` spells it, is written straight into the string's own storage.
    init<T: Encodable>(id: T) throws {
        guard T.self == UUID.self else { try self.init(id); return }
        let uuid: uuid_t = (id as! UUID).uuid
        let text: String = withUnsafeBytes(of: uuid) { (bytes: UnsafeRawBufferPointer) -> String in
            String(unsafeUninitializedCapacity: 36) { (text: UnsafeMutableBufferPointer<UInt8>) -> Int in
                let digits: StaticString = "0123456789ABCDEF"
                var index: Int = 0
                for offset: Int in 0..<16 {
                    let byte: UInt8 = bytes[offset]
                    // 8-4-4-4-12: a hyphen before bytes 4, 6, 8 and 10.
                    if offset == 4 || offset == 6 || offset == 8 || offset == 10 {
                        text[index] = UInt8(ascii: "-")
                        index += 1
                    }
                    text[index] = digits.utf8Start[Int(byte >> 4)]
                    text[index + 1] = digits.utf8Start[Int(byte & 0x0F)]
                    index += 2
                }
                return index
            }
        }
        self = .string(text)
    }
}
