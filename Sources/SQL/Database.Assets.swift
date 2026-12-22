#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Versioning

extension Data {
    /// The name of a file holding these bytes: their `Checksum` as a `UUID` string, with an `.asset` extension.
    var assetName: String {
        checksum(using: Digester(encoding: .bytes)).uuid.uuidString + ".asset"
    }
}

extension String {
    /// Whether this is the name of an asset file: a `UUID` string as `uuidString` spells it, uppercase, with an
    /// `.asset` extension.
    ///
    /// Checked byte by byte: on Linux, `UUID(uuidString:)` costs twice what listing the file's folder does, and every
    /// asset decoded, compared and merged asks.
    var isAssetName: Bool {
        guard utf8.count == 42, hasSuffix(".asset") else { return false }
        for (offset, byte): (Int, UInt8) in utf8.prefix(36).enumerated() {
            switch offset {
            case 8, 13, 18, 23: guard byte == UInt8(ascii: "-") else { return false }
            default: guard (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || (UInt8(ascii: "A")...UInt8(ascii: "F")).contains(byte) else { return false }
            }
        }
        return true
    }
}

private extension JSONRepresentation {
    /// How many times `key` appears as an object's key, at any depth.
    func count(of key: String) -> Int {
        switch self {
        case .object(let object): object.reduce(0) { $0 + ($1.key == key ? 1 : 0) + $1.value.count(of: key) }
        case .array(let elements): elements.reduce(0) { $0 + $1.count(of: key) }
        default: 0
        }
    }
}

extension Database {
    /// A type's `@Asset` fields and the folder their files are copied into, kept in its ``Schema``: nil for a type
    /// with none, which then pays nothing for them.
    struct Assets {
        let directory: URL
        /// The keys of the top-level fields marked `x-asset`.
        let keys: Set<String>
        /// The folder inside ``directory`` naming each file a save copied since the last open, by an empty file of
        /// its name, and holding the copies being written.
        static let copies: String = ".copies"

        /// The asset fields of `schema`, or nil when it has none or there is no `directory`.
        ///
        /// Only a top-level field can be an asset, so a sync adapter can send each as its own field of a server
        /// record, as a CloudKit `CKAsset` is.
        /// - Throws: `DecodingError` when an asset is nested inside another value.
        init?(_ schema: JSONSchema, directory: URL?) throws {
            var names: Set<String> = []
            if case .object(let properties, _) = schema {
                for (key, value): (String, JSONSchema) in properties where value.annotations.contains(.keyword("asset")) {
                    names.insert(key)
                }
            }
            guard schema.json.count(of: "x-asset") == names.count else {
                throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Only a top-level property can hold an @Asset."))
            }
            guard !names.isEmpty, let directory else { return nil }
            self.directory = directory
            keys = names
        }

        /// `document` with each asset's name in this folder turned into its file's URL, so a three-way merge of a
        /// `Mergeable` asset can read all three files. ``adopting(_:)`` turns the merged result's URLs back into names.
        func resolving(_ document: JSONRepresentation) -> JSONRepresentation {
            guard case .object(let fields) = document else { return document }
            return .object(fields.map { (field: (key: String, value: JSONRepresentation)) -> (key: String, value: JSONRepresentation) in
                guard keys.contains(field.key), case .string(let name) = field.value, name.isAssetName else { return field }
                return (field.key, .string(directory.appending(path: name).absoluteString))
            })
        }

        /// Writes `data` into `directory` as the file `name`, its ``Foundation/Data/assetName``, unless a file of
        /// that name, the same bytes, is already there: a save's copy of an app's file, or of one a server downloaded.
        /// Called under the container's write lock, so no other process's open removes it before its row commits.
        ///
        /// An empty file in `.copies` names the copy for the next open to check, whether the save commits, rolls back
        /// or never finishes. The bytes are written under a temporary name in the same folder, which that open clears
        /// too, then renamed into place, so the folder's name appears only once complete. A rename, not a second link:
        /// a link costs macOS three times as much.
        /// - Throws: An error creating the folder or writing the copy.
        static func store(_ data: Data, named name: String, in directory: URL) throws {
            let manager: FileManager = FileManager.default
            let file: URL = directory.appending(path: name)
            if manager.fileExists(atPath: file.path(percentEncoded: false)) { return }
            let copies: URL = directory.appending(path: Database.Assets.copies, directoryHint: .isDirectory)
            try manager.createDirectory(at: copies, withIntermediateDirectories: true)
            try Data().write(to: copies.appending(path: name))
            let partial: URL = copies.appending(path: UUID().uuidString)
            defer { try? manager.removeItem(at: partial) }
            try data.write(to: partial)
            // Another save may have published the same bytes first.
            do { try manager.moveItem(at: partial, to: file) }
            catch { if !manager.fileExists(atPath: file.path(percentEncoded: false)) { throw error } }
        }

        /// `document`, JSONB, with each asset's file copied into this folder and its URL replaced by the copy's name,
        /// every other field's bytes kept exactly: what a save writes for a draft or a merge.
        ///
        /// The copy is written in the `.copies` folder and renamed to `<checksum>.asset` only once complete, so a file
        /// of that name is always whole, and one already there is the same bytes, so equal files share it. A file
        /// already in this folder keeps its name, and a name stays as it is. A file that cannot be read keeps its
        /// URL, and reads as `nil`.
        ///
        /// The copy leaves an empty file of its name in the `.copies` folder, so the next open checks it, whether its save
        /// committed, rolled back, or never finished, and removes it if no row names it.
        /// - Throws: An error reading `document`, or creating the folder or writing a copy into it.
        func adopting(_ document: Data) throws -> Data {
            /// The name of the copy of the file `text` names, or `text` itself when it names none to copy.
            func adopt(_ text: String) throws -> String {
                guard !text.isAssetName, let url: URL = URL(string: text), url.isFileURL else { return text }
                if url.lastPathComponent.isAssetName, url.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL {
                    return url.lastPathComponent
                }
                guard let data: Data = try? Data(contentsOf: url, options: .alwaysMapped) else { return text }
                let name: String = data.assetName
                try Self.store(data, named: name, in: directory)
                return name
            }
            return try document.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) throws -> Data in
                let input: JSONBDecoding = JSONBDecoding(bytes: bytes.assumingMemoryBound(to: UInt8.self))
                let root: JSONBElement = try input.element(at: 0, end: bytes.count, codingPath: [])
                guard root.type == ElementType.object else { return document }
                let output: JSONBEncoding = JSONBEncoding()
                let opened: (depth: Int, start: Int) = output.openContainer(ElementType.object)
                var offset: Int = root.payload.lowerBound
                while offset < root.payload.upperBound {
                    let key: JSONBElement = try input.element(at: offset, end: root.payload.upperBound, codingPath: [])
                    let start: Int = key.payload.upperBound
                    let value: JSONBElement = try input.element(at: start, end: root.payload.upperBound, codingPath: [])
                    output.bytes.append(contentsOf: input.bytes[offset..<start])
                    offset = value.payload.upperBound
                    if try keys.contains(input.string(key, at: [])), value.type != ElementType.null {
                        output.writeText(try adopt(input.string(value, at: [])))
                    } else {
                        output.bytes.append(contentsOf: input.bytes[start..<offset])
                    }
                }
                output.close(downTo: opened.depth)
                return Data(output.bytes)
            }
        }
    }
}

extension Database.Connection {
    /// The statements that keep the `_assets` table, how many versions name each asset file, as rows of `table` are
    /// written: a trigger for each insert, update and delete, made with the table. A row's value, the server's
    /// version, a merge's base and an upload awaiting its answer each count, as each keeps its files. Types may not
    /// be registered yet, so each document's top-level strings ending `.asset` count, read by SQLite, and a row naming
    /// none costs a search of its bytes.
    ///
    /// A count reaching 0 is a file every version has moved past, which the next open removes: an open reads only
    /// those, never every row.
    ///
    /// Only a table of a type with an `@Asset` field has them, made by ``countAssets(in:)`` as the type registers or
    /// its table is made, so a type without one pays nothing for them.
    static func assetTriggers(on table: String) -> String {
        let suffix: String = "X'2E6173736574'"
        func names(_ row: String) -> String {
            ["\(row).ours", "\(row).theirs", "\(row).base", "upload_sent(\(row).upload)"].map { (column: String) -> String in
                "SELECT value FROM json_each(\(column)) WHERE type = 'text' AND value LIKE '%.asset'"
            }.joined(separator: " UNION ALL ")
        }
        func holds(_ row: String) -> String {
            ["ours", "theirs", "base", "upload"].map { "instr(\(row).\($0), \(suffix))" }.joined(separator: " OR ")
        }
        let add: String = #"INSERT INTO "_assets" (name, uses) SELECT value, count(*) FROM (\#(names("NEW"))) WHERE true GROUP BY value ON CONFLICT (name) DO UPDATE SET uses = uses + excluded.uses;"#
        let drop: String = #"UPDATE "_assets" SET uses = uses - (SELECT count(*) FROM (\#(names("OLD"))) WHERE value = "_assets".name) WHERE name IN (\#(names("OLD")));"#
        return #"""
            CREATE TABLE IF NOT EXISTS main."_assets" (name TEXT PRIMARY KEY NOT NULL, uses INTEGER NOT NULL) STRICT, WITHOUT ROWID;
            CREATE INDEX IF NOT EXISTS main."_assets.unused" ON "_assets" (name) WHERE uses <= 0;
            CREATE TRIGGER main."\#(table).assets.insert" AFTER INSERT ON "\#(table)" WHEN \#(holds("NEW")) BEGIN \#(add) END;
            CREATE TRIGGER main."\#(table).assets.update" AFTER UPDATE OF ours, theirs, base, upload ON "\#(table)"
                WHEN \#(holds("OLD")) OR \#(holds("NEW")) BEGIN \#(drop) \#(add) END;
            CREATE TRIGGER main."\#(table).assets.delete" AFTER DELETE ON "\#(table)" WHEN \#(holds("OLD")) BEGIN \#(drop) END;
            """#
    }

    /// Counts the asset files `table`'s rows name from now on, by its triggers, and the ones its rows name already,
    /// once, as the table's type registers or its table is made: rows downloaded before the type registered are
    /// counted then. Nothing when the triggers exist, or the table does not.
    mutating func countAssets(in table: String) throws {
        guard !isDrafts, let handle else { return }
        let exists: OpaquePointer = try statement(#"SELECT (SELECT 1 FROM main.sqlite_schema WHERE type = 'table' AND name = ?1), (SELECT 1 FROM main.sqlite_schema WHERE type = 'trigger' AND name = ?1 || '.assets.insert')"#)
        defer { sqlite3_reset(exists); sqlite3_clear_bindings(exists) }
        var code: Int32 = sqlite3_bind_text(exists, 1, table, -1, Self.transient)
        if code == SQLITE_OK { code = sqlite3_step(exists) }
        guard code == SQLITE_ROW else { throw DatabaseError(code: code, handle: handle) }
        guard sqlite3_column_type(exists, 0) != SQLITE_NULL, sqlite3_column_type(exists, 1) == SQLITE_NULL else { return }
        let names: String = ["ours", "theirs", "base", "upload_sent(upload)"].map { (column: String) -> String in
            #"SELECT j.value FROM main."\#(table)", json_each(\#(column)) AS j WHERE j.type = 'text' AND j.value LIKE '%.asset'"#
        }.joined(separator: " UNION ALL ")
        let sql: String = Self.assetTriggers(on: table) + #"""
            INSERT INTO main."_assets" (name, uses) SELECT value, count(*) FROM (\#(names)) WHERE true GROUP BY value
                ON CONFLICT (name) DO UPDATE SET uses = uses + excluded.uses;
            """#
        code = sqlite3_exec(handle, sql, nil, nil, nil)
        guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
    }

    /// Adds `upload_sent(upload)`, the JSONB an `upload` column's value sent, as ``Database/Row/Upload/sent`` reads
    /// it, for ``assetTriggers(on:)``: on every connection, since any may write a row.
    static func registerAssetFunctions(on handle: OpaquePointer?) -> Int32 {
        sqlite3_create_function_v2(handle, "upload_sent", 1, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { (context: OpaquePointer?, _: Int32, values: UnsafeMutablePointer<OpaquePointer?>?) -> Void in
            guard let value: OpaquePointer = values?[0], sqlite3_value_type(value) == SQLITE_BLOB,
                  let raw: UnsafeRawPointer = sqlite3_value_blob(value) else { return }
            let count: Int = Int(sqlite3_value_bytes(value))
            // The key's 16 bytes, a byte of flags, the tag's length as 4 big-endian bytes and the tag, then the JSONB.
            guard count >= 21 else { return }
            let bytes: UnsafeRawBufferPointer = UnsafeRawBufferPointer(start: raw, count: count)
            let start: Int = 21 + bytes[17..<21].reduce(0) { (total: Int, byte: UInt8) -> Int in total << 8 | Int(byte) }
            guard start < count else { return }
            sqlite3_result_blob(context, raw + start, Int32(count - start), Self.transient)
        }, nil, nil, nil)
    }

    /// Removes the asset files no version names anymore, as a file opens: those whose count in `_assets` reached 0,
    /// and copies a save made that no row names, because it rolled back or never finished, as the `.copies` folder
    /// lists them. The cost is the files changed since the last open, never the rows in the file.
    ///
    /// The write lock is held throughout, so a save in another process, which copies its files under that lock before
    /// committing the rows naming them, never loses one. Like an index build, it is not waited for: when another
    /// process holds it, or the table cannot be read, nothing is removed and the next open tries again.
    mutating func removeUnusedAssets() {
        guard let handle: OpaquePointer = handle, let assetsDirectory: URL = assetsDirectory else { return }
        let manager: FileManager = FileManager.default
        let copies: URL = assetsDirectory.appending(path: Database.Assets.copies, directoryHint: .isDirectory)
        let copied: [String] = (try? manager.contentsOfDirectory(atPath: copies.path(percentEncoded: false))) ?? []
        // No table yet: no row has named a file, so every copy is unused.
        let unused: OpaquePointer?
        do { unused = try statement(ifTablesExist: #"SELECT name FROM main."_assets" WHERE uses <= 0"#) } catch { return }
        defer { if let unused { sqlite3_reset(unused) } }
        // Without the lock: an open with nothing to remove, almost every open, writes nothing.
        guard !copied.isEmpty || unused.map({ sqlite3_step($0) == SQLITE_ROW }) == true else { return }
        if let unused { sqlite3_reset(unused) }
        guard sqlite3_busy_timeout(handle, 0) == SQLITE_OK else { return }
        defer { sqlite3_busy_timeout(handle, Database.busyTimeoutMilliseconds) }
        guard sqlite3_exec(handle, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { return }
        var committed: Bool = false
        defer { if !committed { sqlite3_exec(handle, "ROLLBACK", nil, nil, nil) } }
        do {
            var removed: [String] = []
            if let unused {
                var code: Int32 = sqlite3_step(unused)
                while code == SQLITE_ROW {
                    if let text: UnsafePointer<UInt8> = sqlite3_column_text(unused, 0) { removed.append(String(cString: text)) }
                    code = sqlite3_step(unused)
                }
                guard code == SQLITE_DONE else { return }
                let uses: OpaquePointer = try statement(#"SELECT 1 FROM main."_assets" WHERE name = ?1 AND uses > 0"#)
                for name: String in copied where name.isAssetName {
                    defer { sqlite3_reset(uses); sqlite3_clear_bindings(uses) }
                    guard sqlite3_bind_text(uses, 1, name, -1, Self.transient) == SQLITE_OK else { return }
                    code = sqlite3_step(uses)
                    guard code == SQLITE_ROW || code == SQLITE_DONE else { return }
                    if code == SQLITE_DONE { removed.append(name) }
                }
            } else {
                removed = copied
            }
            // A table whose type has not registered since its rows were written has no triggers, so its rows are
            // not counted, and one may name a file another type's deleted row shared. Only its rows are read, and
            // only when there is something to remove; a name held there is kept, and counted once its type registers.
            if removed.contains(where: \.isAssetName) {
                let names: Data = try JSONEncoder().encode(removed)
                let list: OpaquePointer = try statement(#"SELECT name FROM main.sqlite_schema AS t WHERE type = 'table' AND name NOT LIKE 'sqlite\_%' ESCAPE '\' AND name NOT LIKE '\_%' ESCAPE '\' AND sql LIKE '%failure TEXT, ours BLOB, theirs BLOB, base BLOB, tag BLOB%' AND NOT EXISTS (SELECT 1 FROM main.sqlite_schema WHERE type = 'trigger' AND name = t.name || '.assets.insert')"#)
                var uncounted: [String] = []
                var code: Int32 = sqlite3_step(list)
                while code == SQLITE_ROW {
                    if let text: UnsafePointer<UInt8> = sqlite3_column_text(list, 0) { uncounted.append(String(cString: text)) }
                    code = sqlite3_step(list)
                }
                sqlite3_reset(list)
                guard code == SQLITE_DONE else { return }
                for table: String in uncounted {
                    let columns: String = ["ours", "theirs", "base", "upload_sent(upload)"].map { (column: String) -> String in
                        #"SELECT j.value FROM main."\#(table)", json_each(\#(column)) AS j WHERE instr(\#(column == "upload_sent(upload)" ? "upload" : column), X'2E6173736574') AND j.type = 'text' AND j.value IN (SELECT value FROM json_each(?1))"#
                    }.joined(separator: " UNION ")
                    let held: OpaquePointer = try statement(columns)
                    defer { sqlite3_reset(held); sqlite3_clear_bindings(held) }
                    code = names.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Int32 in
                        sqlite3_bind_text(held, 1, bytes.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(bytes.count), Self.transient)
                    }
                    guard code == SQLITE_OK else { return }
                    var kept: Set<String> = []
                    code = sqlite3_step(held)
                    while code == SQLITE_ROW {
                        if let text: UnsafePointer<UInt8> = sqlite3_column_text(held, 0) { kept.insert(String(cString: text)) }
                        code = sqlite3_step(held)
                    }
                    guard code == SQLITE_DONE else { return }
                    removed.removeAll(where: kept.contains)
                }
            }
            // A name is only ever a file of this folder's own naming, never a path a document could spell.
            for name: String in removed where name.isAssetName {
                try? manager.removeItem(at: assetsDirectory.appending(path: name))
            }
            for name: String in copied {
                try? manager.removeItem(at: copies.appending(path: name))
            }
            let clear: String = unused == nil ? "COMMIT" : #"DELETE FROM main."_assets" WHERE uses <= 0; COMMIT"#
            guard sqlite3_exec(handle, clear, nil, nil, nil) == SQLITE_OK else { return }
            committed = true
        } catch {
            return
        }
    }
}
