#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Versioning

extension Database.Connection {
    /// Compare an endpoint's canonical JSON id with the row key, including UUID blobs and composite keys.
    static func registerReferenceID(on handle: OpaquePointer?) -> Int32 {
        sqlite3_create_function_v2(handle, "reference_id", 1, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { context, _, values in
            guard let value = values?[0] else { return }
            let id: Database.Row.ID
            switch sqlite3_value_type(value) {
            case SQLITE_INTEGER: id = .number(String(sqlite3_value_int64(value)))
            case SQLITE_FLOAT: id = .number(String(sqlite3_value_double(value)))
            case SQLITE_TEXT:
                let text = sqlite3_value_text(value)
                id = .string(String(decoding: UnsafeBufferPointer(start: text, count: Int(sqlite3_value_bytes(value))), as: UTF8.self))
            case SQLITE_BLOB:
                guard let raw = sqlite3_value_blob(value) else { return }
                let count: Int = Int(sqlite3_value_bytes(value))
                if count == 16 {
                    id = .string(UUID(uuid: raw.loadUnaligned(as: uuid_t.self)).uuidString)
                } else if count == 9, raw.load(as: UInt8.self) == 0xFF {
                    id = .number(String(UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: 1, as: UInt64.self))))
                } else {
                    guard let key = try? JSONBDecoder().decode(Database.Row.ID.self, from: UnsafeRawBufferPointer(start: raw, count: count)) else { return }
                    id = key
                }
            default: return
            }
            sqlite3_result_text(context, id.referenceText, -1, Self.transient)
        }, nil, nil, nil)
    }

    /// The same draft, settled, and container precedence as a list fetch, in the very same snapshot.
    mutating func relationshipTables(_ types: [any Relationship.Model.Type]) throws -> String {
        guard !types.isEmpty else { return "" }
        let stored: Set<String> = Set(try tables(of: "container"))
        var clauses: [String] = []
        for (index, type) in types.enumerated() {
            let name: String = Database.tableName(for: type)
            var sources: [String] = []
            if changed.contains(name) { sources.append("main.\"\(name)\"") }
            if settled.contains(name) { sources.append("temp.\"\(name).settled\"") }
            if stored.contains(name) { sources.append("container.\"\(name)\"") }
            var arms: [String] = []
            for (offset, source) in sources.enumerated() {
                var arm: String = "SELECT reference_id(r.id) AS key, coalesce(r.ours,r.theirs) AS body FROM \(source) AS r WHERE coalesce(r.ours,r.theirs) != x'00'"
                for earlier: String in sources.prefix(offset) {
                    arm += " AND NOT EXISTS (SELECT 1 FROM \(earlier) AS prior WHERE prior.id = r.id)"
                }
                arms.append(arm)
            }
            if arms.isEmpty { arms.append("SELECT NULL AS key, NULL AS body WHERE 0") }
            clauses.append("related\(index) AS (\(arms.joined(separator: " UNION ALL ")))")
        }
        let directions: [String] = ["source", "target"].map { near in
            let far: String = near == "source" ? "target" : "source"
            return """
                SELECT body ->> '$.\(near).type', body ->> '$.\(near).path', body ->> '$.\(near).id',
                       body ->> '$.\(far).type', body ->> '$.\(far).id', body ->> '$.timestamp' FROM related0
                """
        }
        clauses.append("edges(holder, property, nearID, farType, farID, stamp) AS MATERIALIZED (\(directions.joined(separator: " UNION ALL ")))")
        return "WITH " + clauses.joined(separator: ", ") + " "
    }
}
