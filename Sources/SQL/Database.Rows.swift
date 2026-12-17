#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Synchronization
import Versioning

extension Database {
    /// Runs `sql`, one or more statements that return no rows.
    func execute(_ sql: String) throws {
        try connection.withLock { handle in
            guard let handle else { throw DatabaseError.closed }
            let code: Int32 = sqlite3_exec(handle, sql, nil, nil, nil)
            guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
        }
    }

    /// The row with `id` in `table`, or nil when there is none.
    ///
    /// A table is created by the first write of its type, so a missing table means no rows rather than an error.
    func row(id: Row.ID, in table: String) throws -> Row? {
        try connection.withLock { handle in
            guard let handle else { throw DatabaseError.closed }
            var statement: OpaquePointer? = nil
            defer { sqlite3_finalize(statement) }
            let sql: String = #"SELECT schema, modified, failure, value, base, tag FROM "\#(table)" WHERE id = ?1"#
            let prepared: Int32 = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
            if prepared != SQLITE_OK {
                if String(cString: sqlite3_errmsg(handle)).hasPrefix("no such table") { return nil }
                throw DatabaseError(code: prepared, handle: handle)
            }
            let bound: Int32 = try bind(id, to: statement, at: 1)
            guard bound == SQLITE_OK else { throw DatabaseError(code: bound, handle: handle) }

            let stepped: Int32 = sqlite3_step(statement)
            if stepped == SQLITE_DONE { return nil }
            guard stepped == SQLITE_ROW else { throw DatabaseError(code: stepped, handle: handle) }
            // A schema is 16 bytes of `uuid_t`; anything else was not written here and is treated as unknown.
            let schema: UUID? = blob(statement, 0).flatMap { (bytes: Data) -> UUID? in
                bytes.count == 16 ? UUID(uuid: bytes.withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) }) : nil
            }
            let milliseconds: Int64 = sqlite3_column_int64(statement, 1)
            // A failure written by a newer version of the app, with a case this one lacks, reads as none.
            let failure: Failure? = sqlite3_column_text(statement, 2).flatMap { (text: UnsafePointer<UInt8>) -> Failure? in
                Failure(rawValue: String(cString: text))
            }
            return Row(
                id: id,
                schema: schema,
                modified: Date(timeIntervalSince1970: Double(milliseconds) / 1000),
                failure: failure,
                value: blob(statement, 3),
                base: blob(statement, 4),
                tag: blob(statement, 5)
            )
        }
    }

    /// Writes every field of `row` to `table`, replacing the row with the same id, and creates the table the first
    /// time a type is written.
    func write(_ row: Row, in table: String) throws {
        try connection.withLock { handle in
            guard let handle else { throw DatabaseError.closed }
            var statement: OpaquePointer? = nil
            defer { sqlite3_finalize(statement) }
            let sql: String = #"""
                INSERT INTO "\#(table)" (id, schema, modified, failure, value, base, tag) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
                ON CONFLICT (id) DO UPDATE SET schema = excluded.schema, modified = excluded.modified,
                    failure = excluded.failure, value = excluded.value, base = excluded.base, tag = excluded.tag
                """#
            var code: Int32 = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
            if code != SQLITE_OK, String(cString: sqlite3_errmsg(handle)).hasPrefix("no such table") {
                // One STRICT table per type. `id` is ANY so it keeps the JSON scalar's own type: an integer id stays
                // an integer. The partial index finds the rows waiting to upload without scanning the others.
                let create: String = #"""
                    CREATE TABLE "\#(table)" (
                        id ANY PRIMARY KEY NOT NULL, schema BLOB, modified INTEGER NOT NULL,
                        failure TEXT, value BLOB, base BLOB, tag BLOB
                    ) STRICT;
                    CREATE INDEX "\#(table).pending" ON "\#(table)" (modified) WHERE tag IS NULL OR base IS NOT NULL;
                    """#
                code = sqlite3_exec(handle, create, nil, nil, nil)
                guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
                code = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
            }
            guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }

            // Each bind returns SQLITE_OK or the first error, so they are checked together.
            let schema: Data? = row.schema.map { (schema: UUID) -> Data in withUnsafeBytes(of: schema.uuid) { Data($0) } }
            let milliseconds: Int64 = Int64((row.modified.timeIntervalSince1970 * 1000).rounded())
            let codes: [Int32] = [
                try bind(row.id, to: statement, at: 1),
                bind(schema, to: statement, at: 2),
                sqlite3_bind_int64(statement, 3, milliseconds),
                row.failure.map { (failure: Failure) -> Int32 in
                    sqlite3_bind_text(statement, 4, failure.rawValue, -1, transient)
                } ?? sqlite3_bind_null(statement, 4),
                bind(row.value, to: statement, at: 5),
                bind(row.base, to: statement, at: 6),
                bind(row.tag, to: statement, at: 7),
            ]
            if let failed: Int32 = codes.first(where: { $0 != SQLITE_OK }) {
                throw DatabaseError(code: failed, handle: handle)
            }
            code = sqlite3_step(statement)
            guard code == SQLITE_DONE else { throw DatabaseError(code: code, handle: handle) }
        }
    }
}

extension Database {
    /// Stores `schema` as a version of the type `table` holds, unless it is already stored.
    func write(_ schema: Schemas.Value, for table: String) throws {
        // Encoded before taking the lock.
        let id: Data = withUnsafeBytes(of: schema.id.uuid) { Data($0) }
        let json: Data = try JSONBEncoder().encode(schema.schema)
        let milliseconds: Int64 = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        try connection.withLock { handle in
            guard let handle else { throw DatabaseError.closed }
            var statement: OpaquePointer? = nil
            defer { sqlite3_finalize(statement) }
            let sql: String = #"INSERT OR IGNORE INTO "_schemas" (name, id, schema, added) VALUES (?1, ?2, ?3, ?4)"#
            var code: Int32 = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
            guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
            let codes: [Int32] = [
                sqlite3_bind_text(statement, 1, table, -1, transient),
                bind(id, to: statement, at: 2),
                bind(json, to: statement, at: 3),
                sqlite3_bind_int64(statement, 4, milliseconds),
            ]
            if let failed: Int32 = codes.first(where: { $0 != SQLITE_OK }) {
                throw DatabaseError(code: failed, handle: handle)
            }
            code = sqlite3_step(statement)
            guard code == SQLITE_DONE else { throw DatabaseError(code: code, handle: handle) }
        }
    }

    /// The stored schema with `id` for the type `table` holds, or nil when it was never stored here.
    func schema(id: UUID, in table: String) throws -> JSONSchema? {
        let json: Data? = try connection.withLock { handle in
            guard let handle else { throw DatabaseError.closed }
            var statement: OpaquePointer? = nil
            defer { sqlite3_finalize(statement) }
            let sql: String = #"SELECT schema FROM "_schemas" WHERE name = ?1 AND id = ?2"#
            let prepared: Int32 = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
            guard prepared == SQLITE_OK else { throw DatabaseError(code: prepared, handle: handle) }
            let codes: [Int32] = [
                sqlite3_bind_text(statement, 1, table, -1, transient),
                bind(withUnsafeBytes(of: id.uuid) { Data($0) }, to: statement, at: 2),
            ]
            if let failed: Int32 = codes.first(where: { $0 != SQLITE_OK }) {
                throw DatabaseError(code: failed, handle: handle)
            }
            let stepped: Int32 = sqlite3_step(statement)
            if stepped == SQLITE_DONE { return nil }
            guard stepped == SQLITE_ROW else { throw DatabaseError(code: stepped, handle: handle) }
            return blob(statement, 0)
        }
        // Decoded after the lock is released.
        return try json.map { (json: Data) -> JSONSchema in try JSONBDecoder().decode(JSONSchema.self, from: json) }
    }
}

extension DatabaseError {
    /// The error SQLite reported on `handle`, with its message.
    init(code: Int32, handle: OpaquePointer) {
        self.init(code: code, message: String(cString: sqlite3_errmsg(handle)))
    }

    /// The error for using a database after ``Database/close()``.
    static let closed: DatabaseError = DatabaseError(code: SQLITE_MISUSE, message: "The database is closed.")
}

/// Tells SQLite to copy bound text and blobs, as Swift may free or move them before the statement runs.
private var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }

/// Binds an id as its JSON scalar's own SQLite type: a string as TEXT, an integer as INTEGER, any other number as
/// REAL. A composite id (an object or array) binds as its JSONB.
private func bind(_ id: Database.Row.ID, to statement: OpaquePointer?, at index: Int32) throws -> Int32 {
    switch id {
    case .string(let text):
        return sqlite3_bind_text(statement, index, text, Int32(text.utf8.count), transient)
    case .number(let text):
        if let integer: Int64 = Int64(text) { return sqlite3_bind_int64(statement, index, integer) }
        if let real: Double = Double(text) { return sqlite3_bind_double(statement, index, real) }
        return sqlite3_bind_text(statement, index, text, Int32(text.utf8.count), transient)
    default:
        return bind(try JSONBEncoder().encode(id), to: statement, at: index)
    }
}

/// Binds a blob, or NULL for nil.
private func bind(_ data: Data?, to statement: OpaquePointer?, at index: Int32) -> Int32 {
    guard let data else { return sqlite3_bind_null(statement, index) }
    return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Int32 in
        // An empty buffer has no address, which SQLite would read as NULL; a zero-length blob is not NULL.
        guard let address: UnsafeRawPointer = bytes.baseAddress else { return sqlite3_bind_zeroblob(statement, index, 0) }
        return sqlite3_bind_blob(statement, index, address, Int32(bytes.count), transient)
    }
}

/// The blob in `column` of the current result row, or nil for NULL.
private func blob(_ statement: OpaquePointer?, _ column: Int32) -> Data? {
    guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
    let count: Int = Int(sqlite3_column_bytes(statement, column))
    guard let bytes: UnsafeRawPointer = sqlite3_column_blob(statement, column) else { return Data() }
    return Data(bytes: bytes, count: count)
}
