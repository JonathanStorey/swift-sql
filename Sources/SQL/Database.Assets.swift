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

        /// `document`, JSONB, with each asset's file copied into this folder and its URL replaced by the copy's name,
        /// every other field's bytes kept exactly: what a save writes for a draft or a merge.
        ///
        /// The copy is written under a hidden name and renamed to `<checksum>.asset` only once complete, so a file
        /// of that name is always whole, and one already there is the same bytes, so equal files share it. A file
        /// already in this folder keeps its name, and a name stays as it is. A file that cannot be read keeps its
        /// URL, and reads as `nil`. A save that then rolls back leaves its copies for the next open to remove.
        /// - Throws: An error reading `document`, or creating the folder or writing a copy into it.
        func adopting(_ document: Data) throws -> Data {
            let manager: FileManager = FileManager.default
            /// The name of the copy of the file `text` names, or `text` itself when it names none to copy.
            func adopt(_ text: String) throws -> String {
                guard !text.isAssetName, let url: URL = URL(string: text), url.isFileURL else { return text }
                if url.lastPathComponent.isAssetName, url.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL {
                    return url.lastPathComponent
                }
                guard let data: Data = try? Data(contentsOf: url, options: .alwaysMapped) else { return text }
                let name: String = data.assetName
                let file: URL = directory.appending(path: name)
                if manager.fileExists(atPath: file.path(percentEncoded: false)) { return name }
                try manager.createDirectory(at: directory, withIntermediateDirectories: true)
                let partial: URL = directory.appending(path: "." + UUID().uuidString + ".asset")
                defer { try? manager.removeItem(at: partial) }
                try data.write(to: partial, options: .withoutOverwriting)
                // Another save may have published the same bytes first.
                do { try manager.moveItem(at: partial, to: file) }
                catch { if !manager.fileExists(atPath: file.path(percentEncoded: false)) { throw error } }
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
    /// Removes the files in ``assetsDirectory`` that no row names, as a file opens: copies a rolled-back save left, and
    /// files every version of their row has moved past. A row's value, the server's version, a merge's base and an
    /// upload awaiting its answer each keep theirs. Types may not be registered yet, so every table is read, and
    /// SQLite reads each document's top-level strings, where every asset is, without decoding a row in Swift. Only
    /// an upload, rare and in its own format, is read here.
    ///
    /// The write lock is held throughout, so a save in another process, which copies its files under that lock before
    /// committing the rows naming them, never loses one. Like an index build, it is not waited for: when another
    /// process holds it, or a table cannot be read, nothing is removed and the next open tries again.
    mutating func removeUnusedAssets() {
        guard let handle: OpaquePointer = handle, let assetsDirectory: URL = assetsDirectory else { return }
        let manager: FileManager = FileManager.default
        // Only the names this folder gives: a copy, `<checksum>.asset`, or one a save was still writing,
        // `.<UUID>.asset`.
        let names: [String] = (try? manager.contentsOfDirectory(atPath: assetsDirectory.path(percentEncoded: false))) ?? []
        var unused: Set<String> = Set(names.filter { (name: String) -> Bool in
            name.isAssetName || (name.first == "." && String(name.dropFirst()).isAssetName)
        })
        guard !unused.isEmpty, sqlite3_busy_timeout(handle, 0) == SQLITE_OK else { return }
        defer { sqlite3_busy_timeout(handle, Database.busyTimeoutMilliseconds) }
        guard sqlite3_exec(handle, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { return }
        // Reads only, so the transaction ends the same either way, after the files are gone.
        defer { sqlite3_exec(handle, "ROLLBACK", nil, nil, nil) }
        let suffix: Data = Data(".asset".utf8)
        do {
            for table: String in try tables() {
                // `instr` passes over a row with no asset name at memory speed, so a table of another type costs
                // little more than reading it.
                let named: OpaquePointer = try statement(#"""
                    SELECT j.value FROM main."\#(table)" AS r, json_each(r.ours) AS j WHERE instr(r.ours, X'2E6173736574') AND j.type = 'text' AND j.value LIKE '%.asset'
                    UNION ALL SELECT j.value FROM main."\#(table)" AS r, json_each(r.theirs) AS j WHERE instr(r.theirs, X'2E6173736574') AND j.type = 'text' AND j.value LIKE '%.asset'
                    UNION ALL SELECT j.value FROM main."\#(table)" AS r, json_each(r.base) AS j WHERE instr(r.base, X'2E6173736574') AND j.type = 'text' AND j.value LIKE '%.asset'
                    """#)
                defer { sqlite3_reset(named) }
                var code: Int32 = sqlite3_step(named)
                while code == SQLITE_ROW {
                    if let text: UnsafePointer<UInt8> = sqlite3_column_text(named, 0) { unused.remove(String(cString: text)) }
                    code = sqlite3_step(named)
                }
                guard code == SQLITE_DONE else { return }
                let uploads: OpaquePointer = try statement(#"SELECT upload FROM main."\#(table)" WHERE upload IS NOT NULL"#)
                defer { sqlite3_reset(uploads) }
                code = sqlite3_step(uploads)
                while code == SQLITE_ROW {
                    if let data: Data = Self.blob(uploads, 0), let sent: Data = Database.Row.Upload(data)?.sent, sent.range(of: suffix) != nil,
                       case .object(let fields) = try JSONBDecoder().decode(JSONRepresentation.self, from: sent) {
                        for (_, value) in fields {
                            if case .string(let text) = value { unused.remove(text) }
                        }
                    }
                    code = sqlite3_step(uploads)
                }
                guard code == SQLITE_DONE else { return }
            }
        } catch {
            return
        }
        for name: String in unused {
            try? manager.removeItem(at: assetsDirectory.appending(path: name))
        }
    }
}
