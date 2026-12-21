#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Versioning

extension Relationship {
    /// A value independent of the property through which it was reached.
    struct Endpoint: Hashable, Sendable {
        let table: String
        let id: String

        init(_ path: Reference.Path) {
            table = path.type
            id = path.id
        }

        init(_ table: String, _ id: Database.Row.ID) {
            self.table = table
            self.id = id.referenceText
        }
    }
}

extension Database.Connection {
    /// Apply rules to the final graph, after every table has merged but before the transaction commits.
    /// A move in this save keeps its target. Cycles terminate because each link is removed once.
    mutating func applyDeleteRules(deleted: [Relationship.Endpoint: any Relationship.Model.Type],
                                   released: [Relationship.Endpoint: any Relationship.Model.Type],
                                   exclusive: [Relationship.Reference.Path: UUID]) throws {
        guard !deleted.isEmpty || !released.isEmpty || !exclusive.isEmpty else { return }
        typealias Link = Relationship.Reference
        typealias Endpoint = Relationship.Endpoint
        let table: String = Database.tableName(for: Link.self)
        guard try statement(ifTablesExist: "SELECT 1 FROM main.\"\(table)\" LIMIT 0") != nil else { return }
        for (end, expected) in exclusive {
            for link: Link in try references(touching: Endpoint(end)) where link.source == end || link.target == end {
                guard expected == link.id else { throw Database.Failure.localMergeConflict }
            }
        }

        var pending: [Endpoint: any Relationship.Model.Type] = deleted
        var orphans: [Endpoint: any Relationship.Model.Type] = released
        var visited: Set<Endpoint> = []
        while !pending.isEmpty || !orphans.isEmpty {
            if pending.isEmpty, let (end, type) = orphans.popFirst() {
                let held: Bool = try references(touching: end).contains { (link: Link) -> Bool in
                    return Endpoint(link.target) == end || link.target.path != nil
                }
                if held { continue }
                pending[end] = type
            }
            guard let (end, type) = pending.popFirst(), visited.insert(end).inserted else { continue }
            if deleted[end] == nil {
                let key: Database.Row.ID = try JSONDecoder().decode(Database.Row.ID.self, from: Data(end.id.utf8))
                try deleteRelated(key, using: schema(for: type))
            }
            let links: [Link] = try references(touching: end)
            guard !links.isEmpty else { continue }
            let fields: [Relationship.Field] = try Relationship.fields(type)
            for link: Link in links {
                try deleteRelated(try Database.Row.ID(id: link.id), using: schema(for: Link.self))
                guard Endpoint(link.source) == end,
                      let field = fields.first(where: { $0.name == link.source.path }),
                      Database.tableName(for: field.target) == link.target.type else { continue }
                let target: Endpoint = Endpoint(link.target)
                switch field.rule {
                case .nullify: break
                case .cascade: pending[target] = field.target
                case .deleteOrphans: orphans[target] = field.target
                }
            }
        }
    }

    /// Only decode links touching this value. Finish the cursor before any cascading write changes the table.
    private mutating func references(touching end: Relationship.Endpoint) throws -> [Relationship.Reference] {
        guard let handle else { throw DatabaseError.closed }
        let table: String = Database.tableName(for: Relationship.Reference.self)
        let document: String = Self.document
        let sql: String = """
            SELECT id, \(document) FROM main."\(table)"
            WHERE ((\(document) ->> '$.source.type') COLLATE SWIFT = ?1 AND (\(document) ->> '$.source.id') COLLATE SWIFT = ?2)
               OR ((\(document) ->> '$.target.type') COLLATE SWIFT = ?1 AND (\(document) ->> '$.target.id') COLLATE SWIFT = ?2)
            """
        let cursor: OpaquePointer = try statement(sql)
        defer { sqlite3_reset(cursor); sqlite3_clear_bindings(cursor) }
        var code: Int32 = sqlite3_bind_text(cursor, 1, end.table, -1, Self.transient)
        if code == SQLITE_OK { code = sqlite3_bind_text(cursor, 2, end.id, -1, Self.transient) }
        guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
        var links: [Relationship.Reference] = []
        code = sqlite3_step(cursor)
        while code == SQLITE_ROW {
            guard let bytes: Data = Self.blob(cursor, 1),
                  let link = try? JSONBDecoder().decode(Relationship.Reference.self, from: bytes),
                  try Self.rowID(cursor, 0) == .string(link.id.uuidString) else { throw Database.Failure.invalidData }
            links.append(link)
            code = sqlite3_step(cursor)
        }
        guard code == SQLITE_DONE else { throw DatabaseError(code: code, handle: handle) }
        return links
    }

    /// Use the normal deletion path so a synced value retains its tombstone and any unanswered upload.
    private mutating func deleteRelated(_ id: Database.Row.ID, using entry: Database.Schema) throws {
        guard let stored: Database.Row = try fetch(id: id, in: entry.table), let value: Data = stored.value else { return }
        let draft: Database.Row = Database.Row(id: id, schema: stored.schema, modified: Date(), ours: Database.Row.tombstone, base: value)
        try merge(draft, over: stored, into: entry.table, using: entry)
    }
}
