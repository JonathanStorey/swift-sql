import Dispatch
import Foundation
@testable import SQL
import Synchronization
import Testing
import Versioning
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

@Suite struct StreamingSaveTests {
    @Test func tokenFailureRollsBackMixedTablesAndRetryReplaysEveryRow() throws {
        let db = try Database()
        let inbox = Database.Context(db)
        let reader = db.mainContext
        inbox.insert(token: Data([1]))
        try inbox.save()

        // The first download precedes the edit that supplies Note's schema.
        try inbox.insert(json: #"{"id":"remote","title":"Remote","body":"","likes":0}"#,
                         id: .string("remote"), tag: Data([2]), type: "Note")
        inbox.insert(Note(id: "local", title: "Local"))
        try inbox.insert(json: #"{"id":"other"}"#, id: .string("other"), tag: Data([2]), type: "Other")
        inbox.insert(token: Data([2]))
        func execute(_ sql: String) throws {
            try db.connection.withLock { connection in
                let code = sqlite3_exec(connection.handle, sql, nil, nil, nil)
                guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: connection.handle!) }
            }
        }
        try execute("CREATE TEMP TRIGGER reject BEFORE UPDATE ON _tokens BEGIN SELECT RAISE(ABORT,'stop'); END")
        #expect(throws: DatabaseError.self) { try inbox.save() }
        #expect(try reader.fetchCount(Note.self) == 0)
        #expect(try db.fetch(id: .string("other"), in: "Other") == nil)
        #expect(try reader.fetchToken() == Data([1]))

        try execute("DROP TRIGGER reject")
        try inbox.save()
        #expect(try reader.fetch(Note.self).map(\.id).sorted() == ["local", "remote"])
        #expect(try db.fetch(id: .string("remote"), in: "Note")?.schema != nil)
        #expect(try db.fetch(id: .string("other"), in: "Other")?.tag == Data([2]))
        #expect(try reader.fetchToken() == Data([2]))
        #expect(try reader.fetchPending().map(\.row.id) == [.string("local")])
        #expect(inbox.drafts.connection.withLock { $0.changed.isEmpty })
    }

    @Test func concurrentContextsCommitCompletePages() throws {
        let db = try Database()
        let writers = (0..<4).map { _ in Database.Context(db) }
        for (index, writer) in writers.enumerated() {
            for i in 0..<100 {
                writer.insert(Note(id: "\(index)-\(i)", title: "Page \(index)"))
            }
            writer.insert(token: Data([UInt8(index)]), zone: String(index))
        }
        DispatchQueue.concurrentPerform(iterations: writers.count) { index in
            do { try writers[index].save() } catch { Issue.record(error) }
        }
        let ids = try db.mainContext.fetch(Note.self).map(\.id)
        let expected = writers.indices.flatMap { index in (0..<100).map { "\(index)-\($0)" } }
        #expect(ids.sorted() == expected.sorted())
        for index in writers.indices {
            #expect(try db.mainContext.fetchToken(zone: String(index)) == Data([UInt8(index)]))
        }
    }
}

extension StreamingSaveTests {
    @Test(arguments: [false, true])
    func committedDraftsNeverReplayAfterCleanupFailure(onDisk: Bool) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("store.sqlite")
        let db = try onDisk ? Database(at: file) : Database()
        let editor = db.mainContext
        let peer = Database.Context(db)
        peer.insert(Note(id: "n", title: "Original"))
        try peer.save()
        editor.insert(Note(id: "n", title: "Original", likes: 1))
        peer.insert(Note(id: "n", title: "Original", likes: 2))
        try peer.save()
        try editor.insert(json: #"{"id":"other"}"#, id: .string("other"), tag: Data([3]), type: "Other")
        editor.insert(token: Data([3]))
        // Abort only the in-memory DELETE after the container has committed.
        editor.drafts.connection.withLock { connection in
            let sql = "CREATE TEMP TRIGGER rejectCleanup BEFORE DELETE ON main.Note BEGIN SELECT RAISE(ABORT,'cleanup'); END"
            #expect(sqlite3_exec(connection.handle, sql, nil, nil, nil) == SQLITE_OK)
        }
        do { try editor.save() } catch { Issue.record(error) }
        #expect(try peer.fetch(Note.self, id: "n")?.likes.rawValue == 3)
        #expect(try editor.fetch(Note.self).first?.likes.rawValue == 3)
        #expect(try peer.fetchToken() == Data([3]))
        #expect(try db.fetch(id: .string("other"), in: "Other")?.tag == Data([3]))
        if onDisk {
            let reopened = try Database(at: file)
            #expect(try reopened.mainContext.fetch(Note.self, id: "n")?.likes.rawValue == 3)
            #expect(try reopened.mainContext.fetchToken() == Data([3]))
        }
        editor.drafts.connection.withLock { connection in
            _ = sqlite3_exec(connection.handle, "DROP TRIGGER IF EXISTS rejectCleanup", nil, nil, nil)
        }
        peer.insert(token: Data([4]))
        try peer.save()
        try editor.save()
        #expect(try peer.fetch(Note.self, id: "n")?.likes.rawValue == 3)
        #expect(try peer.fetchToken() == Data([4]))
        editor.insert(Note(id: "n", title: "Next", likes: 4))
        try editor.save()
        #expect(try peer.fetch(Note.self, id: "n")?.likes.rawValue == 4)
    }
}

extension StreamingSaveTests {
    @Test func rollbackRetiresDraftStoreWhenCleanupFails() throws {
        let db = try Database()
        let editor = db.mainContext
        editor.insert(Note(id: "discard", title: "Draft"))
        editor.insert(token: Data([1]))
        #expect(try editor.fetchCount(Note.self) == 1)
        editor.drafts.connection.withLock { connection in
            #expect(sqlite3_exec(connection.handle, "PRAGMA query_only=ON", nil, nil, nil) == SQLITE_OK)
        }
        editor.rollback()
        #expect(try editor.fetchCount(Note.self) == 0)
        editor.insert(Note(id: "keep", title: "New"))
        try editor.save()
        let peer = Database.Context(db)
        #expect(try peer.fetch(Note.self).map(\.id) == ["keep"])
        #expect(try peer.fetchToken() == nil)
    }
}

// MARK: Token regressions (SYNC-008)

extension StreamingSaveTests {
    final class CommitGate: Sendable {
        let committing: DispatchSemaphore = DispatchSemaphore(value: 0)
        let staged: DispatchSemaphore = DispatchSemaphore(value: 0)
        let finished: DispatchSemaphore = DispatchSemaphore(value: 0)
    }

    /// SYNC-008: a token staged by another thread while a save commits is either in that save or kept for the next.
    ///
    /// The commit hook pauses the save after it took its snapshot of the tokens, while another thread stages one.
    @Test func saveCannotEraseATokenStagedDuringCommit() throws {
        let database: Database = try Database()
        let inbox: Database.Context = Database.Context(database)
        inbox.insert(token: Data([1]))
        let gate: CommitGate = CommitGate()
        database.connection.withLock { (connection: inout Database.Connection) -> Void in
            _ = sqlite3_commit_hook(connection.handle, { (pointer: UnsafeMutableRawPointer?) -> Int32 in
                guard let pointer else { return 1 }
                let gate: CommitGate = Unmanaged<CommitGate>.fromOpaque(pointer).takeUnretainedValue()
                gate.committing.signal()
                _ = gate.staged.wait(timeout: .now() + 2)
                return 0
            }, Unmanaged.passUnretained(gate).toOpaque())
        }
        defer {
            database.connection.withLock { (connection: inout Database.Connection) -> Void in _ = sqlite3_commit_hook(connection.handle, nil, nil) }
            withExtendedLifetime(gate) {}
        }
        DispatchQueue.global().async {
            defer { gate.finished.signal() }
            guard gate.committing.wait(timeout: .now() + 3) == .success else {
                Issue.record("The commit hook was not reached.")
                return
            }
            inbox.insert(token: Data([2]))
            gate.staged.signal()
        }
        try inbox.save()
        try #require(gate.finished.wait(timeout: .now() + 4) == .success)
        database.connection.withLock { (connection: inout Database.Connection) -> Void in _ = sqlite3_commit_hook(connection.handle, nil, nil) }
        try inbox.save()
        #expect(try inbox.fetchToken().map { (token: Data) -> [UInt8] in Array(token) } == [2])
    }
}
