import Foundation
@testable import SQL
import Synchronization
import Testing
import Versioning

/// The server operations on a context: downloads, merges waiting on a type, uploads, and their confirmations, as a
/// sync adapter records them in a context and saves it once per batch.
@Suite struct SyncTests {
    /// A record with a counter that merges by adding both sides' changes, so a merge guided by the type is visible.
    struct Tally: Codable, Equatable, Identifiable {
        struct Views: RawRepresentable, Codable, Equatable, Mergeable {
            var rawValue: Int

            func merging(with theirs: Views, from base: Views) throws(MergeConflict) -> Views {
                try merging(with: theirs, from: base, using: .rawValue(.sum()))
            }
        }

        var id: Int
        var title: String
        var views: Views
    }

    let original: Tally = Tally(id: 1, title: "Title", views: Tally.Views(rawValue: 3))
    let table: String = Database.tableName(for: Tally.self)
    let key: Database.Row.ID = .number("1")

    /// The JSON text a server would hand back for `value`: this app's own JSONB as text.
    func json<T: Encodable>(_ value: T) throws -> String {
        try JSONBDecoder().decode(JSONRepresentation.self, from: JSONBEncoder().encode(value)).description
    }

    /// The JSONB of `value`.
    func encoded<T: Encodable>(_ value: T) throws -> Data { try JSONBEncoder().encode(value) }

    /// Downloads `value` as the server's version with `tag`, or the server's deletion for nil.
    func download(_ value: Tally?, tag: UInt8, in database: Database) throws {
        try receive(in: database) { (context: Database.Context) -> Void in
            if let value {
                try context.insert(json: try json(value), id: .number(String(value.id)), tag: Data([tag]), type: table)
            } else {
                try context.delete(id: key, tag: Data([tag]), type: table)
            }
        }
    }

    /// Saves `value` here, as the app does: inserted in the main context, whose save registers its type.
    func edit(_ value: Tally, in database: Database) throws {
        database.mainContext.insert(value)
        try database.mainContext.save()
    }

    /// Deletes tally 1 here, as the app does.
    func delete(in database: Database) throws {
        database.mainContext.delete(Tally.self, id: 1)
        try database.mainContext.save()
    }

    /// Forgets the types registered on `database`'s connection, as a new launch does, so a download stays as it is
    /// until a save or ``Database/register(_:)`` registers its type again.
    func forget(in database: Database) {
        database.connection.withLock { (connection: inout Database.Connection) -> Void in connection.schemas = [:] }
    }

    /// Tally 1 as the app reads it, through the main context: settled in memory, never written.
    func fetch(in database: Database) throws -> Tally? {
        try database.mainContext.fetch(Tally.self, id: 1)
    }

    /// The stored row of tally 1.
    func stored(in database: Database) throws -> Database.Row? { try database.fetch(id: key, in: table) }

    /// The rows waiting to upload.
    func pending(type: String? = nil, limit: Int? = nil, in database: Database) throws -> [(type: String, row: Database.Row)] {
        try Database.Context(database).fetchPending(type: type, limit: limit)
    }

    /// Receives what `body` records into a server context of its own, then saves it, as a sync adapter does for
    /// each batch. If `body` throws, nothing is saved.
    func receive(in database: Database, _ body: (Database.Context) throws -> Void) throws {
        let context: Database.Context = Database.Context(database)
        try body(context)
        try context.save()
    }

    /// A database holding `original` in sync with the server as of tag 1.
    func synced() throws -> Database {
        let database: Database = try Database()
        try download(original, tag: 1, in: database)
        return database
    }

    // MARK: Downloads

    @Test func aNewRecordIsStoredInSync() throws {
        let database: Database = try synced()
        let row: Database.Row = try #require(try stored(in: database))
        #expect(try row.theirs == encoded(original))
        #expect(row.ours == nil && row.base == nil && row.tag == Data([1]))
        #expect(row.schema == nil && !row.needsUpload && !row.needsMerge)
        // A read decodes it and writes nothing.
        #expect(try fetch(in: database) == original)
        #expect(try stored(in: database)?.schema == nil)
        // Registering validates it once and stamps the app's schema.
        try database.register(Tally.self)
        #expect(try stored(in: database)?.schema == (try Database.schema(for: Tally.self).id))
    }

    @Test func theAppsOwnJSONComesBackAsTheSameBytes() throws {
        let database: Database = try Database()
        let person: Person = SQLTests.person
        let id: Database.Row.ID = try JSONRepresentation(person.id)
        try receive(in: database) { (context: Database.Context) -> Void in
            try context.insert(json: try json(person), id: id, tag: Data([1]), type: "Person")
        }
        #expect(try database.fetch(id: id, in: "Person")?.theirs == encoded(person))
    }

    @Test func aServersSpellingOfTheAppsFieldsSettles() throws {
        let database: Database = try Database()
        try database.register(Tally.self)
        // Keys out of the app's order, and a whole number spelled as a decimal: the same fields, other bytes.
        let text: String = #"{"views":3.0,"title":"Title","id":1}"#
        try receive(in: database) { (context: Database.Context) -> Void in
            try context.insert(json: text, id: key, tag: Data([1]), type: table)
        }
        let row: Database.Row = try #require(try stored(in: database))
        #expect(try row.theirs != encoded(original))
        #expect(row.schema == (try Database.schema(for: Tally.self).id))
        #expect(row.failure == nil)
        #expect(try fetch(in: database) == original)
    }

    @Test func aTypeTheAppDoesNotHaveIsStoredWhole() throws {
        let database: Database = try Database()
        let text: String = #"{"id":1,"name":"Urgent","color":"red"}"#
        try receive(in: database) { (context: Database.Context) -> Void in
            try context.insert(json: text, id: .number("1"), tag: Data([1]), type: "Label")
        }
        let row: Database.Row = try #require(try database.fetch(id: .number("1"), in: "Label"))
        #expect(try row.json == text)
    }

    @Test func invalidJSONThrows() throws {
        let database: Database = try Database()
        #expect(throws: DecodingError.self) {
            try receive(in: database) { (context: Database.Context) -> Void in
                try context.insert(json: #"{"id":"#, id: .number("1"), tag: Data([1]), type: "Label")
            }
        }
    }

    @Test func unsafeTableNamesThrow() throws {
        let database: Database = try Database()
        let row: Database.Row = try Database.Row(original)
        for name: String in ["", #"Tally" ; DROP TABLE "Tally"#, "sqlite_master", "SQLITE_extra", "nul\0l"] {
            #expect(throws: DatabaseError.self) {
                try receive(in: database) { (context: Database.Context) -> Void in
                    try context.insert(json: "{}", id: .number("1"), tag: Data([1]), type: name)
                }
            }
            #expect(throws: DatabaseError.self) {
                try receive(in: database) { (context: Database.Context) -> Void in
                    try context.delete(id: .number("1"), tag: Data([1]), type: name)
                }
            }
            #expect(throws: DatabaseError.self) { try pending(type: name, in: database) }
            #expect(throws: DatabaseError.self) {
                try receive(in: database) { (context: Database.Context) -> Void in
                    try context.insert(uploaded: row, tag: Data([1]), type: name)
                }
            }
            #expect(throws: DatabaseError.self) {
                try receive(in: database) { (context: Database.Context) -> Void in
                    try context.insert(failure: .recordTooLarge, uploaded: row, type: name)
                }
            }
        }
    }

    @Test func aRowInSyncTakesTheServersVersion() throws {
        let database: Database = try synced()
        try database.register(Tally.self)
        var server: Tally = original
        server.title = "Server"
        try download(server, tag: 2, in: database)
        let row: Database.Row = try #require(try stored(in: database))
        #expect(try row.theirs == encoded(server))
        #expect(row.tag == Data([2]) && row.ours == nil && row.base == nil)
        // The type is registered, so the download is validated as it is written.
        #expect(row.schema == (try Database.schema(for: Tally.self).id))
        // Unregistered, a new value is unknown until its type is registered again.
        forget(in: database)
        server.title = "Later"
        try download(server, tag: 3, in: database)
        #expect(try stored(in: database)?.schema == nil)
    }

    @Test func theSameVersionAgainKeepsItsSchema() throws {
        let database: Database = try synced()
        try database.register(Tally.self)
        try download(original, tag: 2, in: database)
        let row: Database.Row = try #require(try stored(in: database))
        #expect(row.tag == Data([2]))
        #expect(row.schema == (try Database.schema(for: Tally.self).id))
    }

    @Test func anEditHereWaitsToMerge() throws {
        let database: Database = try synced()
        var local: Tally = original
        local.title = "Ours"
        try edit(local, in: database)
        // A new launch: the type is not registered, so the download cannot merge.
        forget(in: database)
        var server: Tally = original
        server.views.rawValue = 4
        try download(server, tag: 2, in: database)
        let row: Database.Row = try #require(try stored(in: database))
        // Nothing merged yet: each side as it was, and the version the edit was made from.
        #expect(try row.ours == encoded(local))
        #expect(try row.theirs == encoded(server))
        #expect(try row.base == encoded(original))
        #expect(row.needsMerge && row.tag == Data([2]))
    }

    @Test func aSecondDownloadKeepsTheFirstBase() throws {
        let database: Database = try synced()
        var local: Tally = original
        local.title = "Ours"
        try edit(local, in: database)
        // A new launch: the type is not registered, so the download cannot merge.
        forget(in: database)
        var server: Tally = original
        server.views.rawValue = 4
        try download(server, tag: 2, in: database)
        server.views.rawValue = 5
        try download(server, tag: 3, in: database)
        let row: Database.Row = try #require(try stored(in: database))
        #expect(try row.base == encoded(original))
        #expect(try row.theirs == encoded(server))
        // The server going back to the version the edit was made from leaves nothing to merge.
        try download(original, tag: 4, in: database)
        let back: Database.Row = try #require(try stored(in: database))
        #expect(back.base == nil && back.needsUpload)
        #expect(try back.ours == encoded(local))
    }

    @Test func theSameChangeOnBothSidesIsInSync() throws {
        let database: Database = try synced()
        var both: Tally = original
        both.title = "Both"
        try edit(both, in: database)
        try download(both, tag: 2, in: database)
        let row: Database.Row = try #require(try stored(in: database))
        #expect(row.ours == nil && row.base == nil && !row.needsUpload)
        #expect(try row.theirs == encoded(both))
    }

    @Test func aRowCreatedHereAndOnTheServerMergesFromNothing() throws {
        let database: Database = try Database()
        var local: Tally = original
        local.title = "Ours"
        try edit(local, in: database)
        forget(in: database)
        try download(original, tag: 1, in: database)
        let row: Database.Row = try #require(try stored(in: database))
        #expect(row.base == Database.Row.tombstone)
        #expect(row.status == .inserted)
        // A read merges two ways in memory, the edit here winning the conflict, and writes nothing.
        #expect(try fetch(in: database) == local)
        #expect(try stored(in: database)?.needsMerge == true)
        // Registering the type makes the same merge on disk.
        try database.register(Tally.self)
        let merged: Database.Row = try #require(try stored(in: database))
        #expect(!merged.needsMerge && merged.needsUpload && merged.tag == Data([1]))
    }

    @Test func aServerDeletionRemovesARowWithNoEditHere() throws {
        let database: Database = try synced()
        try download(nil, tag: 2, in: database)
        #expect(try stored(in: database) == nil)
    }

    @Test func aServerDeletionOfARowDeletedHereRemovesIt() throws {
        let database: Database = try synced()
        try delete(in: database)
        #expect(try stored(in: database)?.ours == Database.Row.tombstone)
        try download(nil, tag: 2, in: database)
        #expect(try stored(in: database) == nil)
    }

    @Test func aServerDeletionOfARowNeverSeenDoesNothing() throws {
        let database: Database = try Database()
        try download(nil, tag: 1, in: database)
        #expect(try stored(in: database) == nil)
    }

    @Test func aServerDeletionUnderAnEditIsStampedAsItDownloads() throws {
        let database: Database = try synced()
        var local: Tally = original
        local.title = "Ours"
        try edit(local, in: database)
        try download(nil, tag: 2, in: database)
        let row: Database.Row = try #require(try stored(in: database))
        #expect(row.theirs == nil && row.needsMerge && row.failure == .deletedOnServer)
        // The app still reads its edit, and the row says why it cannot upload.
        #expect(try fetch(in: database) == local)
        #expect(try stored(in: database) == row)
        #expect(try pending(in: database).isEmpty)

        // Inserting again settles it as the app chose: restored, and waiting to upload.
        local.title = "Restored"
        try edit(local, in: database)
        let restored: Database.Row = try #require(try stored(in: database))
        #expect(restored.failure == nil && !restored.needsMerge && restored.needsUpload)
        #expect(try fetch(in: database) == local)
        #expect(try pending(in: database).map { $0.row.id } == [key])
    }

    @Test func deletingAgainOverALocalMergeConflictDeletes() throws {
        let database: Database = try synced()
        try delete(in: database)
        var server: Tally = original
        server.title = "Server"
        try download(server, tag: 2, in: database)
        #expect(try stored(in: database)?.failure == .localMergeConflict)
        // The app deletes again: the deletion wins, and waits to upload over the server's version.
        try delete(in: database)
        let row: Database.Row = try #require(try stored(in: database))
        #expect(row.ours == Database.Row.tombstone && row.base == nil && row.failure == nil)
        #expect(try row.theirs == encoded(server) && row.tag == Data([2]))
        #expect(try pending(in: database).map { $0.row.id } == [key])
    }

    @Test func insertingTheSameValueOverAServerDeletionRestoresIt() throws {
        let database: Database = try synced()
        var local: Tally = original
        local.title = "Ours"
        try edit(local, in: database)
        try download(nil, tag: 2, in: database)
        #expect(try stored(in: database)?.failure == .deletedOnServer)
        // The app writes its unchanged edit again: restored, and waiting to upload.
        try edit(local, in: database)
        let row: Database.Row = try #require(try stored(in: database))
        #expect(row.base == nil && row.failure == nil && row.theirs == nil)
        #expect(try row.ours == encoded(local))
        #expect(try pending(in: database).map { $0.row.id } == [key])
    }

    @Test func aNewServerVersionClearsAFailure() throws {
        let database: Database = try synced()
        var edited: Tally = original
        edited.title = "Refused"
        try edit(edited, in: database)
        let sent: Database.Row = try #require(try pending(in: database).first?.row)
        try receive(in: database) { (context: Database.Context) -> Void in
            try context.insert(failure: .permissionDenied, uploaded: sent, type: table)
        }
        #expect(try stored(in: database)?.failure == .permissionDenied)
        var server: Tally = original
        server.title = "Server"
        try download(server, tag: 2, in: database)
        #expect(try stored(in: database)?.failure == nil)
    }

    // MARK: Merging

    @Test func aDownloadMergesByTheTypesOwnRules() throws {
        let database: Database = try synced()
        var local: Tally = original
        local.title = "Ours"
        local.views.rawValue = 5
        try edit(local, in: database)
        var server: Tally = original
        server.views.rawValue = 4
        try download(server, tag: 2, in: database)
        // 3 → 5 here and 3 → 4 there: both increments count.
        let merged: Tally = try #require(try fetch(in: database))
        #expect(merged == Tally(id: 1, title: "Ours", views: Tally.Views(rawValue: 6)))
        let row: Database.Row = try #require(try stored(in: database))
        #expect(try row.ours == encoded(merged))
        #expect(try row.theirs == encoded(server))
        #expect(!row.needsMerge && row.needsUpload && row.failure == nil && row.tag == Data([2]))
    }

    @Test func settlingTakesTheServersVersionWhenNothingChangedHere() throws {
        let database: Database = try Database()
        var server: Tally = original
        server.title = "Server"
        // `ours` still the version it was made from, as no write here leaves it.
        let row: Database.Row = Database.Row(
            id: key, schema: nil, modified: Date(),
            ours: try encoded(original), theirs: try encoded(server), base: try encoded(original), tag: Data([2])
        )
        try database.insert(row, into: table)
        let before: Database.Row? = try stored(in: database)
        // Read as the server's version, settled in memory only.
        #expect(try fetch(in: database) == server)
        #expect(try stored(in: database) == before)
        try database.register(Tally.self)
        let settled: Database.Row = try #require(try stored(in: database))
        #expect(settled.ours == nil && settled.base == nil && !settled.needsUpload)
    }

    @Test func aDeletionHereAgainstAnEditThereIsStamped() throws {
        let database: Database = try synced()
        try delete(in: database)
        var server: Tally = original
        server.title = "Server"
        try download(server, tag: 2, in: database)
        #expect(try fetch(in: database) == nil)
        let row: Database.Row = try #require(try stored(in: database))
        #expect(row.failure == .localMergeConflict)
        // Left as it was, for the app to resolve.
        #expect(row.ours == Database.Row.tombstone && row.needsMerge)
    }

    @Test func aMergeTheTypeCannotReadIsStamped() throws {
        let database: Database = try Database()
        var local: Tally = original
        local.title = "Ours"
        // The server wrote a count the app cannot read.
        let server: Data = try JSONBEncoder().encode(try JSONRepresentation(parsing: #"{"id":1,"title":"Title","views":"many"}"#))
        let row: Database.Row = Database.Row(
            id: key, schema: nil, modified: Date(),
            ours: try encoded(local), theirs: server, base: try encoded(original), tag: Data([2])
        )
        try database.insert(row, into: table)
        // The edit here still reads, and registering stamps why it waits.
        #expect(try fetch(in: database) == local)
        try database.register(Tally.self)
        #expect(try stored(in: database)?.failure == .schemaMismatch)
        #expect(try fetch(in: database) == local)
        #expect(try stored(in: database)?.failure == .schemaMismatch)
    }

    // MARK: Uploads

    @Test func pendingListsChangesOldestFirst() throws {
        let database: Database = try Database()
        func row(_ id: Int, at seconds: TimeInterval) throws -> Database.Row {
            var row: Database.Row = try Database.Row(Tally(id: id, title: "\(id)", views: Tally.Views(rawValue: 0)))
            row.modified = Date(timeIntervalSince1970: seconds)
            return row
        }
        try database.insert(try row(1, at: 30), into: table)
        try database.insert(try row(2, at: 10), into: table)
        try database.insert(try row(3, at: 20), into: "Label")
        // In sync: nothing to upload.
        try database.insert(try Database.Row(synced: Tally(id: 4, title: "4", views: Tally.Views(rawValue: 0)), tag: Data([1])), into: table)
        // Stuck: skipped until the app resolves it.
        var stuck: Database.Row = try row(5, at: 0)
        stuck.failure = .recordTooLarge
        try database.insert(stuck, into: table)

        #expect(try pending(in: database).map { $0.row.id } == [.number("2"), .number("3"), .number("1")])
        #expect(try pending(in: database).map { $0.type } == [table, "Label", table])
        #expect(try pending(limit: 2, in: database).map { $0.row.id } == [.number("2"), .number("3")])
        #expect(try pending(type: "Label", in: database).map { $0.row.id } == [.number("3")])
        #expect(try pending(type: "Missing", in: database).isEmpty)
    }

    @Test func aRegisteredTypeMergesAsItDownloads() throws {
        let database: Database = try synced()
        var local: Tally = original
        local.views.rawValue = 5
        try edit(local, in: database)
        var server: Tally = original
        server.views.rawValue = 4
        try download(server, tag: 2, in: database)
        #expect(try #require(try stored(in: database)).needsMerge == false)
        let found: [(type: String, row: Database.Row)] = try pending(in: database)
        #expect(found.count == 1)
        let merged: Tally = try #require(try found.first?.row.decode(Tally.self))
        #expect(merged.views.rawValue == 6)
        #expect(try stored(in: database) == found.first?.row)
    }

    @Test func pendingSkipsMergesOfUnregisteredTypes() throws {
        let database: Database = try Database()
        // Whole milliseconds, as stored, so the row reads back equal.
        let row: Database.Row = Database.Row(
            id: key, schema: nil, modified: Date(timeIntervalSince1970: 1),
            ours: try encoded(["id": 1, "n": 2]), theirs: try encoded(["id": 1, "n": 3]), base: try encoded(["id": 1, "n": 1]),
            tag: Data([2])
        )
        try database.insert(row, into: "Unregistered")
        #expect(try pending(in: database).isEmpty)
        #expect(try database.fetch(id: key, in: "Unregistered") == row)
    }

    @Test func pendingSkipsAFailedMerge() throws {
        let database: Database = try synced()
        try delete(in: database)
        var server: Tally = original
        server.title = "Server"
        try download(server, tag: 2, in: database)
        #expect(try pending(in: database).isEmpty)
        #expect(try stored(in: database)?.failure == .localMergeConflict)
    }

    @Test func aConfirmedUploadIsInSync() throws {
        let database: Database = try Database()
        try edit(original, in: database)
        let sent: Database.Row = try #require(try pending(in: database).first?.row)
        #expect(sent.tag == nil)
        try receive(in: database) { (context: Database.Context) -> Void in
            try context.insert(uploaded: sent, tag: Data([1]), type: table)
        }
        let row: Database.Row = try #require(try stored(in: database))
        #expect(row.ours == nil && row.base == nil && row.tag == Data([1]))
        #expect(try row.theirs == encoded(original))
        #expect(try pending(in: database).isEmpty)
    }

    @Test func anEditDuringAnUploadStaysPending() throws {
        let database: Database = try Database()
        try edit(original, in: database)
        let sent: Database.Row = try #require(try pending(in: database).first?.row)
        var later: Tally = original
        later.title = "Later"
        try edit(later, in: database)
        try receive(in: database) { (context: Database.Context) -> Void in
            try context.insert(uploaded: sent, tag: Data([1]), type: table)
        }
        let row: Database.Row = try #require(try stored(in: database))
        #expect(try row.theirs == encoded(original))
        #expect(try row.ours == encoded(later))
        #expect(row.tag == Data([1]) && row.needsUpload)
    }

    @Test func aConfirmedDeletionRemovesTheRow() throws {
        let database: Database = try synced()
        try delete(in: database)
        let sent: Database.Row = try #require(try pending(in: database).first?.row)
        #expect(try sent.json == nil)
        try receive(in: database) { (context: Database.Context) -> Void in
            try context.insert(uploaded: sent, tag: Data([2]), type: table)
        }
        #expect(try stored(in: database) == nil)
    }

    @Test func aFailureStopsTheUpload() throws {
        let database: Database = try Database()
        try edit(original, in: database)
        let sent: Database.Row = try #require(try pending(in: database).first?.row)
        let missing: Database.Row.Upload = Database.Row.Upload(key: UUID(), tag: nil, creates: true, sent: Database.Row.tombstone)
        try receive(in: database) { (context: Database.Context) -> Void in
            try context.insert(failure: .recordTooLarge, uploaded: sent, type: table)
            // A row that is not there is left alone.
            try context.insert(failure: .recordTooLarge, uploaded: Database.Row(id: .number("2"), schema: nil, modified: Date(), upload: missing), type: table)
        }
        #expect(try stored(in: database)?.failure == .recordTooLarge)
        #expect(try database.fetch(id: .number("2"), in: table) == nil)
        #expect(try pending(in: database).isEmpty)
        // Writing the value again clears it.
        var edited: Tally = original
        edited.title = "Smaller"
        try edit(edited, in: database)
        #expect(try pending(in: database).count == 1)
    }

    // MARK: Tokens

    /// The token kept for `zone`.
    func token(in zone: String?, in database: Database) throws -> Data? {
        try Database.Context(database).fetchToken(zone: zone)
    }

    @Test func tokensAreKeptPerZone() throws {
        let database: Database = try Database()
        // None yet: the table does not even exist.
        #expect(try token(in: nil, in: database) == nil)
        try receive(in: database) { (context: Database.Context) -> Void in
            context.insert(token: Data([1]), zone: "Notes")
            context.insert(token: Data([2]))
        }
        #expect(try token(in: "Notes", in: database) == Data([1]))
        #expect(try token(in: nil, in: database) == Data([2]))
        #expect(try token(in: "", in: database) == Data([2]))
        #expect(try token(in: "Other", in: database) == nil)
        // A newer token replaces the older, and nil forgets it.
        try receive(in: database) { (context: Database.Context) -> Void in
            context.insert(token: Data([3]), zone: "Notes")
            context.insert(token: nil)
        }
        #expect(try token(in: "Notes", in: database) == Data([3]))
        #expect(try token(in: nil, in: database) == nil)
    }

    @Test func aTokenCommitsAndRollsBackWithItsBatch() throws {
        struct Abandon: Error {}
        let database: Database = try Database()
        #expect(throws: Abandon.self) {
            try receive(in: database) { (context: Database.Context) -> Void in
                try context.insert(json: try json(original), id: key, tag: Data([1]), type: table)
                context.insert(token: Data([1]), zone: "Notes")
                throw Abandon()
            }
        }
        #expect(try stored(in: database) == nil)
        #expect(try token(in: "Notes", in: database) == nil)
        try receive(in: database) { (context: Database.Context) -> Void in
            try context.insert(json: try json(original), id: key, tag: Data([1]), type: table)
            context.insert(token: Data([1]), zone: "Notes")
        }
        #expect(try stored(in: database) != nil)
        #expect(try token(in: "Notes", in: database) == Data([1]))
    }

    @Test func theTokensTableIsNotATypesTable() throws {
        let database: Database = try Database()
        try edit(original, in: database)
        try receive(in: database) { (context: Database.Context) -> Void in context.insert(token: Data([1])) }
        // Listing every table to upload skips it, and no server record can name it.
        #expect(try pending(in: database).count == 1)
        #expect(throws: DatabaseError.self) {
            try receive(in: database) { (context: Database.Context) -> Void in
                try context.insert(json: "{}", id: key, tag: Data([1]), type: "_tokens")
            }
        }
    }

    // MARK: Transaction rules

    @Test func aCaughtErrorKeepsTheRestOfTheTransaction() throws {
        let database: Database = try Database()
        var second: Tally = original
        second.id = 2
        try receive(in: database) { (context: Database.Context) -> Void in
            try context.insert(json: try json(original), id: key, tag: Data([1]), type: table)
            // One bad record throws having written nothing, so a sync can skip it and keep the batch.
            do {
                try context.insert(json: #"{"id":"#, id: .number("3"), tag: Data([1]), type: table)
            } catch {}
            try context.insert(json: try json(second), id: .number("2"), tag: Data([1]), type: table)
        }
        #expect(try stored(in: database) != nil)
        #expect(try database.fetch(id: .number("2"), in: table) != nil)
        #expect(try database.fetch(id: .number("3"), in: table) == nil)
    }

    @Test func savingToAClosedDatabaseThrowsADatabaseError() throws {
        let database: Database = try synced()
        database.mainContext.insert(original)
        try database.close()
        #expect(throws: DatabaseError.self) { try database.mainContext.save() }
    }

    @Test func jsonIsCompactText() throws {
        let row: Database.Row = try Database.Row(original)
        #expect(try row.json == #"{"id":1,"title":"Title","views":3}"#)
    }
}

// MARK: Identity regressions (SQL-003)

extension SyncTests {
    private struct ComputedRecord: Codable, Identifiable {
        enum CodingKeys: String, CodingKey { case key = "remote_key" }
        let key: String
        var id: String { "record-" + key }
    }

    /// SQL-003: a record's id is the decoded model's own, computed through its coding keys, not a guess at a path.
    @Test func identityUsesTheDecodedProperty() throws {
        let database: Database = try Database()
        let context: Database.Context = database.mainContext
        let table: String = Database.tableName(for: ComputedRecord.self)
        try database.register(ComputedRecord.self)
        for key: String in ["record-a", "record-b"] {
            try context.insert(json: #"{"remote_key":"a"}"#, id: .string(key), tag: Data([1]), type: table)
        }
        try context.save()
        #expect(try context.fetch(ComputedRecord.self).map(\.id) == ["record-a"])
        #expect(try database.fetch(id: .string("record-b"), in: table)?.failure == .schemaMismatch)
    }
}
