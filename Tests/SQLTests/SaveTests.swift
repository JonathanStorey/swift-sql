import Foundation
@testable import SQL
import Synchronization
import Testing
import Versioning

/// `Context.save()` and `Database.save(drafts:)`. Each test holds its database: a context keeps it unowned.
@Suite struct SaveTests {
    struct Note: Codable, Identifiable, Equatable {
        var id: Int
        var title: String
        var body: String
    }

    let original: Note = Note(id: 1, title: "Title", body: "Body")
    let table: String = Database.tableName(for: Note.self)

    /// The stored note with `id`, or nil when there is none or it is deleted.
    func stored(_ id: Int, in database: Database) throws -> Note? {
        try database.fetch(id: JSONRepresentation(id), in: table)?.value.map { (value: Data) -> Note in
            try JSONBDecoder().decode(Note.self, from: value)
        }
    }

    /// Every draft left in `context`.
    func drafts(of context: Database.Context) throws -> [Database.Row] {
        try context.drafts.connection.withLock { (connection: inout Database.Connection) throws -> [Database.Row] in
            try connection.fetch(in: table)
        }
    }

    // MARK: Writing

    @Test func savingNothingDoesNothing() throws {
        let database: Database = try Database()
        try database.mainContext.save()
        #expect(try database.fetch(id: JSONRepresentation(1), in: table) == nil)
    }

    @Test func saveWritesNewModelsAndClearsTheDrafts() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        context.insert(original)
        context.insert(Note(id: 2, title: "Second", body: ""))
        try context.save()
        #expect(try stored(1, in: database) == original)
        #expect(try stored(2, in: database)?.title == "Second")
        #expect(try drafts(of: context).isEmpty)
        // The stored row is stamped with the type's schema and has never synced.
        let row: Database.Row = try #require(try database.fetch(id: JSONRepresentation(1), in: table))
        #expect(row.schema == (try Database.schemas[type: Note.self].id))
        #expect(row.status == .inserted)
    }

    @Test func saveFastForwardsAnEdit() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        context.insert(original)
        try context.save()
        var edited: Note = original
        edited.title = "Edited"
        context.insert(edited)
        try context.save()
        #expect(try stored(1, in: database) == edited)
    }

    @Test func saveWritesATombstoneForASyncedModel() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        // In sync with the server.
        var synced: Database.Row = try Database.Row(original)
        synced.tag = Data([1])
        try database.insert(synced, into: table)
        context.delete(Note.self, id: 1)
        try context.save()
        let row: Database.Row = try #require(try database.fetch(id: JSONRepresentation(1), in: table))
        #expect(row.isDeleted)
        #expect(row.tag == Data([1]))
        #expect(row.base == synced.value)
        #expect(try drafts(of: context).isEmpty)
    }

    @Test func saveRemovesAModelThatNeverSynced() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        context.insert(original)
        try context.save()
        context.delete(Note.self, id: 1)
        try context.save()
        #expect(try database.fetch(id: JSONRepresentation(1), in: table) == nil)
        #expect(try drafts(of: context).isEmpty)
    }

    @Test func saveWritesNothingForAModelInsertedAndDeletedBeforeSaving() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        context.insert(original)
        context.delete(Note.self, id: 1)
        try context.save()
        #expect(try database.fetch(id: JSONRepresentation(1), in: table) == nil)
        #expect(try drafts(of: context).isEmpty)
    }

    // MARK: Merging

    @Test func saveMergesEditsFromTwoContexts() throws {
        let database: Database = try Database()
        let main: Database.Context = database.mainContext
        let other: Database.Context = try Database.Context(database)
        main.insert(original)
        try main.save()

        // Both check out the original, then each edits a different property.
        var ours: Note = original
        ours.title = "Ours"
        main.insert(ours)
        var theirs: Note = original
        theirs.body = "Theirs"
        other.insert(theirs)
        try other.save()

        try main.save()
        #expect(try stored(1, in: database) == Note(id: 1, title: "Ours", body: "Theirs"))
    }

    @Test func theLaterSaveWinsAConflictingProperty() throws {
        let database: Database = try Database()
        let main: Database.Context = database.mainContext
        let other: Database.Context = try Database.Context(database)
        main.insert(original)
        try main.save()

        var ours: Note = original
        ours.title = "Ours"
        main.insert(ours)
        var theirs: Note = original
        theirs.title = "Theirs"
        other.insert(theirs)
        try other.save()

        try main.save()
        #expect(try stored(1, in: database)?.title == "Ours")
    }

    // MARK: Failing

    @Test func deletingAModelEditedSinceFailsAndSavesNothing() throws {
        let database: Database = try Database()
        let main: Database.Context = database.mainContext
        let other: Database.Context = try Database.Context(database)
        main.insert(original)
        try main.save()

        main.delete(Note.self, id: 1)
        main.insert(Note(id: 2, title: "New", body: ""))
        var edited: Note = original
        edited.title = "Edited"
        other.insert(edited)
        try other.save()

        #expect(throws: Database.Failure.localMergeConflict) { try main.save() }
        // All or nothing: the edit stands, and the new note was not saved either.
        #expect(try stored(1, in: database) == edited)
        #expect(try stored(2, in: database) == nil)
        // Every draft stays, and the failing one is stamped.
        let left: [Database.Row] = try drafts(of: main)
        #expect(left.count == 2)
        #expect(left.first { $0.id == .number("1") }?.failure == .localMergeConflict)
        #expect(left.first { $0.id == .number("2") }?.failure == nil)
    }

    @Test func insertingAgainResolvesAFailure() throws {
        let database: Database = try Database()
        let main: Database.Context = database.mainContext
        let other: Database.Context = try Database.Context(database)
        main.insert(original)
        try main.save()

        main.delete(Note.self, id: 1)
        var edited: Note = original
        edited.title = "Edited"
        other.insert(edited)
        try other.save()
        #expect(throws: Database.Failure.localMergeConflict) { try main.save() }

        // The app resolves by keeping the model after all: its base becomes the edited version, so saving succeeds.
        var kept: Note = edited
        kept.body = "Kept"
        main.insert(kept)
        try main.save()
        #expect(try stored(1, in: database) == kept)
        #expect(try drafts(of: main).isEmpty)
    }

    // MARK: Gaps

    /// `Note` as a newer version of the app has it, with a field this one does not know.
    struct NewerNote: Codable, Identifiable {
        var id: Int
        var title: String
        var body: String
        var color: String
    }

    @Test func saveKeepsFieldsTheAppDoesNotKnow() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        // Downloaded from a server written by a newer version of the app.
        var downloaded: Database.Row = try Database.Row(NewerNote(id: 1, title: "Title", body: "Body", color: "red"))
        downloaded.tag = Data([1])
        try database.insert(downloaded, into: table)
        var edited: Note = original
        edited.title = "Edited"
        context.insert(edited)
        try context.save()
        let row: Database.Row = try #require(try database.fetch(id: JSONRepresentation(1), in: table))
        let saved: NewerNote = try row.decode(NewerNote.self)
        #expect(saved.title == "Edited")
        #expect(saved.color == "red")
        #expect(row.tag == Data([1]))
        #expect(row.base == downloaded.value)
    }

    @Test func anEditOfAModelRemovedSinceIsSavedAsNew() throws {
        let database: Database = try Database()
        let main: Database.Context = database.mainContext
        let other: Database.Context = try Database.Context(database)
        main.insert(original)
        try main.save()
        // Checked out by the other context, then removed: it never synced.
        var edited: Note = original
        edited.title = "Edited"
        other.insert(edited)
        main.delete(Note.self, id: 1)
        try main.save()
        #expect(try database.fetch(id: JSONRepresentation(1), in: table) == nil)

        try other.save()
        let row: Database.Row = try #require(try database.fetch(id: JSONRepresentation(1), in: table))
        #expect(try row.decode(Note.self) == edited)
        // New to the server: no stale base from the checkout.
        #expect(row.base == nil && row.tag == nil)
    }

    @Test func aDeleteOfAModelRemovedSinceWritesNothing() throws {
        let database: Database = try Database()
        let main: Database.Context = database.mainContext
        let other: Database.Context = try Database.Context(database)
        main.insert(original)
        try main.save()
        other.delete(Note.self, id: 1)
        main.delete(Note.self, id: 1)
        try main.save()
        try other.save()
        #expect(try database.fetch(id: JSONRepresentation(1), in: table) == nil)
        #expect(try drafts(of: other).isEmpty)
    }
}
