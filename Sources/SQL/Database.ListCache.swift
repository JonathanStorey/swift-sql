import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

extension Database.Connection {
    /// Owned by the connection under its lock. Only idle list and count queries
    /// are linked, so eviction cannot invalidate a statement a caller is using.
    struct ListCache {
        // Generated queries share long prefixes. Hash the complete SQL text
        // and compare exact UTF-8 bytes for SQLite path identity.
        struct Key: Hashable {
            let sql: String
            static func == (lhs: Self, rhs: Self) -> Bool {
                lhs.sql.utf8.elementsEqual(rhs.sql.utf8)
            }
            func hash(into hasher: inout Hasher) {
                hasher.combine(sql)
            }
        }

        final class Query {
            let key: Key
            let statement: OpaquePointer
            fileprivate weak var older: Query?
            fileprivate var newer: Query?
            fileprivate var cost = 0

            init(key: Key, statement: OpaquePointer) {
                self.key = key
                self.statement = statement
            }
        }

        static let budget = 1 << 20
        static let capacity = 512
        private var idle: [Key: Query] = [:]
        private var oldest: Query?
        private var newest: Query?
        private(set) var bytes = 0
        var count: Int { idle.count }

        mutating func take(_ key: Key) -> Query? {
            guard let query = idle.removeValue(forKey: key) else { return nil }
            if oldest === query { oldest = query.newer }
            if newest === query { newest = query.older }
            query.older?.newer = query.newer
            query.newer?.older = query.older
            query.newer = nil
            query.older = nil
            bytes -= query.cost
            return query
        }

        mutating func release(_ query: Query) {
            sqlite3_reset(query.statement)
            sqlite3_clear_bindings(query.statement)
            // SQLite may have recompiled on step after a schema change.
            query.cost = query.key.sql.utf8.count + Int(sqlite3_stmt_status(query.statement, SQLITE_STMTSTATUS_MEMUSED, 0))
            guard query.cost <= Self.budget else {
                sqlite3_finalize(query.statement)
                return
            }
            while let victim = oldest, count >= Self.capacity || bytes + query.cost > Self.budget {
                _ = take(victim.key)
                sqlite3_finalize(victim.statement)
            }
            query.older = newest
            newest?.newer = query
            newest = query
            if oldest == nil { oldest = query }
            idle[query.key] = query
            bytes += query.cost
        }

        mutating func clear() {
            for query in idle.values { sqlite3_finalize(query.statement) }
            self = Self()
        }
    }

    mutating func listQuery(_ sql: String) throws -> ListCache.Query {
        // SQLite distinguishes byte-different JSON paths even when Swift
        // considers their Unicode spellings canonically equivalent.
        let key = ListCache.Key(sql: sql)
        if let query = listCache.take(key) { return query }
        return ListCache.Query(key: key, statement: try prepare(sql))
    }
}
