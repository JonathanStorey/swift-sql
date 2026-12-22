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

    /// Transactions on one database take turns: one that throws while another is open drops only its own writes.
    @Test func transactionsTakeTurns() throws {
        struct Abandon: Error {}
        let database: Database = try Database()
        let session: Database.Session = database.session
        DispatchQueue.concurrentPerform(iterations: 2) { (index: Int) -> Void in
            do {
                try session.transaction { (batch: Database.Batch) throws -> Void in
                    try batch.insert(Database.Snapshot(type: TestServer.table, id: .string("n\(index)"), json: #"{"id":"n\#(index)","title":"T","body":"","likes":0}"#, tag: Data([1])))
                    batch.insert(token: Data([UInt8(index)]))
                    Thread.sleep(forTimeInterval: 0.02)
                    if index == 1 { throw Abandon() }
                }
            } catch {
                #expect(index == 1)
            }
        }
        #expect(try database.mainContext.fetch(Note.self, id: "n0") != nil)
        #expect(try database.mainContext.fetch(Note.self, id: "n1") == nil)
        #expect(try session.token() == Data([0]))
    }

    /// An answer to an upload would replace a download of the same record waiting in the transaction, losing it while
    /// the token moves past it: it throws instead, and the transaction saves nothing.
    @Test func anAnswerOverADownloadInOneTransactionThrows() async throws {
        let server: TestServer = TestServer()
        let phone: TestDevice = try TestDevice(server)
        try phone.insert(Note(id: "n1", title: "Mine"))
        let upload: Database.Snapshot = try #require(try phone.pending().first)
        #expect(throws: DatabaseError.self) {
            try phone.session.transaction { (batch: Database.Batch) throws -> Void in
                try batch.insert(Database.Snapshot(type: TestServer.table, id: .string("n1"), json: #"{"id":"n1","title":"Theirs","body":"","likes":0}"#, tag: Data("1".utf8)))
                batch.insert(token: Data("1".utf8))
                try batch.insert(upload, tag: Data("2".utf8))
            }
        }
        #expect(try phone.session.token() == nil)
        #expect(try phone.row("n1")?.upload != nil, "Still in flight.")
    }

    /// A server that calls `sync()` from its own fetch would wait on itself: it throws.
    @Test func aServerCallingSyncFromItsFetchThrows() async throws {
        final class Recursive: SyncableServer {
            func fetchChanges(into session: Database.Session) async throws { try await session.database.sync() }
            func sendChanges(from session: Database.Session) async throws {}
        }
        let database: Database = try Database(server: Recursive())
        await #expect(throws: DatabaseError.self) { try await database.sync() }
    }

    /// A task the server makes in `start`, which keeps the syncing mark, may call `sync()` once the sync that made it
    /// ends, as a server that syncs on its own schedule does; while that sync runs, the call throws.
    @Test func aTaskTheServerMadeSyncsOnceItsSyncEnds() async throws {
        final class Scheduling: SyncableServer {
            let task: Mutex<Task<Void, any Error>?> = Mutex(nil)
            let during: Mutex<Bool> = Mutex(false)
            func start(session: Database.Session) async throws {
                let database: Database = session.database
                // Made inside the sync, and started only once it ended.
                let gate: AsyncStream<Void>.Continuation
                let stream: AsyncStream<Void>
                (stream, gate) = AsyncStream<Void>.makeStream()
                task.withLock { (task: inout Task<Void, any Error>?) -> Void in
                    task = Task { () async throws -> Void in
                        for await _ in stream { break }
                        try await database.sync()
                    }
                }
                do { try await database.sync() } catch { during.withLock { (during: inout Bool) -> Void in during = true } }
                gate.yield()
                gate.finish()
            }
            func fetchChanges(into session: Database.Session) async throws {}
            func sendChanges(from session: Database.Session) async throws {}
        }
        let server: Scheduling = Scheduling()
        let database: Database = try Database(server: server)
        try await database.sync()
        #expect(server.during.withLock { (during: inout Bool) -> Bool in during }, "A call inside the run throws.")
        let task: Task<Void, any Error> = try #require(server.task.withLock { (task: inout Task<Void, any Error>?) -> Task<Void, any Error>? in task })
        try await task.value
    }

    /// A transaction begun inside another on the same session throws rather than waiting on itself.
    @Test func aTransactionInsideAnotherThrows() throws {
        let session: Database.Session = try Database().session
        try session.transaction { (batch: Database.Batch) throws -> Void in
            #expect(throws: DatabaseError.self) { try session.transaction { (_: Database.Batch) -> Void in } }
            batch.insert(token: Data([2]))
        }
        #expect(try session.token() == Data([2]))
    }

    /// A task made inside a transaction begins its own once that transaction ends, as a server that asks to sync
    /// again once a page saves does, also when the task starts while the first still runs.
    @Test func aTaskMadeInsideATransactionBeginsItsOwnLater() async throws {
        let session: Database.Session = try Database().session
        var later: Task<Void, any Error>? = nil
        try session.transaction { (batch: Database.Batch) throws -> Void in
            batch.insert(token: Data([1]))
            later = Task { () async throws -> Void in
                try session.transaction { (batch: Database.Batch) -> Void in batch.insert(token: Data([3])) }
            }
            // Time for the task to start and wait its turn.
            Thread.sleep(forTimeInterval: 0.05)
        }
        try await later?.value
        #expect(try session.token() == Data([3]))
    }

    /// Closing the database inside a transaction makes its save throw, and the transaction rolls back without trapping.
    @Test func closingTheDatabaseInsideATransactionThrows() throws {
        let database: Database = try Database()
        let session: Database.Session = database.session
        #expect(throws: DatabaseError.self) {
            try session.transaction { (batch: Database.Batch) throws -> Void in
                try database.close()
                batch.insert(token: Data([1]))
            }
        }
    }

    /// A session keeps its database, so a server that keeps one can still use it after the app let the database go.
    @Test func aSessionKeepsItsDatabase() throws {
        var database: Database? = try Database()
        let session: Database.Session = try #require(database?.session)
        database = nil
        try session.transaction { (batch: Database.Batch) -> Void in batch.insert(token: Data([4])) }
        #expect(try session.token() == Data([4]))
    }

    /// A context's refresh syncs its database: what another device saved shows at once, and a draft stays a draft.
    @Test func aContextRefreshSyncsItsDatabase() async throws {
        let server: TestServer = TestServer()
        let phone: TestDevice = try TestDevice(server)
        let mac: TestDevice = try TestDevice(server)
        try phone.insert(Note(id: "n1", title: "From the phone"))
        try await phone.sync()
        mac.draft(Note(id: "n2", title: "Drafted"))
        try await mac.database.mainContext.refresh()
        #expect(try mac.note("n1")?.title == "From the phone")
        #expect(server.json("n2") == nil, "The draft was not saved.")
        #expect(try mac.note("n2")?.title == "Drafted")
    }
}
