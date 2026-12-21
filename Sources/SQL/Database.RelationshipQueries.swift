#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Versioning

extension Database.Connection {
    /// Registers the two SQL functions a relationship query joins by, as ``PredicateSQL/register(on:)`` registers
    /// the collations:
    ///
    /// - `reference_id(key)`: a row's key, as the `id` column keeps it, as the text a reference keeps for it,
    ///   ``JSONRepresentation/referenceText``, so a holder's row finds its references through their index.
    /// - `reference_key(text)`: the reverse, so a reference finds the row it points at through its table's primary key.
    ///
    /// Each runs once per row a query reaches, never per row of a table, so both stay in Swift.
    static func registerReferenceFunctions(on handle: OpaquePointer?) -> Int32 {
        let id: Int32 = sqlite3_create_function_v2(handle, "reference_id", 1, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { (context: OpaquePointer?, _: Int32, values: UnsafeMutablePointer<OpaquePointer?>?) -> Void in
            guard let value: OpaquePointer = values?[0] else { return }
            let key: Database.Row.ID
            switch sqlite3_value_type(value) {
            case SQLITE_INTEGER: key = .number(String(sqlite3_value_int64(value)))
            case SQLITE_FLOAT: key = .number(String(sqlite3_value_double(value)))
            case SQLITE_TEXT:
                let text: UnsafePointer<UInt8>? = sqlite3_value_text(value)
                key = .string(String(decoding: UnsafeBufferPointer(start: text, count: Int(sqlite3_value_bytes(value))), as: UTF8.self))
            case SQLITE_BLOB:
                // As `rowID(_:_:)` reads a key back: a UUID's 16 bytes, a tagged UInt64, or a composite's JSONB.
                guard let raw: UnsafeRawPointer = sqlite3_value_blob(value) else { return }
                let count: Int = Int(sqlite3_value_bytes(value))
                if count == 16 {
                    key = .string(UUID(uuid: raw.loadUnaligned(as: uuid_t.self)).uuidString)
                } else if count == 9, raw.load(as: UInt8.self) == 0xFF {
                    key = .number(String(UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: 1, as: UInt64.self))))
                } else {
                    guard let decoded: Database.Row.ID = try? JSONBDecoder().decode(Database.Row.ID.self, from: UnsafeRawBufferPointer(start: raw, count: count)) else { return }
                    key = decoded
                }
            default: return
            }
            sqlite3_result_text(context, key.referenceText, -1, Self.transient)
        }, nil, nil, nil)
        guard id == SQLITE_OK else { return id }
        return sqlite3_create_function_v2(handle, "reference_key", 1, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { (context: OpaquePointer?, _: Int32, values: UnsafeMutablePointer<OpaquePointer?>?) -> Void in
            guard let value: OpaquePointer = values?[0], sqlite3_value_type(value) == SQLITE_TEXT,
                  let bytes: UnsafePointer<UInt8> = sqlite3_value_text(value) else { return }
            let text: String = String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_value_bytes(value))), as: UTF8.self)
            // As `bind(_:to:at:)` binds a key: a string as TEXT, or a UUID's as its 16 bytes, an integer as INTEGER,
            // and anything else through the same steps.
            let key: Database.Row.ID
            if text.utf8.count >= 2, text.utf8.first == UInt8(ascii: "\""), text.utf8.last == UInt8(ascii: "\""), !text.utf8.contains(UInt8(ascii: "\\")) {
                key = .string(String(text.dropFirst().dropLast()))
            } else if let integer: Int64 = Int64(text) {
                sqlite3_result_int64(context, integer)
                return
            } else {
                guard let decoded: Database.Row.ID = try? JSONDecoder().decode(Database.Row.ID.self, from: Data(text.utf8)) else { return }
                key = decoded
            }
            switch key {
            case .string(let string):
                if let uuid: uuid_t = string.uppercaseUUID {
                    withUnsafeBytes(of: uuid) { (raw: UnsafeRawBufferPointer) -> Void in sqlite3_result_blob(context, raw.baseAddress, 16, Self.transient) }
                } else {
                    sqlite3_result_text(context, string, -1, Self.transient)
                }
            case .number(let number):
                if let integer: Int64 = Int64(number) {
                    sqlite3_result_int64(context, integer)
                } else if let unsigned: UInt64 = UInt64(number) {
                    var tagged: [UInt8] = [0xFF]
                    withUnsafeBytes(of: unsigned.bigEndian) { (raw: UnsafeRawBufferPointer) -> Void in tagged.append(contentsOf: raw) }
                    sqlite3_result_blob(context, tagged, 9, Self.transient)
                } else if let real: Double = Double(number) {
                    sqlite3_result_double(context, real)
                } else {
                    sqlite3_result_text(context, number, -1, Self.transient)
                }
            default:
                guard let jsonb: Data = try? Self.compositeKey(key) else { return }
                jsonb.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Void in sqlite3_result_blob(context, raw.baseAddress, Int32(raw.count), Self.transient) }
            }
        }, nil, nil, nil)
    }

    /// The SQL text, as `(SELECT …)`, of the rows of `table` a context shows, its drafts first, then the rows it
    /// settled, then its container's, `columns` of each read as `alias` where `condition` holds: written as a marker
    /// that ``expandingSources(_:)`` turns into one arm per source when the query runs, as only then is it known which
    /// sources hold rows.
    ///
    /// Each arm repeats `condition`, so SQLite reads each source through its own index, as a list fetch's arms do. A
    /// marker may hold another in its `columns` or `condition`, such as a reference's target read by its key.
    static func sources(of table: String, as alias: String, selecting columns: String, where condition: String) -> String {
        "\u{1}" + [table, alias, columns, condition].joined(separator: "\u{2}") + "\u{3}"
    }

    /// `sql` with every marker ``sources(of:as:selecting:where:)`` wrote replaced by its arms, innermost first: the
    /// context's drafts of the table when it has any, ``settled`` rows when there are any, and the container's table
    /// when it exists. A row an earlier source holds hides the later sources' row with its id, as in a list fetch,
    /// deletions included, which `condition` itself leaves out. With no source, the marker reads no rows.
    mutating func expandingSources(_ sql: String) throws -> String {
        guard sql.utf8.contains(1) else { return sql }
        let stored: Set<String> = Set(try tables(of: "container"))
        // Bytes, not `Character`s: searching a `String` for a control character costs more than the query it builds.
        var text: [UInt8] = Array(sql.utf8)
        // The first end marker closes the innermost marker, the last start before it.
        while let end: Int = text.firstIndex(of: 3) {
            guard let start: Int = text[..<end].lastIndex(of: 1) else { preconditionFailure("A marker with no start.") }
            let parts: [String] = text[(start + 1)..<end].split(separator: 2, omittingEmptySubsequences: false).map { (part: ArraySlice<UInt8>) -> String in
                String(decoding: part, as: UTF8.self)
            }
            let (table, alias, columns, condition): (String, String, String, String) = (parts[0], parts[1], parts[2], parts[3])
            var sources: [String] = []
            if changed.contains(table) { sources.append(#"main."\#(table)""#) }
            if settled.contains(table) { sources.append(#"temp."\#(table).settled""#) }
            if stored.contains(table) { sources.append(#"container."\#(table)""#) }
            var arms: [String] = []
            for (offset, source): (Int, String) in sources.enumerated() {
                var arm: String = "SELECT \(columns) FROM \(source) AS \(alias) WHERE "
                for earlier: String in sources.prefix(offset) {
                    arm += "NOT EXISTS (SELECT 1 FROM \(earlier) AS prior WHERE prior.id = \(alias).id) AND "
                }
                arms.append(arm + "(\(condition))")
            }
            // No source: no rows, still spelling the condition, so every parameter it numbers is in the statement.
            if arms.isEmpty { arms.append("SELECT \(columns) FROM (SELECT NULL AS id, NULL AS ours, NULL AS theirs) AS \(alias) WHERE 0 AND (\(condition))") }
            text.replaceSubrange(start...end, with: Array(("(" + arms.joined(separator: " UNION ALL ") + ")").utf8))
        }
        return String(decoding: text, as: UTF8.self)
    }
}

extension Relationship.Field {
    /// The SQL text of the references this property holds for the holder whose key, as a reference keeps it, `key`
    /// spells, such as `reference_id(shown.id)` or a parameter: a ``Database/Connection/sources(of:as:selecting:where:)``
    /// marker reading each as `farID`, the other end's id as text, and `stamp`, when it was made, read through the
    /// index on the end the holder is.
    ///
    /// A property without `from:` is its references' source, one answering another with `from:` their target, and one
    /// answering itself either. `parameters` numbers the holder's type, the property, and the other end's type, in
    /// that order, which the caller binds.
    func references(of key: String, parameters first: Int) -> String {
        let document: String = "coalesce(link.ours, link.theirs)"
        func end(_ near: String, _ far: String) -> String {
            """
            (\(document) ->> '$.\(near).type') = ?\(first) AND (\(document) ->> '$.\(near).path') = ?\(first + 1) \
            AND (\(document) ->> '$.\(near).id') = \(key) AND (\(document) ->> '$.\(far).type') = ?\(first + 2)
            """
        }
        let farID: String
        let condition: String
        switch source {
        case nil:
            farID = "\(document) ->> '$.target.id'"
            condition = end("source", "target")
        case "self":
            farID = "CASE WHEN (\(document) ->> '$.source.id') = \(key) THEN \(document) ->> '$.target.id' ELSE \(document) ->> '$.source.id' END"
            condition = "(\(end("source", "target"))) OR (\(end("target", "source")))"
        case let source?:
            // The source's property names the relationship, so a reference made through another property, such as one
            // an older version named differently, is never read as this one.
            farID = "\(document) ->> '$.source.id'"
            condition = end("target", "source") + " AND (\(document) ->> '$.source.path') = '\(source)'"
        }
        return Database.Connection.sources(
            of: Database.tableName(for: Relationship.Reference.self), as: "link",
            selecting: "link.id AS id, \(farID) AS farID, \(document) ->> '$.timestamp' AS stamp",
            where: "\(document) IS NOT NULL AND \(document) != x'00' AND (\(condition))"
        )
    }

    /// The SQL text of a `SELECT` of the keys of the holders of type `holder` whose property references a value whose
    /// id text meets `match`, such as `= ?4` for one value or `IN (SELECT …)` for those a test finds, read through
    /// the index on the values' end. A predicate testing for one value, such as `$0.shelf == shelf`, or for values
    /// meeting a test, such as `$0.books.contains { $0.title == title }`, reads the values' references once, rather
    /// than each holder's references in turn. `parameters` numbers the holder's type, the property, and the value's
    /// type, as ``references(of:parameters:)`` does.
    func holders(matching match: String, parameters first: Int, holder: String) throws -> String {
        let document: String = "coalesce(link.ours, link.theirs)"
        func select(near: String, far: String, farPath: String?) -> String {
            let condition: String = """
                (\(document) ->> '$.\(far).type') = ?\(first + 2) AND (\(document) ->> '$.\(far).path') IS \(farPath.map { "'\($0)'" } ?? "NULL") \
                AND (\(document) ->> '$.\(far).id') \(match) AND (\(document) ->> '$.\(near).type') = ?\(first) \
                AND (\(document) ->> '$.\(near).path') = ?\(first + 1)
                """
            let marker: String = Database.Connection.sources(
                of: Database.tableName(for: Relationship.Reference.self), as: "link",
                selecting: "link.id AS id, \(document) ->> '$.\(near).id' AS nearID",
                where: "\(document) IS NOT NULL AND \(document) != x'00' AND (\(condition))"
            )
            return "SELECT reference_key(edge.nearID) FROM \(marker) AS edge"
        }
        switch source {
        case nil:
            return select(near: "source", far: "target", farPath: try inverse(on: holder)?.name)
        case "self":
            // Either end can be the holder, and with a test, both can.
            return select(near: "source", far: "target", farPath: name) + " UNION ALL " + select(near: "target", far: "source", farPath: name)
        case let source?:
            return select(near: "target", far: "source", farPath: source)
        }
    }

    /// The SQL text of the rows of this property's target type a context shows, as `id` and `body`, its document,
    /// deletions left out: a marker that a join on `id` reads through the primary key.
    var targets: String {
        let document: String = "coalesce(target.ours, target.theirs)"
        return Database.Connection.sources(
            of: Database.tableName(for: self.target), as: "target",
            selecting: "target.id AS id, \(document) AS body",
            where: "\(document) IS NOT NULL AND \(document) != x'00'"
        )
    }
}

extension Database.Connection {
    /// The indexes a table of references is read through, made with it: one on each end's type, property and id, in
    /// the expressions ``Relationship/Field/references(of:parameters:)`` spells.
    static let referenceIndexes: String = {
        let table: String = Database.tableName(for: Relationship.Reference.self)
        return ["source", "target"].map { (end: String) -> String in
            #"CREATE INDEX main."\#(table).\#(end)" ON "\#(table)" ("#
                + ["type", "path", "id"].map { "(coalesce(ours, theirs) ->> '$.\(end).\($0)')" }.joined(separator: ", ") + ");"
        }.joined(separator: "\n")
    }()
}
