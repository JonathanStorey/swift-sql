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
    private static func merge(_ ours: Data, _ theirs: Data, from base: Data?, using strategy: DefaultMerge<JSONRepresentation>) throws -> Data {
        let decoder: JSONBDecoder = JSONBDecoder()
        let mine: JSONRepresentation = try decoder.decode(JSONRepresentation.self, from: ours)
        let yours: JSONRepresentation = try decoder.decode(JSONRepresentation.self, from: theirs)
        let merged: JSONRepresentation = if let base {
            try strategy.merge(base: try decoder.decode(JSONRepresentation.self, from: base), ours: mine, theirs: yours)
        } else {
            try strategy.merge(ours: mine, theirs: yours)
        }
        return try JSONBEncoder().encode(merged)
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

    /// Compare a local edit with its own checkout. A pair of independently edited rows
    /// must still reach the merge strategy even when their encoded values are equal.
    private static func unchanged(_ edited: Data, from ancestor: Data, using entry: Database.Schema) throws -> Bool {
        let decoder = JSONBDecoder()
        if try decoder.hasChangedScalar(ancestor, edited) { return false }
        // Round-trip through the model to account for omitted nils and the server's
        // spelling of numbers. An unreadable ancestor can still be replaced by the app.
        guard let model = try? decoder.decode(entry.type, from: ancestor) else { return false }
        let projected = try JSONBEncoder().encode(model)
        if projected == edited { return true }
        // Dynamic keyed containers can encode in different orders. Key permutations
        // preserve JSONB length, and JSONRepresentation compares objects unordered.
        guard projected.count == edited.count else { return false }
        return try decoder.decode(JSONRepresentation.self, from: projected)
            == decoder.decode(JSONRepresentation.self, from: edited)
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
    /// A completed or merged value must decode as the app's type. Only stamp it when that
    /// type reads every key, including fields introduced by a peer after checkout.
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
        // A local save must not clear quarantine or copy fields from a foreign row.
        if failure == .schemaMismatch, let theirs, mismatches(theirs, using: entry) {
            throw Database.Failure.schemaMismatch
        }
        let ancestor: Data? = draft.base ?? draft.theirs
        let decoder: JSONBDecoder = JSONBDecoder()

        if let ancestor, let edited = draft.value, ancestor != edited,
           try Self.unchanged(edited, from: ancestor, using: entry) {
            // An explicit resave can still resolve a failed server merge.
            guard failure != nil, base != nil else { return nil }
        }

        // Complete from the checkout, never from a peer's newer version. The three-way
        // merge can then distinguish an untouched field from a peer edit or deletion.
        var draft = draft
        var carried = false
        if draft.schema != entry.id, let ancestor, let edited = draft.value, ancestor != edited,
           let completed = try decoder.complete(edited, from: ancestor, using: entry) {
            draft.ours = completed
            carried = true
        }

        // What this row did since the app checked it out: the same four answers as `status`, against that version.
        let theirChange: Status = Status(ancestor: ancestor, value: self.value)
        // The value to write, and whether it is anything but the draft exactly as the app encoded it.
        let value: Data?
        var merged = false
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
            value = try Self.merge(ours, stored, from: ancestor, using: entry.merge)
            if value == stored { return nil }
            merged = true
        }

        // The decode check. A value the app encoded is valid by construction; a merged or completed one must still
        // decode as the app's type, or the app would write data it cannot read back.
        // Whether the app's type describes the value whole. The draft's key was made from the app's value's own id, so
        // a value written as the app encoded it needs neither check.
        var describes: Bool = true
        if merged || carried, let value {
            do {
                if merged {
                    // The peer may have added or removed unmodeled fields.
                    let checked = try decoder.decode(entry.type, checking: value)
                    guard Self.matches(checked.value, id: id) else { throw Database.Failure.schemaMismatch }
                    describes = checked.readsEveryKey
                } else {
                    // A completed draft still contains the fields we just copied.
                    // Check readability without counting every key again.
                    let carriedValue = try decoder.decode(entry.type, from: value)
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
    /// A committed row can be read directly only when its schema and merge state are current.
    // Registration also accepts Codable types without an identifiable key.
    // Use the model's actual ID so computed properties and CodingKeys work.
    static func matches(_ model: Any, id: ID) -> Bool {
        guard let record = model as? any Identifiable else { return true }
        guard let key = record.id as? any Encodable else { return false }
        return (try? ID(id: key)) == id
    }

    private func mismatches(_ bytes: Data, using entry: Database.Schema) -> Bool {
        guard let model = try? JSONBDecoder().decode(entry.type, from: bytes) else { return false }
        return !Self.matches(model, id: id)
    }

    private func needsResolution(using entry: Database.Schema) -> Bool {
        schema != entry.id || needsMerge || failure != nil
    }

    /// Reads a committed row without changing it. Drafts have a different meaning for `base`
    /// and are decoded directly by the context.
    func read<T: Codable & SendableMetatype>(_ type: T.Type, using entry: Database.Schema) -> T? {
        guard needsResolution(using: entry) else { return try? decode(type) }
        return resolve(as: type, using: entry).value
    }

    /// Resolve a copy for a read, checkout or writer. Validation supplies the requested value too.
    /// Only the connection persists changes. A conflict preserves the local document and ancestor.
    private func resolve<T: Codable & SendableMetatype>(
        as type: T.Type, using entry: Database.Schema
    ) -> (row: Self, value: T?) {
        var row = self
        if needsMerge {
            // A merge can retain our ID while importing fields from another record.
            if [theirs, base].contains(where: { bytes in
                guard let bytes, bytes != Self.tombstone else { return false }
                return mismatches(bytes, using: entry)
            }) {
                row.failure = .schemaMismatch
                return (row, try? decode(type))
            }
            do throws(Database.Failure) { try row.merge(using: entry.merge) }
            catch { row.failure = error }
        }
        guard let bytes = row.value else { return (row, nil) }
        do {
            let decoded: T
            var describes: Bool = row.schema == entry.id
            if describes {
                decoded = try JSONBDecoder().decode(type, from: bytes)
            } else {
                // An unknown field requires preserving the original document on the next edit.
                let checked = try JSONBDecoder().decode(type, checking: bytes)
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
                return (row, try? decode(type))
            }
            row.schema = nil
            row.failure = .schemaMismatch
            return (row, nil)
        }
    }

    /// Skip decoding when a writer or checkout only needs the already settled bytes.
    func resolved(using entry: Database.Schema) -> Self {
        guard needsResolution(using: entry) else { return self }
        return resolve(as: entry.type, using: entry).row
    }

    /// Settles a merge the server left waiting, ``needsMerge``: merges `ours` with `theirs` from `base` by `strategy`,
    /// this device winning each conflict, so the row is ready to upload.
    ///
    ///     try merge(using: entry.merge)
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
    private mutating func merge(using strategy: DefaultMerge<JSONRepresentation>) throws(Database.Failure) {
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
            let encoded: Data
            do {
                encoded = try Self.merge(ours, theirs, from: ancestor, using: strategy)
            } catch {
                // Broken data is not a conflict: no choice between the sides settles an object with a key twice.
                // Looked for only once the merge failed, so a merge that succeeds pays nothing.
                let decoder: JSONBDecoder = JSONBDecoder()
                let broken: Bool = [ours, theirs, ancestor].contains { (bytes: Data?) -> Bool in
                    guard let bytes, let value = try? decoder.decode(JSONRepresentation.self, from: bytes) else { return false }
                    return value.repeatsAKey
                }
                throw broken ? .invalidData : .serverMergeConflict
            }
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

extension JSONRepresentation {
    /// Whether any object in the value, at any depth, holds a key twice, as SQLite's JSONB can keep one.
    var repeatsAKey: Bool {
        switch self {
        case .object(let pairs):
            var keys: Set<String> = []
            for pair in pairs {
                guard keys.insert(pair.key).inserted, !pair.value.repeatsAKey else { return true }
            }
            return false
        case .array(let items):
            return items.contains { (item: JSONRepresentation) -> Bool in item.repeatsAKey }
        default:
            return false
        }
    }
}

extension Database.Row {
    /// Whether a schema stamp on the row holds: unstamped by `entry`, deleted, or a value that decodes as its type,
    /// whose every field the type reads, and whose own id is the row's key. A stamped row is read without these
    /// checks, so debug builds assert this wherever a row is written.
    func stampHolds(using entry: Database.Schema) -> Bool {
        guard schema == entry.id, let value else { return true }
        guard let checked = try? JSONBDecoder().decode(entry.type, checking: value) else { return false }
        return checked.readsEveryKey && Self.matches(checked.value, id: id)
    }
}
