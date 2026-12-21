#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
@testable import SQL
import Synchronization
import Testing
import Versioning

@Suite struct RegistrationTests {
    /// The writer has already registered the type when a second, unregistered writer
    /// brings in a new server version. The pending sum should become 3 + 2 + 1 = 6.
    private func withPendingMerge(_ exercise: (Database, SyncTests) throws -> Void) throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).sqlite")
        defer {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: url.path + suffix)
            }
        }
        let sync = SyncTests()
        let writer = try Database(at: url)
        try sync.download(sync.original, tag: 1, in: writer)
        var local = sync.original
        local.views.rawValue = 5
        try sync.edit(local, in: writer)
        let peer = try Database(at: url)
        var remote = sync.original
        remote.views.rawValue = 4
        try sync.download(remote, tag: 2, in: peer)
        #expect(try sync.stored(in: writer)?.needsMerge == true)
        try exercise(writer, sync)
    }

    @Test func failedCommitRestoresPriorRegistrationsAndRetriesExternalWork() throws {
        try withPendingMerge { writer, sync in
            writer.connection.withLock { connection in
                _ = sqlite3_commit_hook(connection.handle, { _ in 1 }, nil)
            }
            #expect(throws: DatabaseError.self) { try writer.register(Person.self, SyncTests.Tally.self) }
            writer.connection.withLock { connection in
                _ = sqlite3_commit_hook(connection.handle, nil, nil)
                #expect(connection.schemas[ObjectIdentifier(Person.self)] == nil)
                #expect(connection.schemas[ObjectIdentifier(SyncTests.Tally.self)] != nil)
            }
            #expect(try sync.stored(in: writer)?.needsMerge == true)
            try writer.register(SyncTests.Tally.self)
            let settled = try #require(try sync.stored(in: writer))
            #expect(!settled.needsMerge)
            #expect(try settled.decode(SyncTests.Tally.self).views.rawValue == 6)
            let changes = writer.changeCounts.withLock { $0[sync.table] }
            try writer.register(SyncTests.Tally.self)
            #expect(writer.changeCounts.withLock { $0[sync.table] } == changes)
        }
    }

    @Test(arguments: [false, true])
    func savingAnotherRecordRefreshesTheRegisteredTable(download: Bool) throws {
        try withPendingMerge { writer, sync in
            var other = sync.original
            other.id = 2
            if download {
                try sync.download(other, tag: 3, in: writer)
            } else {
                try sync.edit(other, in: writer)
            }
            let settled = try #require(try sync.stored(in: writer))
            #expect(!settled.needsMerge)
            #expect(try settled.decode(SyncTests.Tally.self).views.rawValue == 6)
            #expect(try sync.pending(in: writer).count == (download ? 1 : 2))
        }
    }
}

// MARK: Registration regressions (REG-001)

extension RegistrationTests {
    /// REG-001: a save that fails and rolls back keeps the types registered before it.
    @Test func registrationSurvivesUnrelatedSaveFailure() throws {
        let (_, phone, mac): (TestServer, TestDevice, TestDevice) = try Scenarios.Editing.synced()
        try phone.register()
        let stale: Database.Context = Database.Context(phone.database)
        stale.delete(Note.self, id: "n1")
        try phone.edit(note: "n1") { $0.title = "mine" }
        #expect(throws: Database.Failure.localMergeConflict) { try stale.save() }
        stale.rollback()
        try mac.edit(note: "n1") { $0.body = "remote" }
        try mac.sync()
        try phone.sync()
        #expect(try mac.server.note("n1")?.title == "mine")
        #expect(try phone.row("n1")?.needsMerge == false)
    }
}
