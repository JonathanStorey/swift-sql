import Foundation
@testable import SQL
import Synchronization
import Testing
import Versioning

/// The writer: ``Database/save(_:)`` merges an app's drafts in one transaction, and every commit moves the change
/// counts of the tables it wrote.
@Suite struct SaveTests {
    /// A draft of `note` made from `checkout`, the value the app read, nil when it read nothing.
    func draft(_ note: Note, from checkout: Note? = nil) throws -> Database.Row {
        Database.Row(
            id: try Database.Row.ID(id: note.id), schema: nil, modified: Date(),
            ours: try JSONBEncoder().encode(note), theirs: try checkout.map { (note: Note) throws -> Data in try JSONBEncoder().encode(note) }
        )
    }

    /// The change count of `table`, zero before its first commit.
    func count(_ table: String, in database: Database) -> Int {
        database.changeCounts.withLock { (counts: inout [String: Int]) -> Int in counts[table] ?? 0 }
    }

    // MARK: Saving

    @Test func savesANewValueStampedWithItsSchema() throws {
        let database: Database = try Database()
        let note: Note = Note(id: "n1", title: "Title")
        try database.save([(type: Note.self, rows: [try draft(note)])])

        let stored: Database.Row = try #require(try database.fetch(id: try Database.Row.ID(id: note.id), in: "Note"))
        #expect(stored.ours == (try JSONBEncoder().encode(note)))
        #expect(stored.theirs == nil)
        #expect(stored.schema == (try Database.schema(for: Note.self).id))
        #expect(count("Note", in: database) == 1)
    }

    @Test func anEditFromAnOlderValueKeepsWhatChangedSince() throws {
        let database: Database = try Database()
        let original: Note = Note(id: "n1", title: "Title", body: "Body")
        try database.save([(type: Note.self, rows: [try draft(original)])])
        var titled: Note = original
        titled.title = "New title"
        try database.save([(type: Note.self, rows: [try draft(titled, from: original)])])

        // Made from the original, so only the body is this draft's change.
        var bodied: Note = original
        bodied.body = "New body"
        try database.save([(type: Note.self, rows: [try draft(bodied, from: original)])])

        let stored: Database.Row = try #require(try database.fetch(id: try Database.Row.ID(id: original.id), in: "Note"))
        let value: Data = try #require(stored.value)
        #expect(try JSONBDecoder().decode(Note.self, from: value) == Note(id: "n1", title: "New title", body: "New body"))
    }

    @Test func aFailedDraftRollsTheWholeSaveBack() throws {
        let database: Database = try Database()
        let original: Note = Note(id: "n1", title: "Title")
        try database.save([(type: Note.self, rows: [try draft(original)])])
        var edited: Note = original
        edited.title = "Edited"
        try database.save([(type: Note.self, rows: [try draft(edited, from: original)])])

        // A deletion made from the original, while the note was edited since: a conflict the app must settle.
        var deletion: Database.Row = try draft(original, from: original)
        deletion.ours = Database.Row.tombstone
        let other: Note = Note(id: "n2", title: "Other")
        #expect(throws: Database.Failure.localMergeConflict) {
            try database.save([(type: Note.self, rows: [try draft(other), deletion])])
        }
        #expect(try database.fetch(id: try Database.Row.ID(id: other.id), in: "Note") == nil)
        #expect(count("Note", in: database) == 2)
    }

    @Test func savesSeveralTypesInOneTransaction() throws {
        let database: Database = try Database()
        let person: Person = SQLTests.person
        try database.save([
            (type: Note.self, rows: [try draft(Note(id: "n1", title: "Title"))]),
            (type: Person.self, rows: [Database.Row(id: try Database.Row.ID(id: person.id), schema: nil, modified: Date(), ours: try JSONBEncoder().encode(person))]),
        ])
        #expect(try database.fetch(id: try Database.Row.ID(id: person.id), in: "Person") != nil)
        #expect(count("Note", in: database) == 1)
        #expect(count("Person", in: database) == 1)
    }

    @Test func anEmptySaveDoesNothing() throws {
        let database: Database = try Database()
        try database.save([])
        try database.save([(type: Note.self, rows: [])])
        #expect(database.changeCounts.withLock { (counts: inout [String: Int]) -> Bool in counts.isEmpty })
    }

    // MARK: Change counts

    @Test func aCountMovesOncePerCommitHoweverManyRowsItWrote() throws {
        let database: Database = try Database()
        try database.save([(type: Note.self, rows: [try draft(Note(id: "n1", title: "One")), try draft(Note(id: "n2", title: "Two"))])])
        #expect(count("Note", in: database) == 1)
        try database.save([(type: Note.self, rows: [try draft(Note(id: "n3", title: "Three"))])])
        #expect(count("Note", in: database) == 2)
    }

    @Test func eachTableCountsItsOwnCommits() throws {
        let database: Database = try Database()
        try database.save([(type: Note.self, rows: [try draft(Note(id: "n1", title: "One"))])])
        let person: Person = SQLTests.person
        try database.save([(type: Person.self, rows: [Database.Row(id: try Database.Row.ID(id: person.id), schema: nil, modified: Date(), ours: try JSONBEncoder().encode(person))])])
        #expect(count("Note", in: database) == 1)
        #expect(count("Person", in: database) == 1)
    }

    @Test func aSaveThatChangesNothingMovesNoCount() throws {
        let database: Database = try Database()
        let note: Note = Note(id: "n1", title: "Title")
        try database.save([(type: Note.self, rows: [try draft(note)])])
        let before: Database.Row? = try database.fetch(id: try Database.Row.ID(id: note.id), in: "Note")
        try database.save([(type: Note.self, rows: [try draft(note, from: note)])])
        #expect(try database.fetch(id: try Database.Row.ID(id: note.id), in: "Note") == before)
        #expect(count("Note", in: database) == 1)
    }

    @Test func aRollbackMovesNoCount() throws {
        struct Abort: Error {}
        let database: Database = try Database()
        #expect(throws: Abort.self) {
            try database.transaction { (connection: inout Database.Connection) -> Void in
                try connection.write(Note(id: "n1", title: "Title"))
                throw Abort()
            }
        }
        #expect(count("Note", in: database) == 0)
        // Nothing from the rolled-back transaction is carried into the next commit.
        try database.transaction { (connection: inout Database.Connection) -> Void in try connection.insert(token: Data([1])) }
        #expect(count("Note", in: database) == 0)
    }

    @Test func aTransactionThatOnlyReadsMovesNoCount() throws {
        let database: Database = try Database()
        try database.save([(type: Note.self, rows: [try draft(Note(id: "n1", title: "Title"))])])
        _ = try database.transaction { (connection: inout Database.Connection) throws -> Note? in try connection.read(Note.self, id: "n1") }
        #expect(count("Note", in: database) == 1)
    }

    @Test func downloadsAndRemovalsMoveTheCountToo() throws {
        let database: Database = try Database()
        try database.transaction { (connection: inout Database.Connection) -> Void in
            try connection.insert(json: #"{"id":"n1","title":"Title","body":"","likes":0}"#, id: .string("n1"), tag: Data([1]), type: "Note")
        }
        #expect(count("Note", in: database) == 1)
        try database.transaction { (connection: inout Database.Connection) -> Void in
            try connection.delete(id: .string("n1"), tag: Data([2]), type: "Note")
        }
        #expect(try database.fetch(id: .string("n1"), in: "Note") == nil)
        #expect(count("Note", in: database) == 2)
    }
}
