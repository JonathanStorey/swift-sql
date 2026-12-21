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
    /// Writes `row` to `table` in a transaction of its own: a shortcut for tests that set up a stored row.
    func insert(_ row: Row, into table: String) throws {
        try transaction { (connection: inout Connection) throws -> Void in try connection.insert(row, into: table) }
    }

    /// The row with `id` in `table` as stored, or nil when there is none: how tests look under a context, which
    /// only ever shows values. A missing table means no rows rather than an error.
    func fetch(id: Row.ID, in table: String) throws -> Row? {
        try connection.withLock { (connection: inout Connection) throws -> Row? in try connection.fetch(id: id, in: table) }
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

extension Database {
    /// Commits an empty transaction, as any save does, so the indexes fetches asked for twice are built.
    func commit() throws {
        try transaction { (_: inout Database.Connection) -> Void in }
    }
}

extension Database.Connection {
    /// Every row of `table`, in no set order, for a test to look at what a connection stores. A missing table means no
    /// rows.
    mutating func fetch(in table: String) throws -> [Database.Row] {
        var rows: [Database.Row] = []
        try forEachRow(in: table) { (row: Database.Row) -> Void in rows.append(row) }
        return rows
    }
}
