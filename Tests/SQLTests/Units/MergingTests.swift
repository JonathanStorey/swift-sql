import Foundation
@testable import SQL
import Testing
import Versioning

/// `Row.status` and `Row.merging(_:using:)`, on hand-built rows: no database is involved.
@Suite struct MergingTests {
    struct Note: Codable, Identifiable, Equatable {
        var id: Int
        var title: String
        var body: String
        var tags: Set<String>
    }

    let original: Note = Note(id: 1, title: "Title", body: "Body", tags: ["a"])
    let tag: Data = Data([1, 2, 3])

    /// The one decision both merges share: what each pair of sides' changes comes to. Pairs that cannot happen, an
    /// inserted side against one with an ancestor, are left out, as they trap.
    @Test func everyPairOfChangesHasOneOutcome() {
        typealias Status = Database.Row.Status
        let expected: [(ours: Status, theirs: Status, outcome: Database.Row.Outcome)] = [
            (.unmodified, .unmodified, .theirs), (.unmodified, .updated, .theirs), (.unmodified, .deleted, .theirs),
            (.deleted, .deleted, .theirs),
            (.updated, .unmodified, .ours), (.deleted, .unmodified, .ours), (.inserted, .unmodified, .ours),
            (.updated, .deleted, .editedOverDeletion),
            (.deleted, .updated, .deletedOverEdit),
            (.updated, .updated, .merge), (.inserted, .inserted, .merge),
        ]
        for (ours, theirs, outcome) in expected {
            #expect(Database.Row.Outcome(ours: ours, theirs: theirs) == outcome, "\(ours) over \(theirs)")
        }
    }

    /// A server merge that fails over a document with a key twice reports `invalidData`, found by this scan of what
    /// the merge read: SQLite's JSONB keeps both keys, at any depth, and so does the representation read from it.
    @Test func aKeyTwiceIsFoundAtAnyDepth() throws {
        let sqlite: SQLite = SQLite()
        let decoder: JSONBDecoder = JSONBDecoder()
        func read(_ json: String) throws -> JSONRepresentation { try decoder.decode(JSONRepresentation.self, from: sqlite.jsonb(json)) }
        #expect(try read(#"{"a":1,"a":2}"#).repeatsAKey)
        #expect(try read(#"{"a":{"b":[{"c":1,"c":1}]}}"#).repeatsAKey)
        #expect(try !read(#"{"a":{"b":[{"c":1},{"c":1}]}}"#).repeatsAKey)
    }

    /// The JSONB of `note`.
    func encoded(_ note: Note) throws -> Data { try JSONBEncoder().encode(note) }

    /// What `ours` holds for a deletion made here.
    let deleted: Data = Database.Row.tombstone

    /// A row of note 1, stamped with `Note`'s schema. A draft has `ours`, the app's edit, and `theirs`, the version it
    /// checked out; a stored row has `theirs` and `tag` for the server's version, and `ours` for a change made here.
    func row(ours: Data? = nil, theirs: Data? = nil, tag: Data? = nil) throws -> Database.Row {
        Database.Row(
            id: .number("1"), schema: try Database.schema(for: Note.self).id, modified: Date(),
            ours: ours, theirs: theirs, tag: tag
        )
    }

    // MARK: Status

    @Test func statusFromTheRowAlone() throws {
        let a: Data = try encoded(original)
        var edited: Note = original
        edited.title = "Edited"
        let b: Data = try encoded(edited)
        // Created here and never uploaded, or a new draft.
        #expect(try row(ours: a).status == .inserted)
        // In sync: no change of its own, whatever the server has.
        #expect(try row(theirs: a, tag: tag).status == .unmodified)
        #expect(try row(tag: tag).status == .unmodified)
        // Edited or deleted since the server's version.
        #expect(try row(ours: b, theirs: a, tag: tag).status == .updated)
        #expect(try row(ours: deleted, theirs: a, tag: tag).status == .deleted)
        // A draft, measured against its checkout.
        #expect(try row(ours: b, theirs: a).status == .updated)
        #expect(try row(ours: deleted, theirs: a).status == .deleted)
        #expect(try row(ours: a, theirs: a).status == .unmodified)
        // A deletion with no history at all.
        #expect(try row(ours: deleted).status == .unmodified)
        // An edit made before the server moved is measured against the version it was made from.
        var stored: Database.Row = try row(ours: b, theirs: try encoded(Note(id: 1, title: "Server", body: "Body", tags: ["a"])), tag: tag)
        stored.base = a
        #expect(stored.status == .updated)
    }

    @Test func valueIsOursOrTheirs() throws {
        let a: Data = try encoded(original)
        let b: Data = try encoded(Note(id: 1, title: "Edited", body: "Body", tags: ["a"]))
        #expect(try row(theirs: a, tag: tag).value == a)
        #expect(try row(ours: b, theirs: a, tag: tag).value == b)
        #expect(try row(ours: deleted, theirs: a, tag: tag).value == nil)
        #expect(try row(ours: deleted, theirs: a, tag: tag).isDeleted)
        #expect(try row(tag: tag).isDeleted)
        #expect(try !row(theirs: a, tag: tag).needsUpload)
        #expect(try row(ours: b, theirs: a, tag: tag).needsUpload)
    }

    // MARK: Nothing to write

    @Test func anUnchangedDraftWritesNothing() throws {
        let a: Data = try encoded(original)
        var edited: Note = original
        edited.body = "Theirs"
        let draft: Database.Row = try row(ours: a, theirs: a)
        #expect(try row(ours: a).merging(draft, using: try Database.schema(for: Note.self)) == nil)
        #expect(try row(ours: try encoded(edited)).merging(draft, using: try Database.schema(for: Note.self)) == nil)
        #expect(try row(ours: deleted).merging(draft, using: try Database.schema(for: Note.self)) == nil)
    }

    @Test func bothDeletedWritesNothing() throws {
        let a: Data = try encoded(original)
        #expect(try row(ours: deleted).merging(try row(ours: deleted, theirs: a), using: try Database.schema(for: Note.self)) == nil)
    }

    @Test func equalEditsWriteNothing() throws {
        let a: Data = try encoded(original)
        var edited: Note = original
        edited.title = "Same"
        let b: Data = try encoded(edited)
        #expect(try row(ours: b).merging(try row(ours: b, theirs: a), using: try Database.schema(for: Note.self)) == nil)
        // Both created the same id with the same value.
        #expect(try row(ours: a).merging(try row(ours: a), using: try Database.schema(for: Note.self)) == nil)
    }

    // MARK: Fast-forward

    @Test func fastForwardWritesTheDraft() throws {
        let a: Data = try encoded(original)
        var edited: Note = original
        edited.title = "Ours"
        let draft: Database.Row = try row(ours: try encoded(edited), theirs: a)
        let merged: Database.Row = try #require(try row(ours: a).merging(draft, using: try Database.schema(for: Note.self)))
        #expect(try merged.decode(Note.self) == edited)
        #expect(merged.schema == draft.schema)
        #expect(merged.modified == draft.modified)
        #expect(merged.failure == nil)
    }

    @Test func fastForwardDeleteWritesATombstone() throws {
        let a: Data = try encoded(original)
        let merged: Database.Row = try #require(try row(theirs: a, tag: tag).merging(try row(ours: deleted, theirs: a), using: try Database.schema(for: Note.self)))
        #expect(merged.isDeleted)
        #expect(merged.ours == deleted)
        // The server still has the value, so the deletion needs upload.
        #expect(merged.theirs == a)
        #expect(merged.tag == tag)
        #expect(merged.needsUpload)
    }

    @Test func aStoredTombstoneFastForwards() throws {
        // The app checked out a deleted row, so it checked out nothing, and writes a value over it.
        let merged: Database.Row = try #require(try row(ours: deleted).merging(try row(ours: try encoded(original)), using: try Database.schema(for: Note.self)))
        #expect(try merged.decode(Note.self) == original)
    }

    // MARK: Delete against edit

    @Test func restoreAnEditedRowSomeoneDeleted() throws {
        let a: Data = try encoded(original)
        var edited: Note = original
        edited.title = "Ours"
        let merged: Database.Row = try #require(try row(ours: deleted).merging(try row(ours: try encoded(edited), theirs: a), using: try Database.schema(for: Note.self)))
        #expect(try merged.decode(Note.self) == edited)
    }

    @Test func deletingARowSomeoneEditedConflicts() throws {
        let a: Data = try encoded(original)
        var edited: Note = original
        edited.title = "Theirs"
        let stored: Database.Row = try row(ours: try encoded(edited))
        let draft: Database.Row = try row(ours: deleted, theirs: a)
        #expect(throws: Database.Failure.localMergeConflict) { try stored.merging(draft, using: try Database.schema(for: Note.self)) }
    }

    // MARK: Merge

    @Test func threeWayMergeKeepsBothSidesChanges() throws {
        let a: Data = try encoded(original)
        var ours: Note = original
        ours.title = "Ours"
        ours.tags.insert("b")
        var theirs: Note = original
        theirs.body = "Theirs"
        theirs.tags.insert("c")
        let merged: Database.Row = try #require(try row(ours: try encoded(theirs)).merging(try row(ours: try encoded(ours), theirs: a), using: try Database.schema(for: Note.self)))
        #expect(try merged.decode(Note.self) == Note(id: 1, title: "Ours", body: "Theirs", tags: ["a", "b", "c"]))
    }

    @Test func theDraftWinsAConflict() throws {
        let a: Data = try encoded(original)
        var ours: Note = original
        ours.title = "Ours"
        var theirs: Note = original
        theirs.title = "Theirs"
        theirs.body = "Theirs"
        let merged: Database.Row = try #require(try row(ours: try encoded(theirs)).merging(try row(ours: try encoded(ours), theirs: a), using: try Database.schema(for: Note.self)))
        #expect(try merged.decode(Note.self) == Note(id: 1, title: "Ours", body: "Theirs", tags: ["a"]))
    }

    @Test func bothInsertedMergeWithTheDraftWinning() throws {
        var ours: Note = original
        ours.title = "Ours"
        var theirs: Note = original
        theirs.title = "Theirs"
        let merged: Database.Row = try #require(try row(ours: try encoded(theirs)).merging(try row(ours: try encoded(ours)), using: try Database.schema(for: Note.self)))
        #expect(try merged.decode(Note.self).title == "Ours")
    }

    // MARK: Sync state

    @Test func theServersVersionIsKept() throws {
        let a: Data = try encoded(original)
        var edited: Note = original
        edited.title = "Ours"
        let b: Data = try encoded(edited)
        let draft: Database.Row = try row(ours: b, theirs: a)
        // Never synced: no server version.
        let new: Database.Row? = try row(ours: a).merging(draft, using: try Database.schema(for: Note.self))
        #expect(new?.ours == b && new?.theirs == nil && new?.tag == nil)
        // In sync: the server's version stays, and the edit waits to upload over it.
        let synced: Database.Row? = try row(theirs: a, tag: tag).merging(draft, using: try Database.schema(for: Note.self))
        #expect(synced?.ours == b && synced?.theirs == a && synced?.tag == tag)
        // Edited since syncing: still the server's version underneath.
        let server: Data = try encoded(Note(id: 1, title: "Server", body: "Body", tags: ["a"]))
        let edit: Database.Row? = try row(ours: a, theirs: server, tag: tag).merging(draft, using: try Database.schema(for: Note.self))
        #expect(edit?.ours == b && edit?.theirs == server)
        // Writing the server's own value leaves the row in sync: no change of its own.
        let undone: Database.Row? = try row(ours: a, theirs: b, tag: tag).merging(draft, using: try Database.schema(for: Note.self))
        #expect(undone?.ours == nil && undone?.theirs == b && undone?.needsUpload == false)
    }

    // MARK: Another version of the app

    /// `Note` as a newer version of the app has it, with a property this version does not know.
    struct NewerNote: Codable {
        var id: Int
        var title: String
        var body: String
        var tags: Set<String>
        var color: String
    }

    /// `Note` as a version of the app has it whose `body` is a number.
    struct NumberedNote: Codable {
        var id: Int
        var title: String
        var body: Int
        var tags: Set<String>
    }

    /// A row of note 1 holding `value` as `ours`, stamped with the schema of `type`, as another version wrote it.
    func row<T: Codable & SendableMetatype>(_ value: Data, of type: T.Type) throws -> Database.Row {
        Database.Row(id: .number("1"), schema: try Database.schema(for: type).id, modified: Date(), ours: value)
    }

    @Test func aPropertyTheAppDoesNotKnowIsCarriedForward() throws {
        let newer: NewerNote = NewerNote(id: 1, title: "Title", body: "Body", tags: ["a"], color: "red")
        let a: Data = try JSONBEncoder().encode(newer)
        // The app decoded the newer row as its own Note, which drops the color, then edited the title.
        var edited: Note = original
        edited.title = "Edited"
        let stored: Database.Row = try row(a, of: NewerNote.self)
        var draft = try row(ours: try encoded(edited))
        draft.base = a
        draft.schema = try Database.schema(for: NewerNote.self).id
        let merged: Database.Row = try #require(try stored.merging(draft, using: try Database.schema(for: Note.self)))
        let saved: NewerNote = try JSONBDecoder().decode(NewerNote.self, from: try #require(merged.value))
        #expect(saved.title == "Edited")
        #expect(saved.color == "red")
        // This app cannot verify the newer schema against the edited bytes.
        #expect(merged.schema == nil)
    }

    @Test func theirChangeToAPropertyTheAppDoesNotKnowWins() throws {
        let checkedOut: NewerNote = NewerNote(id: 1, title: "Title", body: "Body", tags: ["a"], color: "red")
        var theirs: NewerNote = checkedOut
        theirs.color = "blue"
        let a: Data = try JSONBEncoder().encode(checkedOut)
        var edited: Note = original
        edited.title = "Edited"
        let stored: Database.Row = try row(try JSONBEncoder().encode(theirs), of: NewerNote.self)
        var draft = try row(ours: try encoded(edited))
        draft.base = a
        draft.schema = try Database.schema(for: NewerNote.self).id
        let merged: Database.Row = try #require(try stored.merging(draft, using: try Database.schema(for: Note.self)))
        let saved: NewerNote = try JSONBDecoder().decode(NewerNote.self, from: try #require(merged.value))
        #expect(saved.title == "Edited")
        #expect(saved.color == "blue")
    }

    @Test func aMergeTheAppCannotReadIsRefused() throws {
        let a: Data = try encoded(original)
        // Another version changed the body to a number; the app only edited the title, so the merge takes the number.
        let theirs: NumberedNote = NumberedNote(id: 1, title: "Title", body: 5, tags: ["a"])
        let stored: Database.Row = try row(try JSONBEncoder().encode(theirs), of: NumberedNote.self)
        var edited: Note = original
        edited.title = "Edited"
        let draft: Database.Row = try row(ours: try encoded(edited), theirs: a)
        #expect(throws: Database.Failure.schemaMismatch) { try stored.merging(draft, using: try Database.schema(for: Note.self)) }
    }

    @Test func theAppsOwnRowsAreNotCompleted() throws {
        // Same schema on both sides: nothing to carry, and the fast-forward writes the draft's own bytes.
        let a: Data = try encoded(original)
        var edited: Note = original
        edited.title = "Edited"
        let draft: Database.Row = try row(ours: try encoded(edited), theirs: a)
        let merged: Database.Row = try #require(try row(ours: a).merging(draft, using: try Database.schema(for: Note.self)))
        #expect(merged.value == draft.value)
        #expect(merged.schema == draft.schema)
    }
}
