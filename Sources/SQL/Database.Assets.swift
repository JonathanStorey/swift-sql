import Foundation
import Versioning

extension Data {
    /// The name of a file holding these bytes: their `Checksum` as a `UUID` string, with an `.asset` extension.
    var assetName: String {
        checksum(using: Digester(encoding: .bytes)).uuid.uuidString + ".asset"
    }
}

extension String {
    /// Whether this is the name of an asset file: a `UUID` string with an `.asset` extension.
    var isAssetName: Bool {
        utf8.count == 42 && hasSuffix(".asset") && UUID(uuidString: String(dropLast(6))) != nil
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
    /// Only top-level fields can become separate files on a server record.
    struct Assets {
        let directory: URL
        let keys: Set<String>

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

        /// A custom merge reads all three files by URL. The result is adopted just like an app draft.
        func resolving(_ document: JSONRepresentation) -> JSONRepresentation {
            guard case .object(let fields) = document else { return document }
            return .object(fields.map { pair in
                guard keys.contains(pair.key), case .string(let name) = pair.value, name.isAssetName else { return pair }
                return (pair.key, .string(directory.appending(path: name).absoluteString))
            })
        }

        /// Rewrite just the asset strings, preserving the exact bytes of every other field.
        func adopting(_ document: Data) throws -> Data {
            try document.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) throws -> Data in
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

        /// Publish a complete copy before committing its name. A rollback can leave an orphan for the next open.
        private func adopt(_ text: String) throws -> String {
            guard !text.isAssetName, let url: URL = URL(string: text), url.isFileURL else { return text }
            if url.lastPathComponent.isAssetName, url.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL {
                return url.lastPathComponent
            }
            guard let data: Data = try? Data(contentsOf: url, options: .alwaysMapped) else { return text }
            let name: String = data.assetName
            let file: URL = directory.appending(path: name)
            let manager: FileManager = FileManager.default
            if manager.fileExists(atPath: file.path(percentEncoded: false)) { return name }
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            let partial: URL = directory.appending(path: "." + UUID().uuidString)
            defer { try? manager.removeItem(at: partial) }
            try data.write(to: partial, options: .withoutOverwriting)
            do { try manager.moveItem(at: partial, to: file) }
            catch { if !manager.fileExists(atPath: file.path(percentEncoded: false)) { throw error } }
            return name
        }
    }

    /// Take the writer lock across discovery and deletion. Registration may not have happened yet, so look for
    /// names in every table, including an older checkout, the server version and the exact upload awaiting an answer.
    func removeUnusedAssets() throws {
        let manager: FileManager = FileManager.default
        guard manager.fileExists(atPath: assets.path(percentEncoded: false)) else { return }
        try transaction(immediate: true) { (connection: inout Connection) throws -> Void in
            var unused: Set<String> = Set(try manager.contentsOfDirectory(atPath: assets.path(percentEncoded: false)))
            let suffix: Data = Data(".asset".utf8)
            for table: String in try connection.tables(of: "main") {
                try connection.forEachRow(in: table) { (row: Row) throws -> Void in
                    for case let bytes? in [row.ours, row.theirs, row.base, row.upload?.sent] where bytes.range(of: suffix) != nil {
                        guard case .object(let fields) = try JSONBDecoder().decode(JSONRepresentation.self, from: bytes) else { continue }
                        for (_, value) in fields {
                            if case .string(let text) = value { unused.remove(text) }
                        }
                    }
                }
            }
            for name: String in unused where name.isAssetName || (name.hasPrefix(".") && UUID(uuidString: String(name.dropFirst())) != nil) {
                try? manager.removeItem(at: assets.appending(path: name))
            }
        }
    }
}
