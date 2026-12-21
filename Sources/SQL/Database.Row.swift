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
        /// On an app draft this describes the checkout in ``base``, independent of later edits or downloads.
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
        /// The upload sent and not yet answered; nil when none is in flight. While it is set, a server version that
        /// arrives waits beside `ours`, unmerged, until the answer says whether the server took what was sent.
        var upload: Upload?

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
            ours: Data? = nil, theirs: Data? = nil, base: Data? = nil, tag: Data? = nil, upload: Upload? = nil
        ) {
            self.id = id
            self.schema = schema
            self.modified = modified
            self.failure = failure
            self.ours = ours
            self.theirs = theirs
            self.base = base
            self.tag = tag
            self.upload = upload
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
        /// While an upload is in flight the merge waits for its answer: its ancestor is what was sent if the server
        /// saved it, and `base` if not.
        var needsMerge: Bool { base != nil && upload == nil }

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

        /// Decodes the document as `type`.
        /// - Throws: `DecodingError.valueNotFound` for a deleted row, or the decoder's error.
        func decode<T: Decodable>(_ type: T.Type = T.self, assetsDirectory: URL? = nil) throws -> T {
            guard let value: Data = value else {
                throw DecodingError.valueNotFound(type, .init(codingPath: [], debugDescription: "The row \(id) is deleted."))
            }
            return try JSONBDecoder(assetsDirectory: assetsDirectory).decode(type, from: value)
        }
    }
}

extension Database.Row {
    /// One upload of a row, from when ``Database/Context/fetchPending(type:limit:)`` hands it out until the server's
    /// answer is received: the same request every time it is handed out, so sending it again after an answer was
    /// lost is answered as the first send was.
    ///
    /// The server keeps `key` with the version it saves and answers a save whose key it already took with that
    /// version's tag, saving nothing again: an idempotency key, as HTTP services and payment APIs take one.
    ///
    /// A class, so a row holds one reference rather than its fields: every row is copied often while it merges, and
    /// almost none has an upload in flight.
    final class Upload: Sendable, Hashable {
        /// The key the server keeps with the version this upload saves.
        let key: UUID
        /// The row's tag when the upload was made: the server version it was made from, if any.
        let tag: Data?
        /// Whether the server had no version, so the save makes a new record whatever `tag` names, such as a
        /// deletion on the server.
        let creates: Bool
        /// What was sent: JSONB, or ``Database/Row/tombstone`` for a deletion.
        let sent: Data

        /// The tag the save must name as the server's live version, or nil to save a new record.
        var expected: Data? { creates ? nil : tag }

        /// What was sent as compact JSON text, as the server stores it, or nil for a deletion.
        /// - Throws: `DecodingError` when the stored JSONB is not valid.
        var json: String? {
            get throws {
                guard sent != Database.Row.tombstone else { return nil }
                return try JSONBDecoder().decode(JSONRepresentation.self, from: sent).description
            }
        }

        init(key: UUID, tag: Data?, creates: Bool, sent: Data) {
            self.key = key
            self.tag = tag
            self.creates = creates
            self.sent = sent
        }

        /// The upload as the `upload` column keeps it: the key's 16 bytes, one byte of flags (1: has a tag, 2:
        /// creates), the tag's length as 4 big-endian bytes and the tag, then what was sent.
        var data: Data {
            var data: Data = withUnsafeBytes(of: key.uuid) { (bytes: UnsafeRawBufferPointer) -> Data in Data(bytes) }
            data.append((tag == nil ? 0 : 1) | (creates ? 2 : 0))
            let count: UInt32 = UInt32(tag?.count ?? 0)
            withUnsafeBytes(of: count.bigEndian) { (bytes: UnsafeRawBufferPointer) -> Void in data.append(contentsOf: bytes) }
            if let tag { data.append(tag) }
            data.append(sent)
            return data
        }

        /// The upload `data` holds, as ``data`` writes it; nil when it is too short to be one.
        convenience init?(_ data: Data) {
            let bytes: [UInt8] = [UInt8](data)
            guard bytes.count >= 21 else { return nil }
            let key: UUID = bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> UUID in UUID(uuid: raw.loadUnaligned(as: uuid_t.self)) }
            let flags: UInt8 = bytes[16]
            let count: Int = bytes[17..<21].reduce(0) { (total: Int, byte: UInt8) -> Int in total << 8 | Int(byte) }
            guard bytes.count >= 21 + count else { return nil }
            self.init(key: key, tag: flags & 1 == 0 ? nil : Data(bytes[21..<(21 + count)]), creates: flags & 2 != 0, sent: Data(bytes[(21 + count)...]))
        }

        static func == (lhs: Upload, rhs: Upload) -> Bool {
            lhs.key == rhs.key && lhs.tag == rhs.tag && lhs.creates == rhs.creates && lhs.sent == rhs.sent
        }

        func hash(into hasher: inout Hasher) { hasher.combine(key) }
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

    /// The key for `id`, the id of a value of `type`, as ``init(id:)`` makes it, for a context's operations, which
    /// never throw for their keys: an id that cannot encode as JSON is a programmer error, and traps.
    init<T: Encodable>(key id: T, of type: Any.Type) {
        do {
            try self.init(id: id)
        } catch {
            preconditionFailure("The id of \(type) cannot be stored: \(error)")
        }
    }
}
