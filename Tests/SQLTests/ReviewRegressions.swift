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

/// Each call covers a single expected mismatch. Setup and database errors must
/// still fail the test. Remove the call and keep its assertion when fixing the ID.
func reviewIssue(
    _ id: Comment, sourceLocation: SourceLocation = #_sourceLocation,
    _ check: () throws -> Void
) rethrows {
    try withKnownIssue(id, sourceLocation: sourceLocation, check, when: {
        ProcessInfo.processInfo.environment["SQL_REVIEW_STRICT"] != "1"
    }, matching: { issue in
        if case .expectationFailed = issue.kind { return true }
        return false
    })
}

@Suite(.serialized) struct ReviewRegressions {
    // MARK: Public API, contexts and keys
    @Test func untouchedDraftDoesNotRestoreDeletedRow() throws {
        let db = try Database()
        let editor = Database.Context(db)
        let peer = Database.Context(db)
        let note = Note(id: "n1", title: "original")
        peer.insert(note)
        try peer.save()
        editor.insert(note)
        peer.delete(Note.self, id: note.id)
        try peer.save()
        try editor.save()
        let value = try peer.fetch(Note.self, id: note.id)
        #expect(value == nil)
    }

    @Test func untouchedDraftAfterCountControl() throws {
        let db = try Database()
        let editor = Database.Context(db)
        let peer = Database.Context(db)
        let note = Note(id: "n1", title: "original")
        peer.insert(note)
        try peer.save()
        editor.insert(note)
        peer.delete(Note.self, id: note.id)
        try peer.save()
        _ = try editor.fetchCount(Note.self)
        try editor.save()
        let value = try peer.fetch(Note.self, id: note.id)
        #expect(value == nil)
    }

    @Test func firstInsertChecksOutTheLatestCommit() throws {
        let db = try Database()
        let editor = Database.Context(db)
        let peer = Database.Context(db)
        peer.insert(Note(id: "n1", title: "old", body: "old"))
        try peer.save()
        var held = try #require(try editor.fetch(Note.self, id: "n1"))
        peer.insert(Note(id: "n1", title: "old", body: "remote"))
        try peer.save()
        #expect(try editor.drafts.fetch(id: .string("n1"), in: "Note") == nil)
        held.title = "mine"
        editor.insert(held)
        let draft = try #require(try editor.drafts.fetch(id: .string("n1"), in: "Note"))
        let base = try JSONBDecoder().decode(Note.self, from: #require(draft.base))
        #expect(base.body == "remote")
        try editor.save()
        #expect(try peer.fetch(Note.self, id: "n1") == held)
    }

    @Test func countingDoesNotChangeWhatAHeldEditSaves() throws {
        let db = try Database()
        let editor = Database.Context(db)
        let peer = Database.Context(db)
        var held = Note(id: "n1", title: "old", body: "old")
        peer.insert(held)
        try peer.save()
        held.title = "draft"
        editor.insert(held)
        peer.insert(Note(id: "n1", title: "old", body: "remote"))
        try peer.save()
        _ = try editor.fetchCount(Note.self)
        held.title = "final"
        editor.insert(held)
        try editor.save()
        let body = try peer.fetch(Note.self, id: "n1")?.body
        #expect(body == "remote")
    }

    @Test func embeddedZeroDoesNotChangeID() throws {
        let ctx = Database.Context(try Database())
        let full = Note(id: "a\0b", title: "full")
        ctx.insert(full)
        try ctx.save()
        let fullKeyResult = try ctx.fetch(Note.self, id: full.id)
        #expect(fullKeyResult == full)
        let prefixResult = try ctx.fetch(Note.self, id: "a")
        #expect(prefixResult == nil)
    }

    struct LargeKey: Identifiable, Codable {
        var id: UInt64
    }

    @Test func adjacentUnsignedIDsRemainDistinct() throws {
        let ctx = Database.Context(try Database())
        ctx.insert(LargeKey(id: UInt64.max - 1))
        ctx.insert(LargeKey(id: UInt64.max))
        try ctx.save()
        let count = try ctx.fetchCount(LargeKey.self)
        #expect(count == 2)
        let smallerIDResult = try ctx.fetch(LargeKey.self, id: UInt64.max - 1)?.id
        #expect(smallerIDResult == UInt64.max - 1)
    }

    // MARK: Adapter simulations using this repository's TestServer
    @Test func independentEqualIncrementsBothCount() throws {
        let (server, phone, mac) = try Scenarios.Editing.synced()
        try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
        try mac.edit(note: "n1") { $0.likes.rawValue += 1 }
        try phone.sync()
        try mac.sync()
        try phone.sync()
        let likes = try server.note("n1")?.likes.rawValue
        reviewIssue("SYNC-001") {
            #expect(likes == 2)
        }
    }

    @Test func lostAnswerFollowedByAnotherIncrementCountsOnceEach() throws {
        let (server, phone, _) = try Scenarios.Editing.synced()
        try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
        _ = try phone.upload()
        try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
        try phone.sync()
        let likes = try server.note("n1")?.likes.rawValue
        reviewIssue("SYNC-002") {
            #expect(likes == 2)
        }
    }

    @Test func deleteDuringFirstUploadStaysDeleted() throws {
        let server = TestServer()
        let phone = try TestDevice(server)
        try phone.insert(Note(id: "n1", title: "first"))
        let sent = try phone.upload()
        try phone.delete(note: "n1")
        try phone.confirm(sent)
        try phone.sync()
        let value = try phone.note("n1")
        reviewIssue("SYNC-003") {
            #expect(value == nil)
        }
        reviewIssue("SYNC-003") {
            #expect(server.json("n1") == nil)
        }
    }

    @Test func undoDuringUploadSurvivesConfirmation() throws {
        let (server, phone, _) = try Scenarios.Editing.synced()
        try phone.edit(note: "n1") { $0.title = "sent" }
        let sent = try phone.upload()
        try phone.edit(note: "n1") { $0.title = "Title" }
        try phone.confirm(sent)
        try phone.sync()
        let title = try server.note("n1")?.title
        reviewIssue("SYNC-004") {
            #expect(title == "Title")
        }
    }

    @Test func oldConfirmationCannotUndoANewerPull() throws {
        let (server, phone, mac) = try Scenarios.Editing.synced()
        try phone.edit(note: "n1") { $0.title = "sent" }
        let sent = try phone.upload()
        try mac.sync()
        try mac.edit(note: "n1") { $0.title = "later" }
        try mac.sync()
        try phone.pull()
        try phone.confirm(sent)
        try phone.sync()
        let serverTitle = try server.note("n1")?.title
        #expect(serverTitle == "later")
        let localTitle = try phone.note("n1")?.title
        reviewIssue("SYNC-005") {
            #expect(localTitle == "later")
        }
    }

    @Test func lateRefusalAppliesOnlyToRejectedRevision() throws {
        let (server, phone, _) = try Scenarios.Editing.synced()
        server.refuseNextSave(of: "n1", with: .recordTooLarge)
        try phone.edit(note: "n1") { $0.body = "too long" }
        let sent = try phone.upload()
        try phone.edit(note: "n1") { $0.body = "ok" }
        try phone.confirm(sent)
        try phone.sync()
        let body = try server.note("n1")?.body
        reviewIssue("SYNC-006") {
            #expect(body == "ok")
        }
    }

    @Test func registrationSurvivesUnrelatedSaveFailure() throws {
        let (_, phone, mac) = try Scenarios.Editing.synced()
        try phone.register()
        let stale = Database.Context(phone.database)
        stale.delete(Note.self, id: "n1")
        try phone.edit(note: "n1") { $0.title = "mine" }
        #expect(throws: Database.Failure.localMergeConflict) { try stale.save() }
        stale.rollback()
        try mac.edit(note: "n1") { $0.body = "remote" }
        try mac.sync()
        try phone.sync()
        let title = try mac.server.note("n1")?.title
        #expect(title == "mine")
        let waiting = try phone.row("n1")?.needsMerge
        #expect(waiting == false)
    }

    @Test(arguments: [true, false])
    func identityMismatchIsPreservedUntilCorrected(registered: Bool) throws {
        let server = TestServer()
        let phone = try TestDevice(server)
        if registered { try phone.register() }
        server.write(#"{"id":"other","title":"A","body":"","likes":0}"#, id: "n1")
        server.write(#"{"id":"n2","title":"B","body":"","likes":0}"#, id: "n2")
        try phone.pull()
        let raw = try #require(try phone.row("n1")?.theirs)
        #expect(try phone.notes(limit: 1).map(\.id) == ["n2"])
        if !registered { try phone.register() }
        let rejected = try #require(try phone.row("n1"))
        #expect(rejected.failure == .schemaMismatch)
        #expect(rejected.schema == nil)
        #expect(rejected.theirs == raw)
        phone.draft(Note(id: "n1", title: "Replacement"))
        #expect(throws: Database.Failure.schemaMismatch) { try phone.save() }
        phone.database.mainContext.rollback()
        #expect(try phone.notes().map(\.id) == ["n2"])
        server.write(#"{"id":"n1","title":"A","body":"","likes":0}"#, id: "n1")
        try phone.pull()
        #expect(try phone.row("n1")?.failure == nil)
        #expect(try phone.note("n1")?.title == "A")
    }

    @Test func identityMismatchCannotMergeIntoLocalEdit() throws {
        let server = TestServer()
        let phone = try TestDevice(server)
        try phone.register()
        server.write(#"{"id":"n1","title":"A","body":"","likes":0}"#, id: "n1")
        try phone.pull()
        try phone.edit(note: "n1") { $0.title = "Local" }
        let before = try #require(try phone.row("n1"))
        server.write(#"{"id":"other","title":"A","body":"wrong","likes":0}"#, id: "n1")
        try phone.pull()
        let after = try #require(try phone.row("n1"))
        #expect(after.failure == .schemaMismatch)
        #expect(after.ours == before.ours)
        #expect(after.base == before.theirs)
        #expect(try phone.note("n1")?.title == "Local")
        #expect(try phone.notes().first?.body == "")
        #expect(try phone.pending().isEmpty)
    }

    @Test func remoteEnvelopeAndDecodedIDAgree() throws {
        let server = TestServer()
        let phone = try TestDevice(server)
        try phone.register()
        server.write(#"{"id":"other","title":"Title","body":"","likes":0}"#, id: "n1")
        try phone.pull()
        let note = try phone.note("n1")
        #expect(note == nil || note?.id == "n1")
    }

    @Test func reorderedServerFieldsDoNotInventLocalChanges() throws {
        let server = TestServer()
        let phone = try TestDevice(server)
        server.write(#"{"likes":0,"body":"","title":"Title","id":"n1"}"#, id: "n1")
        try phone.pull()
        try phone.insert(try #require(try phone.note("n1")))
        let pending = try phone.pending()
        #expect(pending.isEmpty)
    }

    @Test func newUnknownFieldSurvivesTwoLocalSaves() throws {
        let (server, phone, _) = try Scenarios.Editing.synced()
        try phone.draftEdit(note: "n1") { $0.title = "first" }
        server.write(#"{"id":"n1","title":"Title","body":"Body","likes":0,"color":"red"}"#, id: "n1")
        try phone.pull()
        try phone.save()
        let colorPresent = try phone.row("n1")?.json?.contains("color")
        #expect(colorPresent == true)
        #expect(try phone.row("n1")?.schema == nil)
        try phone.edit(note: "n1") { $0.title = "second" }
        try phone.sync()
        #expect(server.json("n1")?.contains(#""color":"red""#) == true)
    }

    struct Contact: Identifiable, Codable {
        struct Address: Codable { var city: String }
        var id: Int
        var name: String
        var address: Address
    }

    @Test func editingNamePreservesUnknownNestedField() throws {
        let db = try Database()
        let inbox = Database.Context(db)
        let table = Database.tableName(for: Contact.self)
        try inbox.insert(json: #"{"id":1,"name":"Ada","address":{"city":"Oslo","zip":"0150"}}"#,
                         id: .number("1"), tag: Data([1]), type: table)
        try inbox.save()
        let app = Database.Context(db)
        var local = try #require(try app.fetch(Contact.self, id: 1))
        local.name = "New"
        app.insert(local)
        try app.save()
        let json = try inbox.fetchPending().first?.row.json
        #expect(json?.contains("0150") == true)
    }

    // MARK: Swift evaluation compared with SQL
    struct PricePair: Identifiable, Codable {
        var id: Int
        var a: Decimal
        var b: Decimal
    }

    @Test func decimalColumnsCompareExactly() throws {
        let db = try Database()
        let pair = PricePair(id: 1, a: PredicateTests.big, b: PredicateTests.bigger)
        db.mainContext.insert(pair)
        try db.mainContext.save()
        try PredicateTests.check(#Predicate<PricePair> { $0.a == $0.b }, among: [pair], in: db)
    }

    @Test func twoMissingUnwrapsDoNotCompareEqual() throws {
        let db = try PredicateTests.database()
        try PredicateTests.check(#Predicate<Item> { $0.due! == $0.due! }, in: db)
    }

    @Test func arrayEqualityUsesSwiftStringSemantics() throws {
        let db = try Database()
        var item = PredicateTests.items[0]
        item.tags = ["cafe\u{301}"]
        db.mainContext.insert(item)
        try db.mainContext.save()
        let search = ["café"]
        try PredicateTests.check(#Predicate<Item> { $0.tags == search }, among: [item], in: db)
    }

    @Test func wideIntegralFloatingTokenIsExact() throws {
        let data = SQLite().jsonb("9007199254740993.0")
        let integer = try JSONBDecoder().decode(Int64.self, from: data)
        #expect(integer == 9_007_199_254_740_993)
    }

    // Counts include invalid rows, but a page limit counts only readable values.
    @Test func invalidFirstRowDoesNotStarveReadablePage() throws {
        let server = TestServer()
        let phone = try TestDevice(server)
        try phone.register()
        server.write(#"{"id":"n1","title":"A","body":42,"likes":0}"#, id: "n1")
        server.write(#"{"id":"n2","title":"B","body":"","likes":0}"#, id: "n2")
        try phone.pull()
        let fullList = try phone.notes().map(\.id)
        #expect(fullList == ["n2"])
        let firstPage = try phone.notes(limit: 1).map(\.id)
        #expect(firstPage == ["n2"])
    }
}

extension ReviewRegressions {
    @Test func heldDraftWithoutCountControl() throws {
        let db = try Database()
        let editor = Database.Context(db)
        let peer = Database.Context(db)
        var held = Note(id: "n1", title: "old", body: "old")
        peer.insert(held)
        try peer.save()
        held.title = "draft"
        editor.insert(held)
        peer.insert(Note(id: "n1", title: "old", body: "remote"))
        try peer.save()
        held.title = "final"
        editor.insert(held)
        try editor.save()
        let body = try peer.fetch(Note.self, id: "n1")?.body
        #expect(body == "remote")
    }

    @Test func inboxReadCannotTurnDownloadIntoConfirmation() throws {
        let (_, phone, _) = try Scenarios.Editing.synced()
        try phone.inbox.insert(json: #"{"id":"n1","title":"Latest","body":"Body","likes":0}"#,
                              id: .string("n1"), tag: TestServer.tag(2), type: TestServer.table)
        phone.inbox.insert(token: TestServer.tag(2))
        _ = try phone.inbox.fetchCount(Note.self)
        try phone.inbox.save()
        let title = try phone.note("n1")?.title
        let token = try phone.inbox.fetchToken()
        #expect(title == "Latest")
        #expect(token == TestServer.tag(2))
    }

    @Test func anotherConnectionCannotStrandAMerge() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).sqlite")
        defer {
            for suffix in ["", "-shm", "-wal"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        }
        let server = TestServer()
        let a = try TestDevice(server, at: url)
        try a.insert(Note(id: "n1", title: "original"))
        try a.sync()
        try a.edit(note: "n1") { $0.title = "mine" }
        let b = try TestDevice(server, at: url)
        server.write(#"{"id":"n1","title":"original","body":"remote","likes":0}"#, id: "n1")
        try b.pull() // B does not have the type registered.
        try a.register() // A already knows the type.
        let visible = try a.note("n1")
        #expect(visible?.title == "mine" && visible?.body == "remote")
        try a.sync()
        let title = try server.note("n1")?.title
        #expect(title == "mine")
    }

    @Test func oneRemoteLikeAndTwoLocalLikesControl() throws {
        let (server, phone, mac) = try Scenarios.Editing.synced()
        try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
        try mac.edit(note: "n1") { $0.likes.rawValue += 2 }
        try phone.sync()
        try mac.sync()
        let likes = try server.note("n1")?.likes.rawValue
        #expect(likes == 3)
    }
}

extension ReviewRegressions {
    struct Interleaved: Encodable {
        enum Key: String, CodingKey { case left, right, child }
        func encode(to encoder: any Encoder) throws {
            var root = encoder.container(keyedBy: Key.self)
            var left = root.nestedContainer(keyedBy: Key.self, forKey: .left)
            try root.encode(1, forKey: .right)
            var array = left.nestedUnkeyedContainer(forKey: .child)
            try array.encode(2)
        }
    }

    @Test func outOfOrderContainerThrows() {
        #expect(throws: EncodingError.self) { try JSONBEncoder().encode(Interleaved()) }
    }

    // Attached readers must honor explicit writer closure.
    @Test func existingContextRejectsReadsAfterDatabaseClose() throws {
        let db = try Database()
        let ctx = Database.Context(db)
        ctx.insert(Note(id: "n1", title: "saved"))
        try ctx.save()
        try db.close()
        let closed: Bool
        do { _ = try ctx.fetch(Note.self, id: "n1"); closed = false }
        catch let error as DatabaseError { closed = error.code == SQLITE_MISUSE }
        #expect(closed)
    }
}

extension ReviewRegressions {
    final class CommitGate: Sendable {
        let committing = DispatchSemaphore(value: 0)
        let staged = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
    }

    // Pause the current save after it has taken a snapshot of the tokens.
    // A token staged by another thread during that save must either be
    // included in it or remain in the inbox for the next save.
    @Test func saveCannotEraseATokenStagedDuringCommit() throws {
        let db = try Database()
        let inbox = Database.Context(db)
        inbox.insert(token: Data([1]))
        let gate = CommitGate()
        db.connection.withLock { c in
            _ = sqlite3_commit_hook(c.handle, { p in
                guard let p else { return 1 }
                let gate = Unmanaged<CommitGate>.fromOpaque(p).takeUnretainedValue()
                gate.committing.signal()
                _ = gate.staged.wait(timeout: .now() + 2)
                return 0
            }, Unmanaged.passUnretained(gate).toOpaque())
        }
        defer {
            db.connection.withLock { c in _ = sqlite3_commit_hook(c.handle, nil, nil) }
            withExtendedLifetime(gate) {}
        }
        DispatchQueue.global().async {
            defer { gate.finished.signal() }
            guard gate.committing.wait(timeout: .now() + 3) == .success else {
                Issue.record("Commit hook was not reached")
                return
            }
            inbox.insert(token: Data([2]))
            gate.staged.signal()
        }
        try inbox.save()
        try #require(gate.finished.wait(timeout: .now() + 4) == .success)
        db.connection.withLock { c in _ = sqlite3_commit_hook(c.handle, nil, nil) }
        try inbox.save()
        let bytes = try inbox.fetchToken().map { Array($0) }
        reviewIssue("SYNC-008") {
            #expect(bytes == [2])
        }
    }
}

extension ReviewRegressions {
    private struct ComputedRecord: Codable, Identifiable {
        enum CodingKeys: String, CodingKey { case key = "remote_key" }
        let key: String
        var id: String { "record-" + key }
    }

    @Test func identityUsesDecodedProperty() throws {
        let database = try Database()
        let context = database.mainContext
        let table = Database.tableName(for: ComputedRecord.self)
        try database.register(ComputedRecord.self)
        for key in ["record-a", "record-b"] {
            try context.insert(json: #"{"remote_key":"a"}"#, id: .string(key), tag: Data([1]), type: table)
        }
        try context.save()
        #expect(try context.fetch(ComputedRecord.self).map(\.id) == ["record-a"])
        #expect(try database.fetch(id: .string("record-b"), in: table)?.failure == .schemaMismatch)
    }
}
