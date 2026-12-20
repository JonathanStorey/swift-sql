import Foundation
@testable import SQL
import Synchronization
import Testing
import Versioning

/// The writer: ``Database/Context/save()`` merges an app's drafts in one transaction, and every commit moves the
/// change counts of the tables it wrote.
@Suite struct SaveTests {
    /// The change count of `table`, zero before its first commit.
    func count(_ table: String, in database: Database) -> Int {
        database.changeCounts.withLock { (counts: inout [String: Int]) -> Int in counts[table] ?? 0 }
    }

    // MARK: Saving

    @Test func savesANewValueStampedWithItsSchema() throws {
        let database: Database = try Database()
        let note: Note = Note(id: "n1", title: "Title")
        let context: Database.Context = Database.Context(database)
        context.insert(note)
        try context.save()

        let stored: Database.Row = try #require(try database.fetch(id: try Database.Row.ID(id: note.id), in: "Note"))
        #expect(stored.ours == (try JSONBEncoder().encode(note)))
        #expect(stored.theirs == nil)
        #expect(stored.base == nil)
        #expect(stored.schema == (try Database.schema(for: Note.self).id))
        #expect(count("Note", in: database) == 1)
    }

    @Test func anEditFromAnOlderValueKeepsWhatChangedSince() throws {
        let database: Database = try Database()
        let original: Note = Note(id: "n1", title: "Title", body: "Body")
        let first: Database.Context = Database.Context(database)
        first.insert(original)
        try first.save()

        // Two contexts touch the note before either saves, so both drafts are made from the original.
        let titling: Database.Context = Database.Context(database)
        let bodying: Database.Context = Database.Context(database)
        var titled: Note = original
        titled.title = "New title"
        titling.insert(titled)
        var bodied: Note = original
        bodied.body = "New body"
        bodying.insert(bodied)
        try titling.save()
        // Made from the original, so only the body is this draft's change.
        try bodying.save()

        let stored: Database.Row = try #require(try database.fetch(id: try Database.Row.ID(id: original.id), in: "Note"))
        let value: Data = try #require(stored.value)
        #expect(try JSONBDecoder().decode(Note.self, from: value) == Note(id: "n1", title: "New title", body: "New body"))
    }

    @Test func aFailedDraftRollsTheWholeSaveBackAndIsStamped() throws {
        let database: Database = try Database()
        let original: Note = Note(id: "n1", title: "Title")
        let first: Database.Context = Database.Context(database)
        first.insert(original)
        try first.save()

        // A deletion made from the original, while another context edits it and saves first: a conflict the app
        // must settle.
        let deleting: Database.Context = Database.Context(database)
        deleting.delete(Note.self, id: "n1")
        let other: Note = Note(id: "n2", title: "Other")
        deleting.insert(other)
        let editing: Database.Context = Database.Context(database)
        var edited: Note = original
        edited.title = "Edited"
        editing.insert(edited)
        try editing.save()

        #expect(throws: Database.Failure.localMergeConflict) { try deleting.save() }
        #expect(try database.fetch(id: try Database.Row.ID(id: other.id), in: "Note") == nil)
        #expect(count("Note", in: database) == 2)
        // Every draft is kept, and the one that failed says why.
        let failed: Database.Row? = try deleting.drafts.fetch(id: .string("n1"), in: "Note")
        #expect(failed?.failure == .localMergeConflict)
        #expect(try deleting.drafts.fetch(id: .string("n2"), in: "Note") != nil)

        // Deleting again settles it as the app chooses: made from the edited value it now sees.
        #expect(try deleting.fetch(Note.self, id: "n1") == nil)
        deleting.delete(Note.self, id: "n1")
        try deleting.save()
        #expect(try database.fetch(id: .string("n1"), in: "Note") == nil)
        #expect(try database.fetch(id: .string("n2"), in: "Note") != nil)
    }

    @Test func savesSeveralTypesInOneTransaction() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        context.insert(Note(id: "n1", title: "Title"))
        context.insert(SQLTests.person)
        try context.save()
        #expect(try database.fetch(id: try Database.Row.ID(id: SQLTests.person.id), in: "Person") != nil)
        #expect(count("Note", in: database) == 1)
        #expect(count("Person", in: database) == 1)
    }

    @Test func anEmptySaveDoesNothing() throws {
        let database: Database = try Database()
        try Database.Context(database).save()
        #expect(database.changeCounts.withLock { (counts: inout [String: Int]) -> Bool in counts.isEmpty })
    }

    // MARK: Change counts

    @Test func aCountMovesOncePerCommitHoweverManyRowsItWrote() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        context.insert(Note(id: "n1", title: "One"))
        context.insert(Note(id: "n2", title: "Two"))
        try context.save()
        #expect(count("Note", in: database) == 1)
        context.insert(Note(id: "n3", title: "Three"))
        try context.save()
        #expect(count("Note", in: database) == 2)
    }

    @Test func eachTableCountsItsOwnCommits() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        context.insert(Note(id: "n1", title: "One"))
        try context.save()
        context.insert(SQLTests.person)
        try context.save()
        #expect(count("Note", in: database) == 1)
        #expect(count("Person", in: database) == 1)
    }

    @Test func aSaveThatChangesNothingMovesNoCount() throws {
        let database: Database = try Database()
        let note: Note = Note(id: "n1", title: "Title")
        let context: Database.Context = Database.Context(database)
        context.insert(note)
        try context.save()
        let before: Database.Row? = try database.fetch(id: try Database.Row.ID(id: note.id), in: "Note")
        context.insert(note)
        try context.save()
        #expect(try database.fetch(id: try Database.Row.ID(id: note.id), in: "Note") == before)
        #expect(count("Note", in: database) == 1)
    }

    @Test func aRollbackMovesNoCount() throws {
        struct Abort: Error {}
        let database: Database = try Database()
        #expect(throws: Abort.self) {
            try database.transaction { (connection: inout Database.Connection) -> Void in
                try connection.insert(try Database.Row(Note(id: "n1", title: "Title")), into: "Note")
                throw Abort()
            }
        }
        #expect(count("Note", in: database) == 0)
        // Nothing from the rolled-back transaction is carried into the next commit.
        let context: Database.Context = Database.Context(database)
        context.insert(token: Data([1]))
        try context.save()
        #expect(count("Note", in: database) == 0)
    }

    @Test func aTransactionThatOnlyReadsMovesNoCount() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        context.insert(Note(id: "n1", title: "Title"))
        try context.save()
        _ = try database.transaction { (connection: inout Database.Connection) throws -> Database.Row? in try connection.fetch(id: .string("n1"), in: "Note") }
        #expect(count("Note", in: database) == 1)
    }

    @Test func downloadsAndRemovalsMoveTheCountToo() throws {
        let database: Database = try Database()
        let context: Database.Context = Database.Context(database)
        try context.insert(json: #"{"id":"n1","title":"Title","body":"","likes":0}"#, id: .string("n1"), tag: Data([1]), type: "Note")
        try context.save()
        #expect(count("Note", in: database) == 1)
        try context.delete(id: .string("n1"), tag: Data([2]), type: "Note")
        try context.save()
        #expect(try database.fetch(id: .string("n1"), in: "Note") == nil)
        #expect(count("Note", in: database) == 2)
    }
}
