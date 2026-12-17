#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Synchronization
import Versioning

extension Database {
    /// The table that holds values of `type`: its name as Swift writes it, without the module, so nested types
    /// keep their parent (`Order.Line`) and cannot collide.
    ///
    /// This is the one place table names come from.
    static func tableName<T>(for type: T.Type) -> String {
        let name: String = String(reflecting: type)
        guard let dot: String.Index = name.firstIndex(of: ".") else { return name }
        return String(name[name.index(after: dot)...])
    }

    /// Runs `sql`, one or more statements that return no rows.
    func execute(_ sql: String) throws {
        try connection.withLock { connection in
            guard let handle: OpaquePointer = connection.handle else { throw DatabaseError.closed }
            let code: Int32 = sqlite3_exec(handle, sql, nil, nil, nil)
            guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
        }
    }

    /// The row with `id` in `table`, or nil when there is none.
    ///
    /// A table is created by the first write of its type, so a missing table means no rows rather than an error.
    func row(id: Row.ID, in table: String) throws -> Row? {
        try connection.withLock { connection in
            try Database.row(id: id, in: table, on: &connection)
        }
    }

    /// Reads the row with `id` in `table`, lets `body` change it, and writes the result back, all in one hold of
    /// the lock, so no other caller can change the row in between.
    ///
    ///     try database.update(id: row.id, in: "Person") { (stored: inout Database.Row?) in stored = row }
    ///
    /// `body` receives nil when there is no row. Leaving a row in place writes it, creating the table the first
    /// time a type is written. Setting it to nil deletes the row. A tombstone is not a deletion: it is a row whose
    /// `value` is nil. Returns what `body` returns, so a caller can take something out under the same lock; it must
    /// be `Sendable`, as `Mutex.withLock(_:)` sends its result out of the lock.
    func update<R: Sendable>(id: Row.ID, in table: String, with body: (inout Row?) throws -> R) throws -> R {
        try connection.withLock { connection in
            try Database.update(id: id, in: table, on: &connection, with: body)
        }
    }

    /// ``update(id:in:with:)`` on a connection whose lock the caller already holds, as a transaction does for each
    /// of its rows.
    static func update<R>(
        id: Row.ID, in table: String, on connection: inout Connection, with body: (inout Row?) throws -> R
    ) throws -> R {
        let stored: Row? = try row(id: id, in: table, on: &connection)
        var changed: Row? = stored
        let result: R = try body(&changed)
        if let changed {
            precondition(changed.id == id, "update(id:in:with:) cannot change a row's id.")
            try write(changed, in: table, on: &connection)
        } else if stored != nil {
            // The table exists, as the row was read from it.
            guard let handle: OpaquePointer = connection.handle else { throw DatabaseError.closed }
            let statement: OpaquePointer = try Database.statement(#"DELETE FROM "\#(table)" WHERE id = ?1"#, in: &connection)
            defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
            let bound: Int32 = try bind(id, to: statement, at: 1)
            guard bound == SQLITE_OK else { throw DatabaseError(code: bound, handle: handle) }
            let stepped: Int32 = sqlite3_step(statement)
            guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
        }
        return result
    }

    /// ``row(id:in:)`` on a connection whose lock the caller already holds.
    static func row(id: Row.ID, in table: String, on connection: inout Connection) throws -> Row? {
        guard let handle: OpaquePointer = connection.handle else { throw DatabaseError.closed }
        let sql: String = #"SELECT schema, modified, failure, value, base, tag FROM "\#(table)" WHERE id = ?1"#
        let statement: OpaquePointer
        do { statement = try Database.statement(sql, in: &connection) }
        catch let error as DatabaseError where error.message.hasPrefix("no such table") { return nil }
        // Reset, not finalize: the statement is kept for the next call. Clearing frees the copied id.
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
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

    /// Writes every field of `row` to `table`, replacing the row with the same id, and creates the table the first
    /// time a type is written. Only ``update(id:in:on:with:)`` writes, so every write follows a read of the row.
    private static func write(_ row: Row, in table: String, on connection: inout Connection) throws {
        guard let handle: OpaquePointer = connection.handle else { throw DatabaseError.closed }
        let sql: String = #"""
            INSERT INTO "\#(table)" (id, schema, modified, failure, value, base, tag) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
            ON CONFLICT (id) DO UPDATE SET schema = excluded.schema, modified = excluded.modified,
                failure = excluded.failure, value = excluded.value, base = excluded.base, tag = excluded.tag
            """#
        let statement: OpaquePointer
        do { statement = try Database.statement(sql, in: &connection) }
        catch let error as DatabaseError where error.message.hasPrefix("no such table") {
            // One STRICT table per type. `id` is ANY so it keeps the JSON scalar's own type: an integer id stays
            // an integer. The partial index finds the rows waiting to upload without scanning the others.
            let create: String = #"""
                CREATE TABLE "\#(table)" (
                    id ANY PRIMARY KEY NOT NULL, schema BLOB, modified INTEGER NOT NULL,
                    failure TEXT, value BLOB, base BLOB, tag BLOB
                ) STRICT;
                CREATE INDEX "\#(table).pending" ON "\#(table)" (modified) WHERE tag IS NULL OR base IS NOT NULL;
                """#
            let created: Int32 = sqlite3_exec(handle, create, nil, nil, nil)
            guard created == SQLITE_OK else { throw DatabaseError(code: created, handle: handle) }
            statement = try Database.statement(sql, in: &connection)
        }
        // Reset, not finalize: the statement is kept for the next call. Clearing frees the copied blobs.
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }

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
        let stepped: Int32 = sqlite3_step(statement)
        guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
    }
}

extension Database {
    /// The compiled statement for `sql` on `connection`, compiled the first time and kept until the database closes.
    ///
    /// A failure, such as "no such table", is thrown and nothing is kept, so the next call compiles again.
    /// The caller resets the statement when done with it, and must never finalize it.
    static func statement(_ sql: String, in connection: inout Connection) throws -> OpaquePointer {
        if let kept: OpaquePointer = connection.statements[sql] { return kept }
        guard let handle: OpaquePointer = connection.handle else { throw DatabaseError.closed }
        var statement: OpaquePointer? = nil
        let code: Int32 = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else {
            sqlite3_finalize(statement)
            throw DatabaseError(code: code, handle: handle)
        }
        connection.statements[sql] = statement
        return statement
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
