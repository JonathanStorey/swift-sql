import Foundation
import Versioning

/// Copy unmodeled key/value slices from the checkout, leaving scalar encodings intact.
/// Both decoders borrow their buffers only inside `complete`. Only owned bytes escape.
private final class PreservedFields {
    let old: JSONBDecoding
    let new: JSONBDecoding
    let entry: Database.Schema
    let output = JSONBEncoding()
    var parents: [JSONSchema] = []
    var carried = false

    init(old: JSONBDecoding, new: JSONBDecoding, entry: Database.Schema) {
        self.old = old
        self.new = new
        self.entry = entry
        output.bytes.reserveCapacity(max(old.bytes.count, new.bytes.count))
    }

    /// Splice into the draft in its encoded order. Unchanged subtrees and new
    /// properties can pass straight through without visiting their children.
    func append(_ base: JSONBElement, _ edit: JSONBElement, at start: Int, using schema: JSONSchema) throws {
        let bytes = new.bytes[start..<edit.payload.upperBound]
        guard base.type == edit.type, edit.type == ElementType.object || edit.type == ElementType.array,
              !old.bytes[base.payload].elementsEqual(new.bytes[edit.payload]) else {
            output.bytes.append(contentsOf: bytes)
            return
        }
        switch schema {
        case .annotated(let inner, _), .optional(let inner):
            try append(base, edit, at: start, using: inner)
        case .reference(let name):
            // A recursive type's schema names itself rather than nesting forever, so a reference names an enclosing
            // object. One that names none is a fault in the inferred schema, not in the data: the type cannot
            // describe the value.
            guard let parent = parents.last(where: { $0.title == name }) else {
                throw Database.Failure.schemaMismatch
            }
            try append(base, edit, at: start, using: parent)
        case .object(let properties, _) where edit.type == ElementType.object:
            parents.append(schema)
            defer { parents.removeLast() }
            try object(base, edit) { name in properties.first { $0.key == name }?.value }
        case .dictionary(let value, _) where edit.type == ElementType.object:
            try object(base, edit) { _ in value }
        case .array(let inner) where edit.type == ElementType.array,
             .set(let inner) where edit.type == ElementType.array:
            try array(base, edit, at: start, using: inner)
        default:
            output.bytes.append(contentsOf: bytes)
        }
    }

    private func object(_ base: JSONBElement, _ edit: JSONBElement, field: (String) -> JSONSchema?) throws {
        let opened = output.openContainer(ElementType.object)
        var original: [String: (Int, JSONBElement)] = [:]
        var i = base.payload.lowerBound
        while i < base.payload.upperBound {
            let key = try old.element(at: i, end: base.payload.upperBound, codingPath: [])
            let value = try old.element(at: key.payload.upperBound, end: base.payload.upperBound, codingPath: [])
            let name = try old.string(key, at: [])
            guard original.updateValue((i, value), forKey: name) == nil else {
                throw Database.Failure.invalidData
            }
            i = value.payload.upperBound
        }
        i = edit.payload.lowerBound
        while i < edit.payload.upperBound {
            let key = try new.element(at: i, end: edit.payload.upperBound, codingPath: [])
            let value = try new.element(at: key.payload.upperBound, end: edit.payload.upperBound, codingPath: [])
            let name = try new.string(key, at: [])
            if let (_, prior) = original.removeValue(forKey: name),
               value.type == ElementType.array || value.type == ElementType.object, let inner = field(name) {
                output.bytes.append(contentsOf: new.bytes[i..<key.payload.upperBound])
                try append(prior, value, at: key.payload.upperBound, using: inner)
            } else {
                output.bytes.append(contentsOf: new.bytes[i..<value.payload.upperBound])
            }
            i = value.payload.upperBound
        }
        // Omitted modeled keys are intentional removals. Retain the checkout's
        // ordering among the others for stable bytes on repeated saves.
        for (name, pair) in original.sorted(by: { $0.value.0 < $1.value.0 }) where field(name) == nil {
            output.bytes.append(contentsOf: old.bytes[pair.0..<pair.1.payload.upperBound])
            carried = true
        }
        output.close(downTo: opened.depth)
    }

    private func array(_ base: JSONBElement, _ edit: JSONBElement, at start: Int, using inner: JSONSchema) throws {
        let edited = new.bytes[start..<edit.payload.upperBound]
        guard !base.payload.isEmpty, !edit.payload.isEmpty else {
            output.bytes.append(contentsOf: edited)
            return
        }
        switch inner {
        case .boolean, .string, .integer, .number, .null:
            // Scalar elements have no object keys to carry.
            output.bytes.append(contentsOf: edited)
            return
        default: break
        }
        try old.indexIdentities(entry.type)
        try new.indexIdentities(entry.type)
        let before = try old.items(base)
        let after = try new.items(edit)
        let identified = before.contains { $0.id != nil } || after.contains { $0.id != nil }
        var byID: [AnyHashable: JSONBElement] = [:]
        if identified {
            for item in before {
                guard let id = item.id, byID.updateValue(item.value, forKey: id) == nil else {
                    throw Database.Failure.invalidData
                }
            }
            guard Set(after.compactMap(\.id)).count == after.count else {
                throw Database.Failure.invalidData
            }
        } else if before.count != after.count {
            output.bytes.append(contentsOf: edited)
            return
        }

        let previouslyCarried = carried
        let opened = output.openContainer(ElementType.array)
        for (index, item) in after.enumerated() {
            if let prior = identified ? item.id.flatMap({ byID[$0] }) : before[index].value {
                try append(prior, item.value, at: item.start, using: inner)
            } else {
                output.bytes.append(contentsOf: new.bytes[item.start..<item.value.payload.upperBound])
            }
        }
        output.close(downTo: opened.depth)
        // Index matching is only proof of an untouched ordinary array. Any edit
        // replaces that entire array. Compare structurally to ignore key order.
        if !identified {
            let completed = Data(output.bytes[opened.start...])
            if try JSONBDecoder().decode(JSONRepresentation.self, from: completed) != old.representation(base, at: []) {
                output.bytes.removeSubrange(opened.start...)
                output.bytes.append(contentsOf: edited)
                carried = previouslyCarried
            }
        }
    }
}

private extension JSONBDecoding {
    /// Match the actual Swift IDs, including computed ones. Cache by the element's
    /// byte offset so nested arrays never need to construct or hash coding paths.
    func indexIdentities(_ type: any Decodable.Type) throws {
        guard identities == nil else { return }
        identities = [:]
        let root = try element(at: 0, end: bytes.count, codingPath: [])
        _ = try read(type, from: root, at: [])
    }

    typealias Item = (start: Int, value: JSONBElement, id: AnyHashable?)

    func items(_ array: JSONBElement) throws -> [Item] {
        var result: [Item] = []
        var offset = array.payload.lowerBound
        while offset < array.payload.upperBound {
            let value = try element(at: offset, end: array.payload.upperBound, codingPath: [])
            result.append((offset, value, identities?[offset]))
            offset = value.payload.upperBound
        }
        return result
    }
}

extension JSONBDecoder {
    /// Nil means no unmodeled fields were carried, so the original edit is sufficient.
    func complete(_ edited: Data, from original: Data, using entry: Database.Schema) throws -> Data? {
        try original.withUnsafeBytes { (lhs: UnsafeRawBufferPointer) in
            try edited.withUnsafeBytes { (rhs: UnsafeRawBufferPointer) in
                let old = JSONBDecoding(bytes: lhs.assumingMemoryBound(to: UInt8.self))
                let new = JSONBDecoding(bytes: rhs.assumingMemoryBound(to: UInt8.self))
                let fields = PreservedFields(old: old, new: new, entry: entry)
                try fields.append(old.element(at: 0, end: lhs.count, codingPath: []),
                                  new.element(at: 0, end: rhs.count, codingPath: []), at: 0, using: entry.schema)
                return fields.carried ? Data(fields.output.bytes) : nil
            }
        }
    }
}
