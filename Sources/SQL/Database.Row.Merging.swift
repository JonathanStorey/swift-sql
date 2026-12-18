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
    /// The ancestor is the version `ours` was made from: `base` when there is one, otherwise `theirs`. For a draft
    /// that is the version the app checked out, so `status` is what the app did; for a stored row it is the server's
    /// version, so `status` is what this device has not yet uploaded. A row with no `ours` is unmodified.
    var status: Status {
        guard ours != nil else { return .unmodified }
        let ancestor: Data? = base ?? theirs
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
    /// Ours is the draft's ``status``. Theirs is measured here against the version the app checked out, the draft's
    /// `theirs`, because this row's own ``status`` is measured against the server's version instead. Each pair has
    /// one outcome:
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
    /// Every other pair cannot happen: an inserted side had no ancestor, and an updated or deleted side had one.
    ///
    /// When another version of the app wrote this row, top-level properties the app's type does not know are carried
    /// forward from the version the draft checked out, so saving never drops them, and the result keeps this row's
    /// schema. Any value
    /// that is not the draft exactly as the app encoded it, merged or carried, must decode as the app's type.
    ///
    /// The result keeps this row's server state, `theirs`, `base` and `tag`, and holds the written value in `ours`:
    /// nil when it is the server's version again, so the row is back in sync, and ``tombstone`` for a deletion. Its
    /// `failure` is clear.
    /// - Throws: ``Database/Failure/localMergeConflict``; ``Database/Failure/schemaMismatch`` when the result does
    ///   not decode as the app's type; or an error decoding or encoding the JSONB being merged.
    func merging(_ draft: Database.Row) throws -> Database.Row? {
        // The version the app checked out.
        let ancestor: Data? = draft.base ?? draft.theirs
        // The draft's type, as this process inferred it: its schema guides the merge, and it decodes the result.
        let entry: (id: JSONSchema.ID, table: String, schema: JSONSchema, type: any (Codable & SendableMetatype).Type)? =
            draft.schema.flatMap { (id: UUID) in Database.schemas[id: id] }
        let decoder: JSONBDecoder = JSONBDecoder()

        // Carry forward. When another version of the app wrote this row, the version the draft came from may hold
        // top-level properties the app's type does not know; the app dropped them when it decoded and encoded the
        // model again. They are put back into the draft from that version, so a merge keeps them, and any change the
        // other version made to them since wins. Nested objects are not completed.
        var draft: Database.Row = draft
        var carried: Bool = false
        if schema != draft.schema, let entry, let ancestor, let drafted: Data = draft.value {
            var root: JSONSchema = entry.schema
            while case .annotated(let inner, _) = root { root = inner }
            if case .object(let properties, _) = root,
               case .object(let original) = try decoder.decode(JSONRepresentation.self, from: ancestor),
               case .object(var completed) = try decoder.decode(JSONRepresentation.self, from: drafted) {
                let known: Set<String> = Set(properties.map(\.key))
                let unknown: JSONRepresentation.Object = original.filter { (pair: (key: String, value: JSONRepresentation)) -> Bool in
                    !known.contains(pair.key) && !completed.contains { $0.key == pair.key }
                }
                if !unknown.isEmpty {
                    completed += unknown
                    draft.ours = try JSONBEncoder().encode(JSONRepresentation.object(completed))
                    carried = true
                }
            }
        }

        // What this row did since the app checked it out: the same four answers as `status`, against that version.
        let theirChange: Status = switch (ancestor, self.value) {
        case (let ancestor, let value) where ancestor == value: .unmodified
        case (nil, _): .inserted
        case (_, nil): .deleted
        default: .updated
        }
        // The value to write, and whether it is anything but the draft exactly as the app encoded it.
        let value: Data?
        var changed: Bool = carried
        switch (draft.status, theirChange) {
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
            let mine: JSONRepresentation = try decoder.decode(JSONRepresentation.self, from: ours)
            let yours: JSONRepresentation = try decoder.decode(JSONRepresentation.self, from: stored)
            let strategy: DefaultMerge<JSONRepresentation> = DefaultMerge(favoring: .ours, using: entry?.schema)
            let merged: JSONRepresentation
            if let ancestor {
                let original: JSONRepresentation = try decoder.decode(JSONRepresentation.self, from: ancestor)
                merged = try strategy.merge(base: original, ours: mine, theirs: yours)
            } else {
                merged = try strategy.merge(ours: mine, theirs: yours)
            }
            value = try JSONBEncoder().encode(merged)
            if value == stored { return nil }
            changed = true
        case (.inserted, .updated), (.inserted, .deleted), (.updated, .inserted), (.deleted, .inserted):
            preconditionFailure("An inserted side had no base, and an updated or deleted side had one.")
        }

        // The decode check. A value the app encoded is valid by construction; a merged or completed one must still
        // decode as the app's type, or the app would write data it cannot read back.
        if changed, let value, let entry {
            do {
                _ = try decoder.decode(entry.type, from: value)
            } catch {
                throw Database.Failure.schemaMismatch
            }
        }

        var written: Database.Row = self
        // Carried properties belong to the stored row's shape, which the app's own schema does not describe.
        written.schema = carried ? schema : draft.schema
        written.modified = draft.modified
        written.failure = nil
        // Ours only while it differs from the server's version; nothing of its own is in sync, and needs no base.
        written.ours = value == theirs ? nil : (value ?? Self.tombstone)
        if written.ours == nil { written.base = nil }
        return written
    }
}
