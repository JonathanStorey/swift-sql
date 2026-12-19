#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
@testable import SQL
import Synchronization
import Versioning

/// A private in-memory SQLite connection: the referee for the JSONB tests and the baseline for the benchmarks.
final class SQLite {
    private let connection: OpaquePointer
    private let check: OpaquePointer
    private let convert: OpaquePointer
    private let render: OpaquePointer

    init() {
        var handle: OpaquePointer? = nil
        precondition(sqlite3_open(":memory:", &handle) == SQLITE_OK)
        connection = handle!
        var statement: OpaquePointer? = nil
        // json_valid flag 8: the blob is strictly conforming JSONB.
        precondition(sqlite3_prepare_v2(connection, "SELECT json_valid(?1, 8), json(?1)", -1, &statement, nil) == SQLITE_OK)
        check = statement!
        precondition(sqlite3_prepare_v2(connection, "SELECT jsonb(?1)", -1, &statement, nil) == SQLITE_OK)
        convert = statement!
        precondition(sqlite3_prepare_v2(connection, "SELECT json(?1)", -1, &statement, nil) == SQLITE_OK)
        render = statement!
    }

    deinit {
        sqlite3_finalize(check)
        sqlite3_finalize(convert)
        sqlite3_finalize(render)
        sqlite3_close(connection)
    }

    /// The SQLite version as a number, such as 3045001.
    static var version: Int32 { sqlite3_libversion_number() }

    /// Whether SQLite accepts `blob` as strictly valid JSONB, and the JSON text it renders it as.
    func inspect(_ blob: Data) -> (isValid: Bool, json: String?) {
        defer { sqlite3_reset(check) }
        // Bound without a copy, so the statement runs while the bytes are still borrowed.
        return blob.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> (isValid: Bool, json: String?) in
            _ = sqlite3_bind_blob(check, 1, buffer.baseAddress, Int32(buffer.count), nil)
            guard sqlite3_step(check) == SQLITE_ROW else { return (false, nil) }
            let isValid: Bool = sqlite3_column_int(check, 0) == 1
            let json: String? = sqlite3_column_text(check, 1).map { (text: UnsafePointer<UInt8>) -> String in String(cString: text) }
            return (isValid, json)
        }
    }

    /// SQLite's own conversion of JSON text to JSONB: `jsonb(?)`. Returns the blob's size.
    @discardableResult
    func jsonb(_ text: Data) -> Int {
        defer { sqlite3_reset(convert) }
        return text.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Int in
            _ = sqlite3_bind_text(convert, 1, buffer.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(buffer.count), nil)
            precondition(sqlite3_step(convert) == SQLITE_ROW)
            return Int(sqlite3_column_bytes(convert, 0))
        }
    }

    /// SQLite's own JSONB for JSON or JSON5 text: `jsonb(?)`, including its escaped-text and JSON5 element types.
    func jsonb(_ json: String) -> Data {
        defer { sqlite3_reset(convert) }
        return json.withCString { (text: UnsafePointer<CChar>) -> Data in
            _ = sqlite3_bind_text(convert, 1, text, -1, nil)
            precondition(sqlite3_step(convert) == SQLITE_ROW, "SQLite rejected \(json)")
            let size: Int = Int(sqlite3_column_bytes(convert, 0))
            guard let blob: UnsafeRawPointer = sqlite3_column_blob(convert, 0) else { return Data() }
            return Data(bytes: blob, count: size)
        }
    }

    /// SQLite's rendering of JSONB as JSON text: `json(?)`, the text route back to `JSONDecoder`.
    func json(_ blob: Data) -> Data {
        defer { sqlite3_reset(render) }
        return blob.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Data in
            _ = sqlite3_bind_blob(render, 1, buffer.baseAddress, Int32(buffer.count), nil)
            precondition(sqlite3_step(render) == SQLITE_ROW)
            let size: Int = Int(sqlite3_column_bytes(render, 0))
            guard let text: UnsafePointer<UInt8> = sqlite3_column_text(render, 0) else { return Data() }
            return Data(bytes: text, count: size)
        }
    }
}

extension Database {
    /// Writes `row` to `table` in one hold of the lock: a shortcut for tests that set up a stored row.
    func insert(_ row: Row, into table: String) throws {
        try connection.withLock { (connection: inout Connection) throws -> Void in try connection.insert(row, into: table) }
    }
}

extension Database.Row {
    /// A row in sync with the server: `value` as the server's version, as of `tag`, with no change of its own.
    init<T: Codable & Identifiable>(synced value: T, tag: Data) throws where T.ID: Codable {
        self = try Database.Row(value)
        theirs = ours
        ours = nil
        self.tag = tag
    }
}

extension Database.Connection {
    /// Writes `value` as an app's edit, by the merge a context's save makes: a draft that checked out exactly what is
    /// stored, as the lock is held. The tests' stand-in for the typed insert, until contexts save again.
    mutating func write<T: Codable & Identifiable & SendableMetatype>(_ value: T) throws where T.ID: Encodable {
        let schema: Database.Schema = try schema(for: T.self)
        var draft: Database.Row = Database.Row(id: try Database.Row.ID(id: value.id), schema: schema.id, modified: Date(), ours: try JSONBEncoder().encode(value))
        let stored: Database.Row? = try fetch(id: draft.id, in: schema.table)
        draft.theirs = stored?.value
        try merge(draft, over: stored, into: schema.table, using: schema)
    }

    /// Deletes the value of `type` with `id` as an app's edit, a tombstone merged as ``write(_:)`` merges a value.
    mutating func erase<T: Codable & Identifiable & SendableMetatype>(_ type: T.Type, id: T.ID) throws where T.ID: Encodable {
        let schema: Database.Schema = try schema(for: type)
        var tombstone: Database.Row = Database.Row(id: try Database.Row.ID(id: id), schema: schema.id, modified: Date(), ours: Database.Row.tombstone)
        let stored: Database.Row? = try fetch(id: tombstone.id, in: schema.table)
        tombstone.theirs = stored?.value
        try merge(tombstone, over: stored, into: schema.table, using: schema)
    }

    /// The value of `type` with `id`, its row settled by ``Database/Row/reconcile(as:using:)`` and written when that
    /// changed it. The tests' stand-in for the typed fetch, until contexts read again.
    mutating func read<T: Codable & Identifiable & SendableMetatype>(_ type: T.Type, id: T.ID) throws -> T? where T.ID: Encodable {
        let schema: Database.Schema = try schema(for: type)
        guard let stored: Database.Row = try fetch(id: try Database.Row.ID(id: id), in: schema.table) else { return nil }
        var settled: Database.Row = stored
        let value: T? = settled.reconcile(as: type, using: schema)
        guard settled != stored else { return value }
        // A merge of two deletions leaves nothing to keep.
        if settled.ours == nil && settled.theirs == nil { _ = try remove(id: settled.id, from: schema.table) }
        else { try insert(settled, into: schema.table) }
        return value
    }
}
