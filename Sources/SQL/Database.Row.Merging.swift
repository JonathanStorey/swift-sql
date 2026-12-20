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
    /// The ancestor is the version `ours` was made from: `base` when there is one, otherwise `theirs`, and none when
    /// `base` is a ``tombstone``. For a draft that is the version the app checked out, so `status` is what the app
    /// did; for a stored row it is the server's version, so `status` is what this device has not yet uploaded. A row
    /// with no `ours` is unmodified.
    var status: Status {
        guard ours != nil else { return .unmodified }
        let ancestor: Data? = base == Self.tombstone ? nil : (base ?? theirs)
        return switch (ancestor, value) {
        case (let ancestor, let value) where ancestor == value: .unmodified
        case (nil, _): .inserted
        case (_, nil): .deleted
        default: .updated
        }
    }

    /// This stored row with `draft` saved over it, or nil when there is nothing to write.
    ///
    ///     let written: Database.Row? = try stored.merging(draft, using: schema)   // nil: nothing to write
    ///
    /// Ours is the draft's ``status``. Theirs is measured here against the version the app checked out, the draft's
    /// `base`, or its `theirs` when it has none, as a write of the stored row hands it over, because this row's own ``status`` is measured against the server's version instead. Each pair has
    /// one outcome:
    ///
    /// | Ours | Theirs | Outcome |
    /// |---|---|---|
    /// | unmodified | any | Nothing to write, unless a merge with the server failed: then the draft as it is. |
    /// | any | unmodified | Fast-forward: the draft as it is, a value or a tombstone. |
    /// | deleted | deleted | Nothing to write, unless a merge with the server failed: then the tombstone. |
    /// | updated | deleted | Restore: the draft as it is, so an edit is not lost to a delete. |
    /// | deleted | updated | ``Database/Failure/localMergeConflict``, so a delete does not lose an edit. |
    /// | updated | updated | Three-way merge from the base, the draft winning each conflict; nothing if it equals this row. |
    /// | inserted | inserted | Two-way merge, as both created the id; the draft wins; nothing if it equals this row. |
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
    /// `failure` is clear, and so is `base` when this row had a failure: writing over a merge with the server that
    /// failed settles it as the app chose.
    /// - Throws: ``Database/Failure/localMergeConflict``; ``Database/Failure/schemaMismatch`` when the result does
    ///   not decode as the app's type; or an error decoding or encoding the JSONB being merged.
    ///
    /// `entry` is the draft's type, as the connection registered it: its schema guides the merge, and it decodes the
    /// result.
    func merging(_ draft: Database.Row, using entry: Database.Schema) throws -> Database.Row? {
        // The version the app checked out.
        let ancestor: Data? = draft.base ?? draft.theirs
        let decoder: JSONBDecoder = JSONBDecoder()

        // Carry forward. When another version of the app wrote this row, the version the draft came from may hold
        // top-level properties the app's type does not know; the app dropped them when it decoded and encoded the
        // value again. They are put back into the draft from that version, so a merge keeps them, and any change the
        // other version made to them since wins. Nested objects are not completed.
        var draft: Database.Row = draft
        var carried: Bool = false
        if schema != draft.schema, let ancestor, let drafted: Data = draft.value {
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
            // Nothing new, unless a merge with the server failed under this row: the app writing its version again,
            // such as deleting again over a local merge conflict, settles that merge as the app chose.
            guard failure != nil, base != nil else { return nil }
            value = draft.value
        case (_, .unmodified), (.updated, .deleted):
            value = draft.value
        case (.deleted, .updated):
            throw Database.Failure.localMergeConflict
        case (.updated, .updated), (.inserted, .inserted):
            guard let ours: Data = draft.value, let stored: Data = self.value else {
                preconditionFailure("An inserted or updated row has a value.")
            }
            // Merged even when the two are equal: both sides making the same change to a `Mergeable` value, such as
            // adding one like each, adds up. A draft is never an echo of the row it saves over.
            // Merged as JSON by the type's own rules, so `Mergeable` values, identified arrays, sets and optionals
            // merge as their types do. Favoring ours settles every conflict with the draft's side instead of throwing.
            let mine: JSONRepresentation = try decoder.decode(JSONRepresentation.self, from: ours)
            let yours: JSONRepresentation = try decoder.decode(JSONRepresentation.self, from: stored)
            let strategy: DefaultMerge<JSONRepresentation> = entry.merge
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
        if changed, let value {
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
        // Writing over a merge with the server that failed settles it as the app chose, or it would fail again.
        if failure != nil { written.base = nil }
        // Ours only while it differs from the server's version; nothing of its own is in sync, and needs no base.
        written.ours = value == theirs ? nil : (value ?? Self.tombstone)
        if written.ours == nil { written.base = nil }
        return written
    }
}

extension Database.Row {
    /// Settles this row as the app's type, `entry`, returning its value, or nil for a tombstone or a value that does
    /// not decode.
    ///
    ///     var settled: Database.Row = stored
    ///     let person: Person? = settled.reconcile(as: Person.self, using: schema)
    ///     if settled != stored { try connection.insert(settled, into: schema.table) }
    ///
    /// It only changes the row, never throws, and touches no database, so registering a type, a read, and a
    /// download all settle a row the same way:
    /// 1. A merge the server left waiting, ``needsMerge``, is settled by the type's merge, this device winning each
    ///    conflict. A merge that fails is stamped on the row, which keeps this device's version.
    /// 2. The value is decoded. A row with the app's schema decodes straight away; any other is stamped with the
    ///    app's schema when the type reads every key of every object in it, as a row's `schema` means one that fully
    ///    describes its value, so saving carries forward the fields of a row whose schema is not the app's. Key
    ///    order and number spelling do not matter, so a server's JSON settles as the app's own does. The check
    ///    counts keys, so a hand-written `init(from:)` that reads one key twice, after another key, could hide a
    ///    field the type lacks in the same object; saving would then drop that field.
    /// 3. A value that does not decode is stamped ``Database/Failure/schemaMismatch``, and one that does clears that
    ///    stamp, unless a failed merge stamped its own.
    ///
    /// A row with the app's schema, no failure, and no `base` is settled: every write through a registered type
    /// leaves its row that way, so a fetch can read it without this.
    @discardableResult
    mutating func reconcile<T: Codable & SendableMetatype>(as type: T.Type, using entry: Database.Schema) -> T? {
        // Whether no merge is left waiting; a failed one keeps its own failure stamped.
        var merged: Bool = true
        if needsMerge {
            do throws(Database.Failure) { try merge(as: type, using: entry.merge) }
            catch { failure = error; merged = false }
        }
        guard let value: Data = value else { return nil }
        do {
            let decoded: T
            if schema == entry.id {
                decoded = try JSONBDecoder().decode(type, from: value)
            } else {
                // A row with fields the app lacks, such as a newer version's or the server's, stays unstamped, so
                // saving carries them forward.
                let checked: (value: T, readsEveryKey: Bool) = try JSONBDecoder().decode(type, checking: value)
                decoded = checked.value
                if checked.readsEveryKey { schema = entry.id }
            }
            if merged, failure == .schemaMismatch { failure = nil }
            return decoded
        } catch {
            failure = .schemaMismatch
            return nil
        }
    }

    /// Settles a merge the server left waiting, ``needsMerge``: merges `ours` with `theirs` from `base` by `strategy`,
    /// this device winning each conflict, so the row is ready to upload.
    ///
    ///     try merge(as: type, using: entry.merge)
    ///
    /// Only ``reconcile(as:using:)`` merges, as a download of a type not registered yet cannot: the merge waits for
    /// the type. Each side's change is measured against `base`, the server's
    /// version `ours` was made from:
    ///
    /// | Here | On the server | Outcome |
    /// |---|---|---|
    /// | unmodified | any | The server's version: `ours` clears. |
    /// | any | unmodified | `ours` as it is. |
    /// | deleted | deleted | Both deleted: `ours` clears. |
    /// | updated | deleted | ``Database/Failure/deletedOnServer``, so an edit is not lost to a delete. |
    /// | deleted | updated | ``Database/Failure/localMergeConflict``, so a delete does not lose an edit. |
    /// | updated | updated | Three-way merge from `base`. |
    /// | inserted | inserted | Two-way merge, as both created the id: `base` is a ``tombstone``. |
    ///
    /// A merged value must decode as `type`, so the app can read what it will upload. It goes in `ours`, or clears it
    /// when it is the server's version, and `schema` clears whenever the value changes, until reconcile validates
    /// it. Any settled
    /// merge clears `base` and `failure`, as every failure was judged against the versions before. A row with no
    /// `base` is left as it is.
    /// - Throws: ``Database/Failure/deletedOnServer``, ``Database/Failure/localMergeConflict``,
    ///   ``Database/Failure/schemaMismatch`` when the merge does not decode as `type`, or
    ///   ``Database/Failure/serverMergeConflict`` when a version is not valid JSONB or the merge fails. The row is
    ///   left as it was, for the caller to stamp.
    private mutating func merge(as type: any (Codable & SendableMetatype).Type, using strategy: DefaultMerge<JSONRepresentation>) throws(Database.Failure) {
        guard let base else { return }
        let ancestor: Data? = base == Self.tombstone ? nil : base
        let previous: Data? = value
        // What the server did since `ours` was made: the same four answers as `status`, against the same ancestor.
        let theirChange: Status = switch (ancestor, theirs) {
        case (let ancestor, let theirs) where ancestor == theirs: .unmodified
        case (nil, _): .inserted
        case (_, nil): .deleted
        default: .updated
        }

        let merged: Data?
        switch (status, theirChange) {
        case (.unmodified, _), (.deleted, .deleted):
            merged = theirs
        case (_, .unmodified):
            merged = value
        case (.updated, .deleted):
            throw .deletedOnServer
        case (.deleted, .updated):
            throw .localMergeConflict
        case (.updated, .updated), (.inserted, .inserted):
            guard let ours: Data = value, let theirs: Data = theirs else {
                preconditionFailure("An inserted or updated side has a value.")
            }
            let decoder: JSONBDecoder = JSONBDecoder()
            let encoded: Data
            do {
                let mine: JSONRepresentation = try decoder.decode(JSONRepresentation.self, from: ours)
                let yours: JSONRepresentation = try decoder.decode(JSONRepresentation.self, from: theirs)
                let result: JSONRepresentation = if let ancestor {
                    try strategy.merge(base: try decoder.decode(JSONRepresentation.self, from: ancestor), ours: mine, theirs: yours)
                } else {
                    try strategy.merge(ours: mine, theirs: yours)
                }
                encoded = try JSONBEncoder().encode(result)
            } catch {
                throw .serverMergeConflict
            }
            // The decode check: the app must be able to read back what it uploads.
            do { _ = try decoder.decode(type, from: encoded) } catch { throw .schemaMismatch }
            merged = encoded
        case (.inserted, .updated), (.inserted, .deleted), (.updated, .inserted), (.deleted, .inserted):
            preconditionFailure("An inserted side had no base, and an updated or deleted side had one.")
        }

        // Ours only while it differs from the server's version; nothing of its own is in sync.
        ours = merged == theirs ? nil : (merged ?? Self.tombstone)
        self.base = nil
        failure = nil
        // The schema described the value before; a new one waits for registering or a save to validate it.
        if value != previous { schema = nil }
    }
}
