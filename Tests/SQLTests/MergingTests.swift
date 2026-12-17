import Foundation
@testable import SQL
import Testing
import Versioning

/// `Row.status` and `Row.merging(_:)`, on hand-built rows: no database is involved.
@Suite struct MergingTests {
    struct Note: Codable, Identifiable, Equatable {
        var id: Int
        var title: String
        var body: String
        var tags: Set<String>
    }

    let original: Note = Note(id: 1, title: "Title", body: "Body", tags: ["a"])
    let tag: Data = Data([1, 2, 3])

    /// The JSONB of `note`.
    func encoded(_ note: Note) throws -> Data { try JSONBEncoder().encode(note) }

    /// A row of note 1 holding `value`, stamped with `Note`'s schema.
    func row(_ value: Data?, base: Data? = nil, tag: Data? = nil) throws -> Database.Row {
        Database.Row(
            id: .number("1"), schema: try Database.schemas[type: Note.self].id, modified: Date(),
            value: value, base: base, tag: tag
        )
    }

    // MARK: Status

    @Test func statusFromTheRowAlone() throws {
        let a: Data = try encoded(original)
        var edited: Note = original
        edited.title = "Edited"
        let b: Data = try encoded(edited)
        // Created here and never uploaded, or a new draft.
        #expect(try row(a).status == .inserted)
        // In sync: a nil base means the server has the value.
        #expect(try row(a, tag: tag).status == .unmodified)
        #expect(try row(nil, tag: tag).status == .unmodified)
        // Edited or deleted since the server's version.
        #expect(try row(b, base: a, tag: tag).status == .updated)
        #expect(try row(nil, base: a, tag: tag).status == .deleted)
        // A draft, measured against its checkout.
        #expect(try row(b, base: a).status == .updated)
        #expect(try row(nil, base: a).status == .deleted)
        #expect(try row(a, base: a).status == .unmodified)
        // A tombstone with no history at all.
        #expect(try row(nil).status == .unmodified)
    }

    // MARK: Nothing to write

    @Test func anUnchangedDraftWritesNothing() throws {
        let a: Data = try encoded(original)
        var edited: Note = original
        edited.body = "Theirs"
        let draft: Database.Row = try row(a, base: a)
        #expect(try row(a).merging(draft) == nil)
        #expect(try row(try encoded(edited)).merging(draft) == nil)
        #expect(try row(nil).merging(draft) == nil)
    }

    @Test func bothDeletedWritesNothing() throws {
        let a: Data = try encoded(original)
        #expect(try row(nil).merging(try row(nil, base: a)) == nil)
    }

    @Test func equalEditsWriteNothing() throws {
        let a: Data = try encoded(original)
        var edited: Note = original
        edited.title = "Same"
        let b: Data = try encoded(edited)
        #expect(try row(b).merging(try row(b, base: a)) == nil)
        // Both created the same id with the same value.
        #expect(try row(a).merging(try row(a)) == nil)
    }

    // MARK: Fast-forward

    @Test func fastForwardWritesTheDraft() throws {
        let a: Data = try encoded(original)
        var edited: Note = original
        edited.title = "Ours"
        let draft: Database.Row = try row(try encoded(edited), base: a)
        let merged: Database.Row = try #require(try row(a).merging(draft))
        #expect(try merged.decode(Note.self) == edited)
        #expect(merged.schema == draft.schema)
        #expect(merged.modified == draft.modified)
        #expect(merged.failure == nil)
    }

    @Test func fastForwardDeleteWritesATombstone() throws {
        let a: Data = try encoded(original)
        let merged: Database.Row = try #require(try row(a, tag: tag).merging(try row(nil, base: a)))
        #expect(merged.isDeleted)
        // The server still has the value, so the deletion needs upload.
        #expect(merged.base == a)
        #expect(merged.tag == tag)
        #expect(merged.needsUpload)
    }

    @Test func aStoredTombstoneWithNoBaseFastForwards() throws {
        // The app checked out a deleted row, so its base is nil, and writes a value over it.
        let merged: Database.Row = try #require(try row(nil).merging(try row(try encoded(original))))
        #expect(try merged.decode(Note.self) == original)
    }

    // MARK: Delete against edit

    @Test func restoreAnEditedRowSomeoneDeleted() throws {
        let a: Data = try encoded(original)
        var edited: Note = original
        edited.title = "Ours"
        let merged: Database.Row = try #require(try row(nil).merging(try row(try encoded(edited), base: a)))
        #expect(try merged.decode(Note.self) == edited)
    }

    @Test func deletingARowSomeoneEditedConflicts() throws {
        let a: Data = try encoded(original)
        var edited: Note = original
        edited.title = "Theirs"
        let stored: Database.Row = try row(try encoded(edited))
        let draft: Database.Row = try row(nil, base: a)
        #expect(throws: Database.Failure.localMergeConflict) { try stored.merging(draft) }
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
        let merged: Database.Row = try #require(try row(try encoded(theirs)).merging(try row(try encoded(ours), base: a)))
        #expect(try merged.decode(Note.self) == Note(id: 1, title: "Ours", body: "Theirs", tags: ["a", "b", "c"]))
    }

    @Test func theDraftWinsAConflict() throws {
        let a: Data = try encoded(original)
        var ours: Note = original
        ours.title = "Ours"
        var theirs: Note = original
        theirs.title = "Theirs"
        theirs.body = "Theirs"
        let merged: Database.Row = try #require(try row(try encoded(theirs)).merging(try row(try encoded(ours), base: a)))
        #expect(try merged.decode(Note.self) == Note(id: 1, title: "Ours", body: "Theirs", tags: ["a"]))
    }

    @Test func bothInsertedMergeWithTheDraftWinning() throws {
        var ours: Note = original
        ours.title = "Ours"
        var theirs: Note = original
        theirs.title = "Theirs"
        let merged: Database.Row = try #require(try row(try encoded(theirs)).merging(try row(try encoded(ours))))
        #expect(try merged.decode(Note.self).title == "Ours")
    }

    // MARK: Sync state

    @Test func theServersVersionIsKeptAsTheBase() throws {
        let a: Data = try encoded(original)
        var edited: Note = original
        edited.title = "Ours"
        let b: Data = try encoded(edited)
        let draft: Database.Row = try row(b, base: a)
        // Never synced: no server version.
        #expect(try row(a).merging(draft)?.base == nil)
        // In sync: the stored value is the server's.
        #expect(try row(a, tag: tag).merging(draft)?.base == a)
        // Edited since syncing: the stored base stays the server's.
        let server: Data = try encoded(Note(id: 1, title: "Server", body: "Body", tags: ["a"]))
        #expect(try row(a, base: server, tag: tag).merging(draft)?.base == server)
        // Writing the server's own value leaves the row in sync.
        #expect(try row(a, base: b, tag: tag).merging(draft)?.base == nil)
    }
}
