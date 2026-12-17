import Foundation
import Versioning

extension Database.Row {
    /// What a row did to a value since an ancestor version of it, as Core Data's `isInserted`, `isUpdated` and
    /// `isDeleted` say what happened to a managed object. No change is nil.
    enum Change: Hashable, Sendable {
        /// The ancestor had no value, and the row has one.
        case inserted
        /// Both have a value, and they differ.
        case updated
        /// The ancestor had a value, and the row is a tombstone.
        case deleted
    }

    /// What this row did since `ancestor`, or nil when its value is still `ancestor`.
    ///
    /// Two rows are compared by measuring both against the same ancestor: saving measures the draft and the stored
    /// row against the draft's `base`, the version the app started from, never against the stored row's own `base`,
    /// which is the server's version.
    func change(since ancestor: Data?) -> Change? {
        switch (ancestor, value) {
        case (let ancestor, let value) where ancestor == value: nil
        case (nil, _?): .inserted
        case (_?, nil): .deleted
        case (_?, _?): .updated
        // Both nil are equal, caught by the first case.
        case (nil, nil): nil
        }
    }

    /// This stored row with `draft` saved over it, or nil when there is nothing to write.
    ///
    ///     let merged: Database.Row? = try stored?.merging(draft) ?? draft
    ///
    /// Both rows are measured against the draft's `base`, and each pair of changes, ours (the draft's) and theirs
    /// (this row's), has one outcome:
    ///
    /// | Ours | Theirs | Outcome |
    /// |---|---|---|
    /// | none | any | Nothing to write. |
    /// | any | none | Fast-forward: the draft as it is, a value or a tombstone. |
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
        // The value to write, with the schema that describes it.
        let value: Data?
        switch (draft.change(since: ancestor), change(since: ancestor)) {
        case (nil, _), (.deleted, .deleted):
            return nil
        case (_, nil), (.updated, .deleted):
            value = draft.value
        case (.deleted, .updated):
            throw Database.Failure.localMergeConflict
        case (.updated, .updated), (.inserted, .inserted):
            guard let ours: Data = draft.value, let theirs: Data = self.value else {
                preconditionFailure("An inserted or updated row has a value.")
            }
            if ours == theirs { return nil }
            // Merged as JSON under the draft's schema, so sets, identified arrays and optionals merge as their
            // types do. Favoring ours settles every conflict with the draft's side instead of throwing.
            let decoder: JSONBDecoder = JSONBDecoder()
            let mine: JSONRepresentation = try decoder.decode(JSONRepresentation.self, from: ours)
            let yours: JSONRepresentation = try decoder.decode(JSONRepresentation.self, from: theirs)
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
            if value == theirs { return nil }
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
