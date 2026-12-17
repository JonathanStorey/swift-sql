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

    /// Runs `body` inside one SQLite transaction, in one hold of the lock: BEGIN IMMEDIATE before it and COMMIT
    /// after it. If `body` throws, or the commit fails, the transaction rolls back and the error is rethrown.
    ///
    ///     try database.transaction { (connection: inout Database.Connection) in
    ///         let stored: Database.Row? = try connection.fetch(id: id, in: "Person")
    ///     }
    ///
    /// IMMEDIATE takes SQLite's write lock up front, so a transaction cannot fail halfway with SQLITE_BUSY when
    /// it first writes. `R` is `Sendable` because `Mutex.withLock(_:)` sends its result out of the lock.
    func transaction<R: Sendable>(_ body: (inout Connection) throws -> R) throws -> R {
        try connection.withLock { connection in
            guard let handle: OpaquePointer = connection.handle else { throw DatabaseError.closed }
            let began: Int32 = sqlite3_exec(handle, "BEGIN IMMEDIATE", nil, nil, nil)
            guard began == SQLITE_OK else { throw DatabaseError(code: began, handle: handle) }
            do {
                let result: R = try body(&connection)
                let committed: Int32 = sqlite3_exec(handle, "COMMIT", nil, nil, nil)
                guard committed == SQLITE_OK else { throw DatabaseError(code: committed, handle: handle) }
                return result
            } catch {
                // A failed COMMIT leaves the transaction open, so it rolls back too.
                sqlite3_exec(handle, "ROLLBACK", nil, nil, nil)
                // A table created inside the transaction is gone again, but a statement compiled against it would be
                // kept and fail on its next step instead of creating the table. Rolling back is rare, so every kept
                // statement is dropped and compiled again on next use.
                for statement: OpaquePointer in connection.statements.values { sqlite3_finalize(statement) }
                connection.statements = [:]
                throw error
            }
        }
    }

    /// The row with `id` in `table`, or nil when there is none.
    ///
    /// A table is created by the first write of its type, so a missing table means no rows rather than an error.
    func fetch(id: Row.ID, in table: String) throws -> Row? {
        try connection.withLock { connection in try connection.fetch(id: id, in: table) }
    }

    /// Writes every field of `row` to `table`, replacing the row with the same id.
    func insert(_ row: Row, into table: String) throws {
        try connection.withLock { connection in try connection.insert(row, into: table) }
    }

    /// Stores `schema`, whose id is `id`, for `table`, unless it is already stored there.
    func insert(_ schema: JSONSchema, id: UUID, for table: String) throws {
        try connection.withLock { connection in try connection.insert(schema, id: id, for: table) }
    }

    /// Every schema stored for `table`, keyed by id; empty when there are none.
    func fetch(schemasFor table: String) throws -> [UUID: JSONSchema] {
        try connection.withLock { connection in try connection.fetch(schemasFor: table) }
    }
}

extension Database.Connection {
    /// The row with `id` in `table`, or nil when there is none, on a connection whose lock the caller holds, as
    /// inside ``Database/transaction(_:)``. A missing table means no rows rather than an error.
    mutating func fetch(id: Database.Row.ID, in table: String) throws -> Database.Row? {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let sql: String = #"SELECT schema, modified, failure, value, base, tag FROM "\#(table)" WHERE id = ?1"#
        let statement: OpaquePointer
        do { statement = try self.statement(sql) }
        catch let error as DatabaseError where error.message.hasPrefix("no such table") { return nil }
        // Reset, not finalize: the statement is kept for the next call. Clearing frees the copied id.
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        let bound: Int32 = try bind(id, to: statement, at: 1)
        guard bound == SQLITE_OK else { throw DatabaseError(code: bound, handle: handle) }

        let stepped: Int32 = sqlite3_step(statement)
        if stepped == SQLITE_DONE { return nil }
        guard stepped == SQLITE_ROW else { throw DatabaseError(code: stepped, handle: handle) }
        return row(id, from: statement)
    }

    /// Writes every field of `row` to `table`, replacing the row with the same id: an upsert, as
    /// ``Database/Context/insert(_:)`` is. Creates the table the first time a type is written.
    mutating func insert(_ row: Database.Row, into table: String) throws {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let sql: String = #"""
            INSERT INTO "\#(table)" (id, schema, modified, failure, value, base, tag) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
            ON CONFLICT (id) DO UPDATE SET schema = excluded.schema, modified = excluded.modified,
                failure = excluded.failure, value = excluded.value, base = excluded.base, tag = excluded.tag
            """#
        let statement: OpaquePointer
        do { statement = try self.statement(sql) }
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
            statement = try self.statement(sql)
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
            row.failure.map { (failure: Database.Failure) -> Int32 in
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

    /// Removes the row with `id` from `table` and returns it, or returns nil when there is none, as
    /// `Dictionary.removeValue(forKey:)` does. A missing table means no rows rather than an error.
    ///
    /// This deletes the row itself. Deleting a model leaves a tombstone instead, a row whose `value` is nil, so the
    /// deletion can sync; removing is for rows that are finished with, such as saved drafts.
    mutating func remove(id: Database.Row.ID, from table: String) throws -> Database.Row? {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let sql: String = #"DELETE FROM "\#(table)" WHERE id = ?1 RETURNING schema, modified, failure, value, base, tag"#
        let statement: OpaquePointer
        do { statement = try self.statement(sql) }
        catch let error as DatabaseError where error.message.hasPrefix("no such table") { return nil }
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        let bound: Int32 = try bind(id, to: statement, at: 1)
        guard bound == SQLITE_OK else { throw DatabaseError(code: bound, handle: handle) }

        let stepped: Int32 = sqlite3_step(statement)
        if stepped == SQLITE_DONE { return nil }
        guard stepped == SQLITE_ROW else { throw DatabaseError(code: stepped, handle: handle) }
        let removed: Database.Row = row(id, from: statement)
        // Stepped to the end, so the statement is finished before it is reset.
        let finished: Int32 = sqlite3_step(statement)
        guard finished == SQLITE_DONE else { throw DatabaseError(code: finished, handle: handle) }
        return removed
    }

    /// Stores `schema`, whose id is `id`, for `table`, the table of the type it describes. A schema already stored for
    /// that table is left as it is, so storing is safe to repeat. Creates the `_schemas` table on first use.
    ///
    /// A table can hold rows of several schemas, as each version of the app writes its own, so every schema a table
    /// has used is kept. `id` is passed in because `JSONSchema.id` writes and hashes the whole schema to compute it.
    mutating func insert(_ schema: JSONSchema, id: UUID, for table: String) throws {
        let encoded: Data = try JSONBEncoder().encode(schema)
        let identifier: Data = withUnsafeBytes(of: id.uuid) { Data($0) }
        let milliseconds: Int64 = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let sql: String = #"""
            INSERT INTO "_schemas" (name, id, schema, added) VALUES (?1, ?2, ?3, ?4) ON CONFLICT (name, id) DO NOTHING
            """#
        let statement: OpaquePointer
        do { statement = try self.statement(sql) }
        catch let error as DatabaseError where error.message.hasPrefix("no such table") {
            // Keyed by table and id together: two types of one shape share an id but not a table.
            let create: String = #"""
                CREATE TABLE "_schemas" (
                    name TEXT NOT NULL, id BLOB NOT NULL, schema BLOB NOT NULL, added INTEGER NOT NULL,
                    PRIMARY KEY (name, id)
                ) STRICT, WITHOUT ROWID;
                """#
            let created: Int32 = sqlite3_exec(handle, create, nil, nil, nil)
            guard created == SQLITE_OK else { throw DatabaseError(code: created, handle: handle) }
            statement = try self.statement(sql)
        }
        // Reset, not finalize: the statement is kept for the next call. Clearing frees the copied blobs.
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }

        // Each bind returns SQLITE_OK or the first error, so they are checked together.
        let codes: [Int32] = [
            sqlite3_bind_text(statement, 1, table, -1, transient),
            bind(identifier, to: statement, at: 2),
            bind(encoded, to: statement, at: 3),
            sqlite3_bind_int64(statement, 4, milliseconds),
        ]
        if let failed: Int32 = codes.first(where: { $0 != SQLITE_OK }) {
            throw DatabaseError(code: failed, handle: handle)
        }
        let stepped: Int32 = sqlite3_step(statement)
        guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
    }

    /// Every schema stored for `table`, keyed by id; empty when there are none.
    mutating func fetch(schemasFor table: String) throws -> [UUID: JSONSchema] {
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        let statement: OpaquePointer
        do { statement = try self.statement(#"SELECT id, schema FROM "_schemas" WHERE name = ?1"#) }
        catch let error as DatabaseError where error.message.hasPrefix("no such table") { return [:] }
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        let bound: Int32 = sqlite3_bind_text(statement, 1, table, -1, transient)
        guard bound == SQLITE_OK else { throw DatabaseError(code: bound, handle: handle) }

        var schemas: [UUID: JSONSchema] = [:]
        var stepped: Int32 = sqlite3_step(statement)
        while stepped == SQLITE_ROW {
            // Only `insert(_:id:for:)` writes the table, so every id is 16 bytes of `uuid_t` and every schema is JSONB.
            if let id: Data = blob(statement, 0), id.count == 16, let schema: Data = blob(statement, 1) {
                schemas[UUID(uuid: id.withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) })] = try JSONBDecoder().decode(JSONSchema.self, from: schema)
            }
            stepped = sqlite3_step(statement)
        }
        guard stepped == SQLITE_DONE else { throw DatabaseError(code: stepped, handle: handle) }
        return schemas
    }

    /// The compiled statement for `sql`, compiled the first time and kept until the database closes.
    ///
    /// A failure, such as "no such table", is thrown and nothing is kept, so the next call compiles again.
    /// The caller resets the statement when done with it, and must never finalize it.
    mutating func statement(_ sql: String) throws -> OpaquePointer {
        if let kept: OpaquePointer = statements[sql] { return kept }
        guard let handle: OpaquePointer = handle else { throw DatabaseError.closed }
        var statement: OpaquePointer? = nil
        let code: Int32 = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else {
            sqlite3_finalize(statement)
            throw DatabaseError(code: code, handle: handle)
        }
        statements[sql] = statement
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

/// The row with `id` from the current result of `statement`, whose columns are, in order:
/// schema, modified, failure, value, base, tag.
private func row(_ id: Database.Row.ID, from statement: OpaquePointer?) -> Database.Row {
    // A schema is 16 bytes of `uuid_t`; anything else was not written here and is treated as unknown.
    let schema: UUID? = blob(statement, 0).flatMap { (bytes: Data) -> UUID? in
        bytes.count == 16 ? UUID(uuid: bytes.withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) }) : nil
    }
    let milliseconds: Int64 = sqlite3_column_int64(statement, 1)
    // A failure written by a newer version of the app, with a case this one lacks, reads as none.
    let failure: Database.Failure? = sqlite3_column_text(statement, 2).flatMap { (text: UnsafePointer<UInt8>) -> Database.Failure? in
        Database.Failure(rawValue: String(cString: text))
    }
    return Database.Row(
        id: id,
        schema: schema,
        modified: Date(timeIntervalSince1970: Double(milliseconds) / 1000),
        failure: failure,
        value: blob(statement, 3),
        base: blob(statement, 4),
        tag: blob(statement, 5)
    )
}
