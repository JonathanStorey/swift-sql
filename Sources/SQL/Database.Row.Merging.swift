import Foundation
import Versioning

extension Database.Row {
    /// How a row differs from its own ancestor, as `git status` describes a file from its working copy alone.
    enum Status: Hashable, Sendable {
        /// The value is still the ancestor's.
        case unmodified
        /// The ancestor had no value, and the row has one: created here and never uploaded, or a new draft.
        case inserted
        /// Both have a value, and they differ.
        case updated
        /// The ancestor had a value, and the row is a tombstone.
        case deleted
    }

    /// How the row differs from its own ancestor, worked out from its fields alone.
    ///
    /// The ancestor is `base` when there is one. Otherwise it is the value itself for a row that has synced, as a
    /// nil `base` then means the server has `value`, and nothing for a row that never has. For a draft, which has no
    /// `tag`, that is the version the app checked out, so `status` is what the app did; for a stored row it is the
    /// server's version, so `status` is what this device has not yet uploaded.
    var status: Status {
        let ancestor: Data? = tag == nil ? base : (base ?? value)
        return switch (ancestor, value) {
        case (let ancestor, let value) where ancestor == value: .unmodified
        case (nil, _): .inserted
        case (_, nil): .deleted
        default: .updated
        }
    }

    /// This stored row with `draft` saved over it, or nil when there is nothing to write.
    ///
    ///     let written: Database.Row? = try stored.merging(draft)   // nil: nothing to write
    ///
    /// Ours is the draft's ``status``. Theirs is measured here against the draft's `base`, the version the app
    /// checked out, because this row's own ``status`` is measured against the server's version instead. Each pair
    /// has one outcome:
    ///
    /// | Ours | Theirs | Outcome |
    /// |---|---|---|
    /// | unmodified | any | Nothing to write. |
    /// | any | unmodified | Fast-forward: the draft as it is, a value or a tombstone. |
    /// | deleted | deleted | Nothing to write. |
    /// | updated | deleted | Restore: the draft as it is, so an edit is not lost to a delete. |
    /// | deleted | updated | ``Database/Failure/localMergeConflict``, so a delete does not lose an edit. |
    /// | updated | updated | Three-way merge from the base, the draft winning each conflict; nothing if equal. |
    /// | inserted | inserted | Two-way merge, as both created the id; the draft wins; nothing if equal. |
    ///
    /// Every other pair cannot happen: an inserted side had no base, and an updated or deleted side had one.
    ///
    /// The result keeps this row's `tag`, and its `base` is the server's version: this row's `base`, or its value
    /// when it was in sync, or nil when it never synced. Its `failure` is clear.
    /// - Throws: ``Database/Failure/localMergeConflict``, or an error decoding or encoding the JSONB being merged.
    func merging(_ draft: Database.Row) throws -> Database.Row? {
        let ancestor: Data? = draft.base
        // What this row did since the app checked it out: the same four answers as `status`, against the draft's base.
        let theirs: Status = switch (ancestor, self.value) {
        case (let ancestor, let value) where ancestor == value: .unmodified
        case (nil, _): .inserted
        case (_, nil): .deleted
        default: .updated
        }
        // The value to write.
        let value: Data?
        switch (draft.status, theirs) {
        case (.unmodified, _), (.deleted, .deleted):
            return nil
        case (_, .unmodified), (.updated, .deleted):
            value = draft.value
        case (.deleted, .updated):
            throw Database.Failure.localMergeConflict
        case (.updated, .updated), (.inserted, .inserted):
            guard let ours: Data = draft.value, let stored: Data = self.value else {
                preconditionFailure("An inserted or updated row has a value.")
            }
            if ours == stored { return nil }
            // Merged as JSON under the draft's schema, so sets, identified arrays and optionals merge as their
            // types do. Favoring ours settles every conflict with the draft's side instead of throwing.
            let decoder: JSONBDecoder = JSONBDecoder()
            let mine: JSONRepresentation = try decoder.decode(JSONRepresentation.self, from: ours)
            let yours: JSONRepresentation = try decoder.decode(JSONRepresentation.self, from: stored)
            let schema: JSONSchema? = draft.schema.flatMap { (id: UUID) -> JSONSchema? in Database.schemas[id: id] }
            let strategy: DefaultMerge<JSONRepresentation> = DefaultMerge(favoring: .ours, using: schema)
            let merged: JSONRepresentation
            if let ancestor {
                let original: JSONRepresentation = try decoder.decode(JSONRepresentation.self, from: ancestor)
                merged = try strategy.merge(base: original, ours: mine, theirs: yours)
            } else {
                merged = try strategy.merge(ours: mine, theirs: yours)
            }
            value = try JSONBEncoder().encode(merged)
            if value == stored { return nil }
        case (.inserted, .updated), (.inserted, .deleted), (.updated, .inserted), (.deleted, .inserted):
            preconditionFailure("An inserted side had no base, and an updated or deleted side had one.")
        }

        // The server's version: kept while the written value differs from it. A row that never synced has none.
        let server: Data? = tag == nil ? nil : (base ?? self.value)
        return Database.Row(
            id: draft.id,
            schema: draft.schema,
            modified: draft.modified,
            failure: nil,
            value: value,
            base: server == value ? nil : server,
            tag: tag
        )
    }
}
