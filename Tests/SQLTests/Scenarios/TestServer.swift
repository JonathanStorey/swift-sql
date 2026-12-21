import Foundation
@testable import SQL
import Synchronization
import Versioning

/// A note, the value every scenario syncs: text that merges key by key, and a count of likes that merges by adding
/// both sides' changes, as a `Mergeable` type of its own.
struct Note: Codable, Equatable, Identifiable, Sendable {
    /// A count that merges by adding each side's change since the base, so likes on two devices both count.
    struct Likes: RawRepresentable, Codable, Equatable, Sendable, Mergeable {
        var rawValue: Int

        func merging(with theirs: Likes, from base: Likes) throws(MergeConflict) -> Likes {
            try merging(with: theirs, from: base, using: .rawValue(.sum()))
        }
    }

    var id: String
    var title: String
    var body: String
    var likes: Likes

    init(id: String, title: String, body: String = "", likes: Int = 0) {
        self.id = id
        self.title = title
        self.body = body
        self.likes = Likes(rawValue: likes)
    }
}

/// A server for scenarios, kept in memory: the record store and change feed that every ``TestDevice`` made with it
/// syncs through, as CloudKit or an HTTP service would serve them.
///
///     let server: TestServer = TestServer()
///     let phone: TestDevice = try TestDevice(server)
///     let mac: TestDevice = try TestDevice(server)
///     try phone.insert(Note(id: "n1", title: "Groceries"))
///     try phone.sync()
///     try mac.sync()   // the mac now has the note
///
/// It behaves as a real service does: each record has a version, and its tag names it; a save is accepted only when
/// it names the live version, or none for a new record, so a device that missed a change must fetch and merge it
/// first; a save sent again under a key it already saved is answered as before; and the feed hands each device every change since its token, its own uploads included. A deleted record
/// stays in the feed, with no JSON, so devices hear of it. Tests can also write as another device or app version
/// would, with ``write(_:id:type:)``, and refuse a save with ``refuseNextSave(of:with:type:)``.
final class TestServer: Sendable {
    /// The record type, and table, of ``Note``.
    static let table: String = Database.tableName(for: Note.self)

    /// A record's address: its type, as a table name, and its id.
    struct Key: Hashable, Sendable {
        var type: String
        var id: Database.Row.ID
    }

    /// One record as the server keeps it.
    struct Record: Sendable {
        /// The record's JSON, or nil once deleted.
        var json: String?
        /// How many times the record was saved; its tag is this number as text.
        var version: Int
        /// The record's place in the change feed.
        var sequence: Int
    }

    /// The server's answer to one save.
    enum Response: Sendable {
        /// Saved, as the version `tag` names.
        case saved(tag: Data)
        /// The save named a version that is no longer the live one: the device fetches, merges, and sends again.
        case conflict
        /// Refused for good, until the device changes the record.
        case refused(Database.Failure)
    }

    /// Everything the server holds.
    struct State: Sendable {
        var records: [Key: Record] = [:]
        /// The last change's place in the feed, which is also the token a device holds after fetching it.
        var sequence: Int = 0
        /// Saves to refuse, once each.
        var refusals: [Key: Database.Failure] = [:]
        /// How many saves the server accepted, so a scenario can tell that a sync sent nothing.
        var saves: Int = 0
        /// The tag of the version each accepted save's key made, so a save sent again is answered as it was.
        var saved: [UUID: Data] = [:]
    }

    let state: Mutex<State> = Mutex(State())

    /// The tag of `version`, as the device stores it.
    static func tag(_ version: Int) -> Data { Data(String(version).utf8) }

    /// The version a tag names.
    static func version(_ tag: Data) -> Int { Int(String(decoding: tag, as: UTF8.self)) ?? 0 }

    // MARK: What a device calls

    /// Every change after `token`, oldest first, and the token that follows them.
    func changes(since token: Int) -> (changes: [(key: Key, record: Record)], token: Int) {
        state.withLock { (state: inout State) -> (changes: [(key: Key, record: Record)], token: Int) in
            var changes: [(key: Key, record: Record)] = []
            for (key, record) in state.records where record.sequence > token { changes.append((key: key, record: record)) }
            changes.sort { $0.record.sequence < $1.record.sequence }
            return (changes: changes, token: state.sequence)
        }
    }

    /// Saves `json`, or deletes the record for nil, when `tag` names its live version, or is nil for a record the
    /// server does not have or has deleted. A save under a `key` already saved is answered with the tag that save
    /// made, saving nothing again, as a service keeps an idempotency key.
    func save(type: String, id: Database.Row.ID, json: String?, expecting tag: Data?, key upload: UUID) -> Response {
        state.withLock { (state: inout State) -> Response in
            if let saved: Data = state.saved[upload] { return .saved(tag: saved) }
            let key: Key = Key(type: type, id: id)
            if let failure: Database.Failure = state.refusals.removeValue(forKey: key) { return .refused(failure) }
            let current: Record? = state.records[key]
            // A deleted record has no live version: only a save as new may follow it.
            let live: Int? = current?.json == nil ? nil : current?.version
            guard tag.map(TestServer.version) == live else { return .conflict }
            state.sequence += 1
            state.saves += 1
            let version: Int = (current?.version ?? 0) + 1
            state.records[key] = Record(json: json, version: version, sequence: state.sequence)
            state.saved[upload] = TestServer.tag(version)
            return .saved(tag: TestServer.tag(version))
        }
    }

    // MARK: What a scenario injects

    /// Writes `json` as the record with `id`, or deletes it for nil, with no version check: another device, or
    /// another version of the app, saving first.
    func write(_ json: String?, id: String, type: String = TestServer.table) {
        state.withLock { (state: inout State) -> Void in
            let key: Key = Key(type: type, id: .string(id))
            state.sequence += 1
            let version: Int = (state.records[key]?.version ?? 0) + 1
            state.records[key] = Record(json: json, version: version, sequence: state.sequence)
        }
    }

    /// Refuses the next save of the record with `id`, as a service refuses one too large or not permitted.
    func refuseNextSave(of id: String, with failure: Database.Failure, type: String = TestServer.table) {
        state.withLock { (state: inout State) -> Void in state.refusals[Key(type: type, id: .string(id))] = failure }
    }

    // MARK: What a scenario checks

    /// The JSON of the record with `id`, or nil when the server does not have it or deleted it.
    func json(_ id: String, type: String = TestServer.table) -> String? {
        state.withLock { (state: inout State) -> String? in state.records[Key(type: type, id: .string(id))]?.json }
    }

    /// The note with `id` as the server holds it.
    func note(_ id: String) throws -> Note? {
        guard let json: String = json(id) else { return nil }
        return try JSONDecoder().decode(Note.self, from: Data(json.utf8))
    }

    /// How many saves the server has accepted.
    var saves: Int { state.withLock { (state: inout State) -> Int in state.saves } }

    /// The ids of every live note.
    var noteIDs: Set<String> {
        state.withLock { (state: inout State) -> Set<String> in
            var ids: Set<String> = []
            for (key, record) in state.records where key.type == TestServer.table && record.json != nil {
                if case .string(let id) = key.id { ids.insert(id) }
            }
            return ids
        }
    }
}
