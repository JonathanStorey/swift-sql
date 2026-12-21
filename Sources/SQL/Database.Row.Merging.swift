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

        /// How `value` differs from `ancestor`, nil for none: what one side of a merge did since that version.
        init(ancestor: Data?, value: Data?) {
            self = switch (ancestor, value) {
            case (let ancestor, let value) where ancestor == value: .unmodified
            case (nil, _): .inserted
            case (_, nil): .deleted
            default: .updated
            }
        }
    }

    /// What two sides' changes since one ancestor come to, before either merge's own rules apply: the one decision
    /// behind saving a draft, ``merging(_:using:)``, and settling a server's version, ``merge(using:)``. Each maps
    /// every case in its own exhaustive `switch`, so how an app's edit and a server's change differ stays in view
    /// where each is made.
    enum Outcome: Hashable, Sendable {
        /// Ours changed nothing, or both deleted: theirs stands.
        case theirs
        /// Theirs changed nothing: ours stands.
        case ours
        /// Both changed the value, or both created it: a merge.
        case merge
        /// Ours edited what theirs deleted.
        case editedOverDeletion
        /// Ours deleted what theirs edited.
        case deletedOverEdit

        /// The outcome of `ours` and `theirs`, each what that side did since the same ancestor.
        init(ours: Status, theirs: Status) {
            self = switch (ours, theirs) {
            case (.unmodified, _), (.deleted, .deleted): .theirs
            case (_, .unmodified): .ours
            case (.updated, .deleted): .editedOverDeletion
            case (.deleted, .updated): .deletedOverEdit
            case (.updated, .updated), (.inserted, .inserted): .merge
            case (.inserted, .updated), (.inserted, .deleted), (.updated, .inserted), (.deleted, .inserted):
                preconditionFailure("An inserted side had no ancestor, and an updated or deleted side had one.")
            }
        }
    }

    /// `ours` and `theirs`, both JSONB, merged as JSON by `strategy`, `ours` winning each conflict: three ways from
    /// `base`, or two ways when there is none, as when both sides created the id. The one merge behind saving a
    /// draft, ``merging(_:using:)``, and settling a server's version, ``resolve(as:using:)``.
    ///
    /// Merged as JSON by the type's own rules, so `Mergeable` values, identified arrays, sets and optionals merge as
    /// their types do.
    /// - Throws: An error decoding a version as JSON, or merging or encoding the result.
    private static func merge(_ ours: Data, _ theirs: Data, from base: Data?, using entry: Database.Schema) throws -> Data {
        let decoder: JSONBDecoder = JSONBDecoder()
        func version(_ bytes: Data) throws -> JSONRepresentation {
            let document: JSONRepresentation = try decoder.decode(JSONRepresentation.self, from: bytes)
            return entry.assets?.resolving(document) ?? document
        }
        let strategy: DefaultMerge<JSONRepresentation> = entry.merge
        let mine: JSONRepresentation = try version(ours)
        let yours: JSONRepresentation = try version(theirs)
        let merged: JSONRepresentation = if let base {
            try strategy.merge(base: try version(base), ours: mine, theirs: yours)
        } else {
            try strategy.merge(ours: mine, theirs: yours)
        }
        let result: Data = try JSONBEncoder().encode(merged)
        return try entry.assets?.adopting(result) ?? result
    }

    /// How the row differs from its own ancestor, worked out from its fields alone.
    ///
    /// The ancestor is the version `ours` was made from: `base` when there is one, otherwise `theirs`, and none when
    /// `base` is a ``tombstone``. For a draft that is the version the app checked out, so `status` is what the app
    /// did; for a stored row it is the server's version, so `status` is what this device has not yet uploaded. A row
    /// with no `ours` is unmodified.
    var status: Status {
        guard ours != nil else { return .unmodified }
        return Status(ancestor: base == Self.tombstone ? nil : (base ?? theirs), value: value)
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
    /// A completed or merged value must decode as the app's type, and is stamped only when that type reads every key,
    /// including a field another device added after the checkout.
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
        // A stored row whose server version names another record stays failed: an app's save neither clears that nor
        // merges the other record's fields into this one.
        if failure == .schemaMismatch, let theirs, mismatches(theirs, using: entry) {
            throw Database.Failure.schemaMismatch
        }
        // The version the app checked out.
        let ancestor: Data? = draft.base ?? draft.theirs
        let decoder: JSONBDecoder = JSONBDecoder()

        // A draft whose bytes differ from its checkout may still hold the same value, as the app's type writes it: the
        // server's own key order or number spelling, or a nil the type leaves out. Such a draft is no edit. Compared
        // with its own checkout only, as two devices' equal edits must still merge.
        if let ancestor, let edited: Data = draft.value, ancestor != edited {
            let unchanged: Bool = try { () throws -> Bool in
                // Most edits change one scalar under the same keys: found without decoding either version.
                let changed: Bool = try ancestor.withUnsafeBytes { (lhs: UnsafeRawBufferPointer) throws -> Bool in
                    try edited.withUnsafeBytes { (rhs: UnsafeRawBufferPointer) throws -> Bool in
                        let old: JSONBDecoding = JSONBDecoding(bytes: lhs.assumingMemoryBound(to: UInt8.self))
                        let new: JSONBDecoding = JSONBDecoding(bytes: rhs.assumingMemoryBound(to: UInt8.self))
                        return try old.changedScalar(old.element(at: 0, end: lhs.count, codingPath: []), comparedWith: new, new.element(at: 0, end: rhs.count, codingPath: []))
                    }
                }
                if changed { return false }
                // The checkout as the app's type writes it. One the type cannot read is replaced by the edit.
                guard let checkout: any Codable = try? decoder.decode(entry.type, from: ancestor) else { return false }
                let projected: Data = try JSONBEncoder().encode(checkout)
                if projected == edited { return true }
                // A dictionary may encode its keys in another order, which keeps the length; compared as values, the
                // order does not count.
                guard projected.count == edited.count else { return false }
                return try decoder.decode(JSONRepresentation.self, from: projected) == decoder.decode(JSONRepresentation.self, from: edited)
            }()
            // Saving it again still settles a merge with the server that failed.
            if unchanged, failure == nil || base == nil { return nil }
        }

        // A draft of a type that may not read every field is completed from the checkout, never from a newer version,
        // so the merge tells a field the app left alone from one another device changed or removed.
        var draft: Database.Row = draft
        var carried: Bool = false
        if draft.schema != entry.id, let ancestor, let edited = draft.value, ancestor != edited,
           let completed: Data = try decoder.complete(edited, from: ancestor, using: entry) {
            draft.ours = completed
            carried = true
        }

        // What this row did since the app checked it out: the same four answers as `status`, against that version.
        let theirChange: Status = Status(ancestor: ancestor, value: self.value)
        // The value to write, and whether it is anything but the draft exactly as the app encoded it.
        let value: Data?
        var merged: Bool = false
        switch Outcome(ours: draft.status, theirs: theirChange) {
        case .theirs:
            // Nothing new, unless a merge with the server failed under this row: the app writing its version again,
            // such as deleting again over a local merge conflict, settles that merge as the app chose.
            guard failure != nil, base != nil else { return nil }
            value = draft.value
        case .ours, .editedOverDeletion:
            // The app's edit over a deletion restores the value, so an edit is not lost to a delete.
            value = draft.value
        case .deletedOverEdit:
            throw Database.Failure.localMergeConflict
        case .merge:
            guard let ours: Data = draft.value, let stored: Data = self.value else {
                preconditionFailure("An inserted or updated row has a value.")
            }
            // Merged even when the two are equal: both sides making the same change to a `Mergeable` value, such as
            // adding one like each, adds up. A draft is never an echo of the row it saves over. Favoring ours settles
            // every conflict with the draft's side instead of throwing.
            value = try Self.merge(ours, stored, from: ancestor, using: entry)
            if value == stored { return nil }
            merged = true
        }

        // A value written as the app encoded it is valid by construction, and its key was made from its own id. A merged
        // or completed one must still decode as the app's type with this row's id, or the app would write data it
        // cannot read back. Whether the type describes the value whole decides the stamp.
        var describes: Bool = true
        if merged || carried, let value {
            do {
                if merged {
                    // The other side may have added or removed fields the type does not model.
                    let checked: (value: any Codable, readsEveryKey: Bool) = try decoder.decode(entry.type, checking: value)
                    guard Self.matches(checked.value, id: id) else { throw Database.Failure.schemaMismatch }
                    describes = checked.readsEveryKey
                } else {
                    // A completed draft holds the fields just carried, which the type does not read, so it is never
                    // stamped and its keys need no counting.
                    let carriedValue: any Codable = try decoder.decode(entry.type, from: value)
                    guard Self.matches(carriedValue, id: id) else { throw Database.Failure.schemaMismatch }
                    describes = false
                }
            } catch {
                throw Database.Failure.schemaMismatch
            }
        }
        // Stamped only once the value's own id is known to be this row's key: a stamped row is read without either check.
        var written: Database.Row = self
        written.schema = describes ? entry.id : nil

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
    /// Whether `model`, a value decoded from a row, is that row's own: its `id`, read through its type, so computed ids
    /// and coding keys count, is the row's key `id`. A registered type that is not `Identifiable` has no id to check.
    static func matches(_ model: Any, id: ID) -> Bool {
        guard let record: any Identifiable = model as? any Identifiable else { return true }
        guard let key: any Encodable = record.id as? any Encodable else { return false }
        return (try? ID(id: key)) == id
    }

    /// Whether `bytes` decode as `entry`'s type with an id other than this row's key, as a server's version naming
    /// another record does. Bytes that do not decode are not a mismatch of ids.
    private func mismatches(_ bytes: Data, using entry: Database.Schema) -> Bool {
        guard let model: any Codable = try? JSONBDecoder().decode(entry.type, from: bytes) else { return false }
        return !Self.matches(model, id: id)
    }

    /// Whether the row must be settled before `entry`'s type reads it: stamped with another schema or none, waiting
    /// to merge, or failed. Any other row is read without a check.
    private func needsResolution(using entry: Database.Schema) -> Bool {
        schema != entry.id || needsMerge || failure != nil
    }

    /// The stored row's value as `type`, settled in memory without writing anything, or nil when deleted, unreadable,
    /// or another record's. A draft keeps its checkout in `base`, so a context decodes drafts directly instead.
    func read<T: Codable & SendableMetatype>(_ type: T.Type, using entry: Database.Schema) -> T? {
        guard needsResolution(using: entry) else { return try? decode(type, assetsDirectory: entry.assets?.directory) }
        return resolve(as: type, using: entry).value
    }

    /// The row settled as `type` reads it, and its value: a merge the server left waiting is made, and the value is
    /// checked to decode as `type` with the row's own id, then stamped when the type reads every field. A failure is
    /// stamped on the row instead, keeping the edit made here and its ancestor. Nothing is written: the caller does.
    private func resolve<T: Codable & SendableMetatype>(
        as type: T.Type, using entry: Database.Schema
    ) -> (row: Self, value: T?) {
        var row: Database.Row = self
        if needsMerge {
            // A version naming another record would merge its fields into this one under this id.
            if [theirs, base].contains(where: { (bytes: Data?) -> Bool in
                guard let bytes, bytes != Self.tombstone else { return false }
                return mismatches(bytes, using: entry)
            }) {
                row.failure = .schemaMismatch
                return (row, try? decode(type, assetsDirectory: entry.assets?.directory))
            }
            do throws(Database.Failure) { try row.merge(using: entry) }
            catch { row.failure = error }
        }
        guard let bytes: Data = row.value else { return (row, nil) }
        do {
            let decoded: T
            var describes: Bool = row.schema == entry.id
            if describes {
                decoded = try JSONBDecoder(assetsDirectory: entry.assets?.directory).decode(type, from: bytes)
            } else {
                // An unknown field requires preserving the original document on the next edit.
                let checked: (value: T, readsEveryKey: Bool) = try JSONBDecoder(assetsDirectory: entry.assets?.directory).decode(type, checking: bytes)
                decoded = checked.value
                describes = checked.readsEveryKey
            }
            guard Self.matches(decoded, id: id) else { throw Database.Failure.schemaMismatch }
            // Stamped only once the value's own id is this row's key: a stamped row is read without either check.
            if describes { row.schema = entry.id }
            if !row.needsMerge, row.failure == .schemaMismatch { row.failure = nil }
            return (row, decoded)
        } catch {
            // An unreadable merge must never replace a readable local edit or lose its ancestor.
            if needsMerge, row.value != value {
                row = self
                row.failure = .schemaMismatch
                return (row, try? decode(type, assetsDirectory: entry.assets?.directory))
            }
            row.schema = nil
            row.failure = .schemaMismatch
            return (row, nil)
        }
    }

    /// The row settled as ``resolve(as:using:)`` settles it, for a writer or a checkout that needs only its bytes: a
    /// row already settled is returned without decoding.
    func resolved(using entry: Database.Schema) -> Self {
        guard needsResolution(using: entry) else { return self }
        return resolve(as: entry.type, using: entry).row
    }

    /// Settles a merge the server left waiting, ``needsMerge``: merges `ours` with `theirs` from `base` by `strategy`,
    /// this device winning each conflict, so the row is ready to upload.
    ///
    ///     try merge(using: entry)
    ///
    /// Only ``resolve(as:using:)`` merges, as a download of a type not registered yet cannot: the merge waits for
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
    /// The resolver validates the candidate before accepting it. Failure leaves the versions intact.
    private mutating func merge(using entry: Database.Schema) throws(Database.Failure) {
        guard let base else { return }
        let ancestor: Data? = base == Self.tombstone ? nil : base
        let previous: Data? = value
        // What the server did since `ours` was made: the same four answers as `status`, against the same ancestor.
        let theirChange: Status = Status(ancestor: ancestor, value: theirs)

        let merged: Data?
        switch Outcome(ours: status, theirs: theirChange) {
        case .theirs:
            merged = theirs
        case .ours:
            merged = value
        case .editedOverDeletion:
            // A server's deletion stops an edit made here, for the app to restore it or let it go.
            throw .deletedOnServer
        case .deletedOverEdit:
            throw .localMergeConflict
        case .merge:
            guard let ours: Data = value, let theirs: Data = theirs else {
                preconditionFailure("An inserted or updated side has a value.")
            }
            guard let encoded: Data = try? Self.merge(ours, theirs, from: ancestor, using: entry) else { throw .serverMergeConflict }
            merged = encoded
        }

        // Ours only while it differs from the server's version; nothing of its own is in sync.
        ours = merged == theirs ? nil : (merged ?? Self.tombstone)
        self.base = nil
        failure = nil
        // The schema described the value before; a new one waits for registering or a save to validate it.
        if value != previous { schema = nil }
    }
}

extension Database.Row {
    /// Whether a schema stamp on the row holds: unstamped by `entry`, deleted, or a value that decodes as its type,
    /// whose every field the type reads, and whose own id is the row's key. A stamped row is read without these
    /// checks, so debug builds assert this wherever a row is written.
    func stampHolds(using entry: Database.Schema) -> Bool {
        guard schema == entry.id, let value else { return true }
        guard let checked: (value: any Codable, readsEveryKey: Bool) = try? JSONBDecoder().decode(entry.type, checking: value) else { return false }
        return checked.readsEveryKey && Self.matches(checked.value, id: id)
    }
}
