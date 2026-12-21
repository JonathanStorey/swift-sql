import Foundation
import Versioning

extension JSONBDecoder {
    /// `edited`, an app's value as its type encoded it, completed with the fields of `original`, the version it was
    /// checked out from, that the type does not model, such as a field a newer app version added; nil when there are
    /// none, so `edited` is already whole.
    ///
    ///     let whole: Data = try JSONBDecoder().complete(edited, from: checkout, using: schema) ?? edited
    ///
    /// The result keeps `edited`'s bytes and order, and appends each object's unmodeled keys after its own, in the
    /// checkout's order, so saving the same value twice writes the same bytes. `entry`'s schema says which keys the
    /// type models, at every depth. A key the type models but `edited` lacks was removed by the app, as an optional
    /// set to nil, and stays removed. Nested objects are completed where both versions have them: in arrays of
    /// `Identifiable` elements by matching ids, computed ones included, as the type's own decoding reads them, and in
    /// other arrays by position, only while the array keeps its length and is otherwise unchanged, since an edit to
    /// an ordinary array replaces it whole. A subtree whose bytes did not change is copied without being visited.
    ///
    /// - Throws: ``Database/Failure/invalidData`` for an object with a key twice or an identified array with an id
    ///   twice, which no version of the type can read back; ``Database/Failure/schemaMismatch`` for a schema reference
    ///   that names no enclosing type, a fault in the inferred schema; or an error reading either version.
    func complete(_ edited: Data, from original: Data, using entry: Database.Schema) throws -> Data? {
        try original.withUnsafeBytes { (lhs: UnsafeRawBufferPointer) throws -> Data? in
            try edited.withUnsafeBytes { (rhs: UnsafeRawBufferPointer) throws -> Data? in
                // Both versions are read in place, and only the completed bytes are copied out.
                let old: JSONBDecoding = JSONBDecoding(bytes: lhs.assumingMemoryBound(to: UInt8.self))
                let new: JSONBDecoding = JSONBDecoding(bytes: rhs.assumingMemoryBound(to: UInt8.self))
                let output: JSONBEncoding = JSONBEncoding()
                output.bytes.reserveCapacity(max(lhs.count, rhs.count))
                // The objects enclosing the one being completed, innermost last, which a recursive type's reference
                // names.
                var parents: [JSONSchema] = []
                // Whether any unmodeled key was carried over.
                var carried: Bool = false

                // An array's elements, each with where it starts and, in an array of `Identifiable` values, its id,
                // read by decoding the whole version as the type once, so computed ids and coding keys are the type's
                // own.
                func items(of array: JSONBElement, in version: JSONBDecoding) throws -> [(start: Int, value: JSONBElement, id: AnyHashable?)] {
                    if version.identities == nil {
                        version.identities = [:]
                        _ = try version.read(entry.type, from: try version.element(at: 0, end: version.bytes.count, codingPath: []), at: [])
                    }
                    var items: [(start: Int, value: JSONBElement, id: AnyHashable?)] = []
                    var offset: Int = array.payload.lowerBound
                    while offset < array.payload.upperBound {
                        let value: JSONBElement = try version.element(at: offset, end: array.payload.upperBound, codingPath: [])
                        items.append((start: offset, value: value, id: version.identities?[offset]))
                        offset = value.payload.upperBound
                    }
                    return items
                }

                // Writes `edit`, which starts at `start` in `new` with its key when it has one, completed from `base`,
                // the same place in `old`, as `schema` describes it.
                func append(_ base: JSONBElement, _ edit: JSONBElement, at start: Int, using schema: JSONSchema) throws {
                    let bytes: Slice<UnsafeBufferPointer<UInt8>> = new.bytes[start..<edit.payload.upperBound]
                    // A scalar, a change of kind, or an unchanged subtree is written as the app encoded it.
                    guard base.type == edit.type, edit.type == ElementType.object || edit.type == ElementType.array,
                          !old.bytes[base.payload].elementsEqual(new.bytes[edit.payload]) else {
                        output.bytes.append(contentsOf: bytes)
                        return
                    }
                    switch schema {
                    case .annotated(let inner, _), .optional(let inner):
                        try append(base, edit, at: start, using: inner)
                    case .reference(let name):
                        // A recursive type's schema names itself rather than nesting forever, so a reference names an
                        // enclosing object. One that names none is a fault in the inferred schema, not in the data.
                        guard let parent: JSONSchema = parents.last(where: { (parent: JSONSchema) -> Bool in parent.title == name }) else {
                            throw Database.Failure.schemaMismatch
                        }
                        try append(base, edit, at: start, using: parent)
                    case .object(let properties, _) where edit.type == ElementType.object:
                        parents.append(schema)
                        defer { parents.removeLast() }
                        try object(base, edit) { (name: String) -> JSONSchema? in
                            properties.first { (property: (key: String, value: JSONSchema)) -> Bool in property.key == name }?.value
                        }
                    case .dictionary(let value, _) where edit.type == ElementType.object:
                        try object(base, edit) { (_: String) -> JSONSchema? in value }
                    case .array(let inner) where edit.type == ElementType.array, .set(let inner) where edit.type == ElementType.array:
                        try array(base, edit, at: start, using: inner)
                    default:
                        output.bytes.append(contentsOf: bytes)
                    }
                }

                // Writes the object `edit`, each of its keys completed from the same key in `base`, then `base`'s keys
                // that `field` says the type does not model.
                func object(_ base: JSONBElement, _ edit: JSONBElement, field: (String) -> JSONSchema?) throws {
                    let opened: (depth: Int, start: Int) = output.openContainer(ElementType.object)
                    // The checkout's keys: where each entry starts, and its value.
                    var original: [String: (start: Int, value: JSONBElement)] = [:]
                    var offset: Int = base.payload.lowerBound
                    while offset < base.payload.upperBound {
                        let key: JSONBElement = try old.element(at: offset, end: base.payload.upperBound, codingPath: [])
                        let value: JSONBElement = try old.element(at: key.payload.upperBound, end: base.payload.upperBound, codingPath: [])
                        guard original.updateValue((start: offset, value: value), forKey: try old.string(key, at: [])) == nil else {
                            throw Database.Failure.invalidData
                        }
                        offset = value.payload.upperBound
                    }
                    offset = edit.payload.lowerBound
                    while offset < edit.payload.upperBound {
                        let key: JSONBElement = try new.element(at: offset, end: edit.payload.upperBound, codingPath: [])
                        let value: JSONBElement = try new.element(at: key.payload.upperBound, end: edit.payload.upperBound, codingPath: [])
                        let name: String = try new.string(key, at: [])
                        if let prior: (start: Int, value: JSONBElement) = original.removeValue(forKey: name),
                           value.type == ElementType.array || value.type == ElementType.object, let inner: JSONSchema = field(name) {
                            output.bytes.append(contentsOf: new.bytes[offset..<key.payload.upperBound])
                            try append(prior.value, value, at: key.payload.upperBound, using: inner)
                        } else {
                            output.bytes.append(contentsOf: new.bytes[offset..<value.payload.upperBound])
                        }
                        offset = value.payload.upperBound
                    }
                    // A modeled key the edit lacks was removed by the app. The rest follow in the checkout's order.
                    let unmodeled: [(key: String, value: (start: Int, value: JSONBElement))] = original
                        .filter { (entry: (key: String, value: (start: Int, value: JSONBElement))) -> Bool in field(entry.key) == nil }
                        .sorted { (lhs: (key: String, value: (start: Int, value: JSONBElement)), rhs: (key: String, value: (start: Int, value: JSONBElement))) -> Bool in lhs.value.start < rhs.value.start }
                    for (_, entry): (String, (start: Int, value: JSONBElement)) in unmodeled {
                        output.bytes.append(contentsOf: old.bytes[entry.start..<entry.value.payload.upperBound])
                        carried = true
                    }
                    output.close(downTo: opened.depth)
                }

                // Writes the array `edit`, which starts at `start`, each element completed from its match in `base`.
                func array(_ base: JSONBElement, _ edit: JSONBElement, at start: Int, using inner: JSONSchema) throws {
                    let edited: Slice<UnsafeBufferPointer<UInt8>> = new.bytes[start..<edit.payload.upperBound]
                    switch inner {
                    case .boolean, .string, .integer, .number, .null:
                        // Scalar elements have no keys to carry.
                        output.bytes.append(contentsOf: edited)
                        return
                    default:
                        guard !base.payload.isEmpty, !edit.payload.isEmpty else {
                            output.bytes.append(contentsOf: edited)
                            return
                        }
                    }
                    let before: [(start: Int, value: JSONBElement, id: AnyHashable?)] = try items(of: base, in: old)
                    let after: [(start: Int, value: JSONBElement, id: AnyHashable?)] = try items(of: edit, in: new)
                    let identified: Bool = before.contains { (item: (start: Int, value: JSONBElement, id: AnyHashable?)) -> Bool in item.id != nil }
                        || after.contains { (item: (start: Int, value: JSONBElement, id: AnyHashable?)) -> Bool in item.id != nil }
                    var byID: [AnyHashable: JSONBElement] = [:]
                    if identified {
                        for item: (start: Int, value: JSONBElement, id: AnyHashable?) in before {
                            guard let id: AnyHashable = item.id, byID.updateValue(item.value, forKey: id) == nil else {
                                throw Database.Failure.invalidData
                            }
                        }
                        guard Set(after.compactMap { (item: (start: Int, value: JSONBElement, id: AnyHashable?)) -> AnyHashable? in item.id }).count == after.count else {
                            throw Database.Failure.invalidData
                        }
                    } else if before.count != after.count {
                        // An ordinary array that changed length was replaced.
                        output.bytes.append(contentsOf: edited)
                        return
                    }

                    let carriedBefore: Bool = carried
                    let opened: (depth: Int, start: Int) = output.openContainer(ElementType.array)
                    for (index, item): (Int, (start: Int, value: JSONBElement, id: AnyHashable?)) in after.enumerated() {
                        let prior: JSONBElement? = identified ? item.id.flatMap { (id: AnyHashable) -> JSONBElement? in byID[id] } : before[index].value
                        if let prior {
                            try append(prior, item.value, at: item.start, using: inner)
                        } else {
                            output.bytes.append(contentsOf: new.bytes[item.start..<item.value.payload.upperBound])
                        }
                    }
                    output.close(downTo: opened.depth)
                    // Matching by position holds only for an array the app left as it was, but for the keys carried:
                    // compared as values, so key order does not count, any other edit replaces the array whole.
                    if !identified {
                        let completed: Data = Data(output.bytes[opened.start...])
                        if try JSONBDecoder().decode(JSONRepresentation.self, from: completed) != old.representation(base, at: []) {
                            output.bytes.removeSubrange(opened.start...)
                            output.bytes.append(contentsOf: edited)
                            carried = carriedBefore
                        }
                    }
                }

                try append(old.element(at: 0, end: lhs.count, codingPath: []), new.element(at: 0, end: rhs.count, codingPath: []), at: 0, using: entry.schema)
                return carried ? Data(output.bytes) : nil
            }
        }
    }
}
