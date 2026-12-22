import Foundation
import Observation
@testable import SQL
import Synchronization
import Testing
import Versioning

/// What a read through a context tells its reader about, through Observation, on every platform: each test reads in
/// `withObservationTracking`, as a view's body does, and checks whether a change tells it.
@Suite struct ObservationTests {
    struct Tag: Codable, Identifiable, Sendable {
        var id: String
        var name: String
    }

    typealias Shelf = ReferencesTests.Shelf
    typealias Book = ReferencesTests.Book

    /// Whether `change` tells whoever read through `read`.
    private func tells(_ read: () -> Void, when change: () throws -> Void) rethrows -> Bool {
        let told: Mutex<Bool> = Mutex(false)
        withObservationTracking(read) { told.withLock { (told: inout Bool) -> Void in told = true } }
        try change()
        return told.withLock { (told: inout Bool) -> Bool in told }
    }

    /// A context over a database holding two saved notes.
    private func context() throws -> Database.Context {
        let context: Database.Context = Database.Context(try Database())
        context.insert(Note(id: "n1", title: "Apples"))
        context.insert(Note(id: "n2", title: "Pears"))
        try context.save()
        return context
    }

    /// A list sorted by title hears of a value added or removed and of a title edited, but not of a body edited or of
    /// another table's change.
    @Test func aListHearsOfWhatChangesItAlone() throws {
        let context: Database.Context = try context()
        let list: () -> Void = { _ = try? context.fetch(Note.self, sortedBy: [SortDescriptor(\.title)]) }
        #expect(tells(list) { context.insert(Note(id: "n3", title: "Plums")) })
        #expect(tells(list) { context.insert(Note(id: "n1", title: "Quinces")) })
        #expect(!tells(list) { context.insert(Note(id: "n2", title: "Pears", body: "Ripe")) })
        #expect(!tells(list) { context.insert(Tag(id: "t1", name: "Fruit")) })
        #expect(tells(list) { context.delete(Note.self, id: "n2") })
    }

    /// A predicate's keys count as a sort's do, and a list with no predicate or sort hears only of values added or
    /// removed.
    @Test func aListHearsOfTheKeysItsPredicateReads() throws {
        let context: Database.Context = try context()
        let filtered: () -> Void = { _ = try? context.fetch(Note.self, where: #Predicate<Note> { $0.body == "" }) }
        #expect(tells(filtered) { context.insert(Note(id: "n1", title: "Apples", body: "Red")) })
        let other: Database.Context = try self.context()
        let all: () -> Void = { _ = try? other.fetch(Note.self) }
        #expect(!tells(all) { other.insert(Note(id: "n1", title: "Figs")) })
        #expect(tells(all) { other.insert(Note(id: "n4", title: "Dates")) })
    }

    /// A count hears what a list with the same predicate hears.
    @Test func aCountHearsOfValuesAddedOrRemoved() throws {
        let context: Database.Context = try context()
        let count: () -> Void = { _ = try? context.fetchCount(Note.self) }
        #expect(tells(count) { context.insert(Note(id: "n3", title: "Plums")) })
        #expect(tells(count) { context.delete(Note.self, id: "n1") })
    }

    /// A value read by id hears of its own drafts, including its insert when it did not exist yet, and not of another
    /// value's edit.
    @Test func aValueHearsOfItsOwnDrafts() throws {
        let context: Database.Context = try context()
        let first: () -> Void = { _ = try? context.fetch(Note.self, id: "n1") }
        #expect(tells(first) { context.insert(Note(id: "n1", title: "Figs")) })
        #expect(!tells(first) { context.insert(Note(id: "n2", title: "Limes")) })
        let missing: () -> Void = { _ = try? context.fetch(Note.self, id: "n9") }
        #expect(tells(missing) { context.insert(Note(id: "n9", title: "New")) })
    }

    /// A rollback tells each list of a table that held drafts, and `hasChanges` flips with the first draft and back.
    @Test func aRollbackTellsListsAndHasChanges() throws {
        let context: Database.Context = try context()
        let changes: () -> Void = { _ = context.hasChanges }
        #expect(tells(changes) { context.insert(Note(id: "n1", title: "Figs")) })
        #expect(!tells(changes) { context.insert(Note(id: "n1", title: "Figs again")) })
        let list: () -> Void = { _ = try? context.fetch(Note.self) }
        #expect(tells(list) { context.rollback() })
        #expect(!context.hasChanges)
        context.insert(Note(id: "n1", title: "Figs"))
        #expect(try tells(changes) { try context.save() })
        #expect(!context.hasChanges)
    }

    /// A commit tells every context's lists: another context's save, and a server's page.
    @Test func commitsTellEveryContext() throws {
        let database: Database = try Database()
        let main: Database.Context = database.mainContext
        let list: () -> Void = { _ = try? main.fetch(Note.self) }
        let background: Database.Context = Database.Context(database)
        background.insert(Note(id: "n1", title: "From the background"))
        #expect(try tells(list) { try background.save() })
        let second: () -> Void = { _ = try? main.fetch(Note.self, id: "n2") }
        #expect(try tells(second) {
            try database.session.transaction { (batch: Database.Batch) throws -> Void in
                try batch.insert(Database.Snapshot(type: Database.tableName(for: Note.self), id: .string("n2"), json: #"{"id":"n2","title":"From the server","body":"","likes":0}"#, tag: Data([1])))
            }
        })
        #expect(try main.fetch(Note.self, id: "n2")?.title == "From the server")
    }

    /// A transaction that throws commits nothing, and so tells nothing.
    @Test func aTransactionThatThrowsTellsNothing() throws {
        let database: Database = try Database()
        let list: () -> Void = { _ = try? database.mainContext.fetch(Note.self) }
        #expect(!tells(list) {
            _ = try? database.session.transaction { (batch: Database.Batch) throws -> Void in
                try batch.insert(Database.Snapshot(type: Database.tableName(for: Note.self), id: .string("n1"), json: #"{"id":"n1","title":"T","body":"","likes":0}"#, tag: Data([1])))
                throw CancellationError()
            }
        })
    }

    /// A relationship's values hear of a link added or removed.
    @Test func aRelationshipHearsOfItsLinks() throws {
        let context: Database.Context = Database.Context(try Database())
        let shelf: Shelf = Shelf(id: "s1")
        context.insert(shelf)
        let books: () -> Void = { _ = try? context.fetch(shelf.books) }
        #expect(try tells(books) { try context.insert(Book(id: "b1"), into: shelf.books) })
        #expect(try tells(books) { try context.remove(Book(id: "b1"), from: shelf.books) })
    }

    /// An observer that reads the context as it hears of a change does not wait on the context's lock.
    @Test func anObserverMayReadAtOnce() throws {
        let context: Database.Context = try context()
        let read: Mutex<String?> = Mutex(nil)
        withObservationTracking { _ = try? context.fetch(Note.self) } onChange: {
            read.withLock { (read: inout String?) -> Void in read = (try? context.fetch(Note.self, id: "n1"))??.title }
        }
        context.insert(Note(id: "n7", title: "Kiwis"))
        #expect(read.withLock { (read: inout String?) -> String? in read } == "Apples")
    }

    /// An observer may read the context it heard from during that context's save, which tells it after both locks
    /// are released.
    @Test func anObserverMayReadDuringASave() throws {
        let context: Database.Context = try context()
        context.insert(Note(id: "n3", title: "Plums"))
        let read: Mutex<Int?> = Mutex(nil)
        withObservationTracking { _ = context.hasChanges } onChange: {
            read.withLock { (read: inout Int?) -> Void in read = try? context.fetchCount(Note.self) }
        }
        try context.save()
        #expect(read.withLock { (read: inout Int?) -> Int? in read } == 3)
    }

    /// A save that fails tells whoever read the failed value's failure.
    @Test func aFailedSaveTellsTheFailuresReaders() throws {
        let context: Database.Context = try context()
        let deleting: Database.Context = Database.Context(context.container)
        deleting.delete(Note.self, id: "n1")
        context.insert(Note(id: "n1", title: "Figs"))
        try context.save()
        let failure: () -> Void = { _ = try? deleting.failure(of: Note.self, id: "n1") }
        #expect(tells(failure) { #expect(throws: Database.Failure.localMergeConflict) { try deleting.save() } })
        #expect(try deleting.failure(of: Note.self, id: "n1") == .localMergeConflict)
    }

    // MARK: Database.Records

    /// An edit made while `Database.Records` first reads its list is not counted as read: reading again shows it.
    @Test func recordsDoNotMissAnEditDuringTheirFirstRead() async throws {
        for attempt: Int in 0..<50 {
            let context: Database.Context = try context()
            let records: Database.Records<Note> = Database.Records(in: context, sortedBy: [SortDescriptor(\.title)])
            let title: String = "Edited \(attempt)"
            async let edit: Void = { context.insert(Note(id: "n2", title: "Pears", body: title)) }()
            _ = records.wrappedValue
            await edit
            #expect(records.wrappedValue.first { (note: Note) -> Bool in note.id == "n2" }?.body == title)
        }
    }

    /// `Database.Records` shows drafts and commits, and reads a value alone again after an edit no list reads: its
    /// `$` does not hear of that edit, while its values do.
    @Test func recordsFollowTheContext() throws {
        let context: Database.Context = try context()
        let notes: Database.Records<Note> = Database.Records(in: context, sortedBy: [SortDescriptor(\.title)])
        #expect(notes.wrappedValue.map(\.id) == ["n1", "n2"])
        #expect(tells({ _ = notes.projectedValue }) { context.insert(Note(id: "n0", title: "Almonds")) })
        #expect(notes.wrappedValue.map(\.id) == ["n0", "n1", "n2"])
        #expect(!tells({ _ = notes.projectedValue }) { context.insert(Note(id: "n2", title: "Pears", body: "Ripe")) })
        #expect(tells({ _ = notes.wrappedValue }) { context.insert(Note(id: "n2", title: "Pears", body: "Riper")) })
        #expect(notes.wrappedValue.last?.body == "Riper")
        #expect(notes.projectedValue.current(at: 2).body == "Riper")
        context.rollback()
        #expect(notes.wrappedValue.map(\.title) == ["Apples", "Pears"])
        #expect(notes.wrappedValue.last?.body == "")
    }

    /// Batches load one at a time, keeping the values already read, and the total counts them all.
    @Test func recordsLoadBatches() throws {
        let context: Database.Context = Database.Context(try Database())
        for index: Int in 0..<7 { context.insert(Note(id: "n\(index)", title: "Note \(index)")) }
        let notes: Database.Records<Note> = Database.Records(in: context, sortedBy: [SortDescriptor(\.title)], batchSize: 3)
        #expect(notes.projectedValue.count == 3)
        #expect(notes.projectedValue.totalCount == 7)
        #expect(tells({ _ = notes.wrappedValue }) { notes.projectedValue.loadMore() })
        #expect(notes.wrappedValue.map(\.id) == ["n0", "n1", "n2", "n3", "n4", "n5"])
        notes.projectedValue.loadMore()
        notes.projectedValue.loadMore()
        #expect(notes.wrappedValue.count == 7)
    }

    /// Changes through `$` draft in the context, and a predicate SQLite cannot run shows no values and its error.
    @Test func recordsChangeThroughTheirCollection() throws {
        let context: Database.Context = try context()
        let notes: Database.Records<Note> = Database.Records(in: context, sortedBy: [SortDescriptor(\.title)])
        notes.projectedValue.insert(Note(id: "n3", title: "Plums"))
        notes.projectedValue.delete(atOffsets: IndexSet(integer: 0))
        #expect(Set(notes.wrappedValue.map(\.id)) == ["n2", "n3"])
        let broken: Database.Records<Note> = Database.Records(in: context, where: #Predicate<Note> { $0.title.hashValue > 2 })
        #expect(broken.wrappedValue.isEmpty)
        #expect(broken.projectedValue.error != nil)
    }

    // MARK: Database.Record

    /// `Database.Record` shows the handed value until the context has one, follows the context's, and writes nothing
    /// when set to what it shows.
    @Test func aRecordFollowsTheContext() throws {
        let context: Database.Context = try context()
        let draft: Database.Record<Note> = Database.Record(wrappedValue: Note(id: "n9", title: "Untitled"), in: context)
        #expect(draft.wrappedValue.title == "Untitled")
        draft.wrappedValue = Note(id: "n9", title: "Untitled")
        #expect(!context.hasChanges, "Setting what it shows writes nothing.")
        #expect(tells({ _ = draft.wrappedValue }) { draft.wrappedValue.title = "Named" })
        #expect(try context.fetch(Note.self, id: "n9")?.title == "Named")
        let first: Database.Record<Note> = Database.Record(wrappedValue: Note(id: "n1", title: "Stale"), in: context)
        #expect(first.wrappedValue.title == "Apples")
        #expect(tells({ _ = first.wrappedValue }) { context.insert(Note(id: "n1", title: "Figs")) })
        #expect(first.wrappedValue.title == "Figs")
    }
}
