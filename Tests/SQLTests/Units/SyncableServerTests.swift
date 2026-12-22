import Foundation
@testable import SQL
import Synchronization
import Testing
import Versioning

/// `SyncableServer` and the session a server works through: how ``Database/sync()`` runs it, and what a pending
/// snapshot carries.
@Suite struct SyncableServerTests {
    /// A server that only counts its calls, and whose start can throw, or whose fetch can wait, to test how
    /// ``Database/sync()`` runs it.
    final class Counting: SyncableServer {
        struct Counts: Sendable {
            var starts: Int = 0
            var fetches: Int = 0
            var sends: Int = 0
            /// Starts to refuse before one succeeds.
            var failingStarts: Int = 0
        }
        struct Refused: Error {}

        let counts: Mutex<Counts> = Mutex(Counts())
        /// How long each fetch takes.
        let fetchTime: Duration

        init(failingStarts: Int = 0, fetchTime: Duration = .zero) {
            counts.withLock { (counts: inout Counts) -> Void in counts.failingStarts = failingStarts }
            self.fetchTime = fetchTime
        }

        func start(session: Database.Session) async throws {
            try counts.withLock { (counts: inout Counts) throws -> Void in
                counts.starts += 1
                if counts.failingStarts > 0 {
                    counts.failingStarts -= 1
                    throw Refused()
                }
            }
        }

        func fetchChanges(into session: Database.Session) async throws {
            counts.withLock { (counts: inout Counts) -> Void in counts.fetches += 1 }
            if fetchTime > .zero { try await Task.sleep(for: fetchTime) }
        }

        func sendChanges(from session: Database.Session) async throws {
            counts.withLock { (counts: inout Counts) -> Void in counts.sends += 1 }
        }
    }

    private struct Page: Codable, Identifiable {
        var id: String = "p1"
        var title: String = ""
        @Asset var scan: Data? = nil
    }

    @Test func aDatabaseWithNoServerSyncsNothing() async throws {
        let database: Database = try Database()
        database.mainContext.insert(Note(id: "n1", title: "Kept here"))
        try database.mainContext.save()
        try await database.sync()
        #expect(try database.mainContext.fetch(Note.self, id: "n1")?.title == "Kept here")
    }

    /// Calls made while a sync runs share the next run, so ten at once sync at most twice, each fetching then sending.
    @Test func callsMadeWhileASyncRunsShareTheNext() async throws {
        let server: Counting = Counting(fetchTime: .milliseconds(50))
        let database: Database = try Database(server: server)
        try await withThrowingTaskGroup(of: Void.self) { (group: inout ThrowingTaskGroup<Void, any Error>) -> Void in
            for _ in 0..<10 { group.addTask { try await database.sync() } }
            try await group.waitForAll()
        }
        let counts: Counting.Counts = server.counts.withLock { (counts: inout Counting.Counts) -> Counting.Counts in counts }
        #expect((1...2).contains(counts.fetches))
        #expect(counts.sends == counts.fetches)
        #expect(counts.starts == 1)
        // A call after they all returned runs again.
        try await database.sync()
        #expect(server.counts.withLock { (counts: inout Counting.Counts) -> Int in counts.fetches } == counts.fetches + 1)
    }

    /// The first sync starts the server, and so does the next after a start throws; then it is never started again.
    @Test func theServerStartsOnceAndAgainAfterItThrows() async throws {
        let server: Counting = Counting(failingStarts: 1)
        let database: Database = try Database(server: server)
        await #expect(throws: Counting.Refused.self) { try await database.sync() }
        try await database.sync()
        try await database.sync()
        let counts: Counting.Counts = server.counts.withLock { (counts: inout Counting.Counts) -> Counting.Counts in counts }
        #expect(counts.starts == 2)
        #expect(counts.fetches == 2, "A sync whose start threw fetched nothing.")
    }

    /// A pending snapshot is an upload: its key, no tag for a new record, its JSON, and each asset field's file name,
    /// whose file the session names.
    @Test func aPendingSnapshotCarriesItsUploadAndItsAssets() throws {
        let database: Database = try Database()
        let scan: Data = Data([7, 8, 9])
        database.mainContext.insert(Page(title: "Scanned", scan: scan))
        try database.mainContext.save()
        let session: Database.Session = database.session
        let snapshot: Database.Snapshot = try #require(try session.pending().first)
        #expect(snapshot.type == Database.tableName(for: Page.self))
        #expect(snapshot.id == .string("p1"))
        #expect(snapshot.upload != nil)
        #expect(snapshot.tag == nil)
        #expect(snapshot.theirs == nil)
        #expect(snapshot.assets == ["scan": scan.assetName])
        #expect(try Data(contentsOf: session.url(forAsset: scan.assetName)) == scan)
        let json: JSONRepresentation = try JSONRepresentation(parsing: try #require(snapshot.json))
        #expect(json["title"] == .string("Scanned"))
        #expect(json["scan"] == .string(scan.assetName))
        // Handed out again, unanswered, with the same key.
        #expect(try session.pending().first?.upload == snapshot.upload)
    }

    /// An edit's snapshot names the server's version it was made from, and carries that version's JSON, to patch
    /// against.
    @Test func anEditCarriesTheServersVersionToPatchAgainst() async throws {
        let server: TestServer = TestServer()
        let phone: TestDevice = try TestDevice(server)
        try phone.insert(Note(id: "n1", title: "First"))
        try await phone.sync()
        try phone.edit(note: "n1") { $0.title = "Second" }
        let snapshot: Database.Snapshot = try #require(try phone.pending().first)
        #expect(snapshot.tag == TestServer.tag(1))
        let theirs: JSONRepresentation = try JSONRepresentation(parsing: try #require(snapshot.theirs))
        #expect(theirs == (try JSONRepresentation(parsing: try #require(server.json("n1")))))
        let patch: JSONDifference = try JSONRepresentation(parsing: try #require(snapshot.json)).difference(from: theirs)
        #expect(theirs.applying(patch)?["title"] == .string("Second"))
    }

    /// A page whose transaction throws saves nothing, its token included, and the next fetch brings it again.
    @Test func aTransactionThatThrowsSavesNothing() throws {
        struct Abandon: Error {}
        let database: Database = try Database()
        let session: Database.Session = database.session
        #expect(throws: Abandon.self) {
            try session.transaction { (batch: Database.Batch) throws -> Void in
                try batch.insert(Database.Snapshot(type: TestServer.table, id: .string("n1"), json: #"{"id":"n1","title":"T","body":"","likes":0}"#, tag: Data([1])))
                batch.insert(token: Data([1]))
                throw Abandon()
            }
        }
        #expect(try session.token() == nil)
        #expect(try database.mainContext.fetch(Note.self, id: "n1") == nil)
        try session.transaction { (batch: Database.Batch) throws -> Void in
            try batch.insert(Database.Snapshot(type: TestServer.table, id: .string("n1"), json: #"{"id":"n1","title":"T","body":"","likes":0}"#, tag: Data([1])))
            batch.insert(token: Data([1]))
        }
        #expect(try session.token() == Data([1]))
        #expect(try database.mainContext.fetch(Note.self, id: "n1")?.title == "T")
    }

    /// A type the server refuses is stamped and waits for the app, while other types keep uploading.
    @Test func aRefusedTypeWaitsWithoutBlockingOthers() async throws {
        let server: TestServer = TestServer()
        let phone: TestDevice = try TestDevice(server)
        let chores: String = Database.tableName(for: Chore.self)
        server.refuseNextSave(of: "c1", with: .permissionDenied, type: chores)
        phone.database.mainContext.insert(Chore(id: "c1", task: "Sweep"))
        try phone.insert(Note(id: "n1", title: "First"))
        try await phone.sync()
        #expect(server.noteIDs == ["n1"])
        #expect(server.json("c1", type: chores) == nil)
        #expect(try phone.database.mainContext.failure(of: Chore.self, id: "c1") == .permissionDenied)
        try phone.insert(Note(id: "n2", title: "Second"))
        try await phone.sync()
        #expect(server.noteIDs == ["n1", "n2"])
        #expect(server.json("c1", type: chores) == nil, "The refused chore waits for the app.")
    }
}
