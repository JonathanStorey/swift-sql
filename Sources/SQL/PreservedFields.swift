import Foundation
import Versioning

/// Carries unmodeled properties through one local edit. Identity maps are built at
/// most once per document, and only if an edit reaches an array of objects.
final class PreservedFields {
    private let type: any (Codable & SendableMetatype).Type
    private let original: Data
    private let edited: Data
    private var parents: [JSONSchema] = []
    private var identities: (JSONBDecoder.Identities, JSONBDecoder.Identities)?

    init(type: any (Codable & SendableMetatype).Type, original: Data, edited: Data) {
        self.type = type
        self.original = original
        self.edited = edited
    }

    func complete(
        _ edit: JSONRepresentation, from base: JSONRepresentation, using schema: JSONSchema,
        oldPath: [String] = [], newPath: [String] = []
    ) throws -> JSONRepresentation {
        guard edit != base else { return base }
        switch (schema, base, edit) {
        case (.annotated(let inner, _), _, _), (.optional(let inner), _, _):
            return try complete(edit, from: base, using: inner, oldPath: oldPath, newPath: newPath)
        case (.reference(let name), .object, .object):
            // A recursive child points to an enclosing object. An unresolved
            // anchor must not turn an edit into a lossy replacement.
            guard let parent = parents.last(where: { $0.title == name }) else {
                throw Database.Failure.localMergeConflict
            }
            return try complete(edit, from: base, using: parent, oldPath: oldPath, newPath: newPath)
        case (.object(let properties, _), .object(let old), .object(var new)):
            parents.append(schema)
            defer { parents.removeLast() }
            for (key, value) in old {
                let index = new.firstIndex { $0.key == key }
                if let property = properties.first(where: { $0.key == key }) {
                    // A missing modeled key is an intentional removal.
                    if let index {
                        new[index].value = try complete(new[index].value, from: value, using: property.value,
                                                       oldPath: oldPath + [key], newPath: newPath + [key])
                    }
                } else if index == nil {
                    new.append((key, value))
                }
            }
            return .object(new)
        case (.dictionary(let inner, _), .object, .object(var new)):
            for (index, pair) in new.enumerated() {
                if let value = base[pair.key] {
                    new[index].value = try complete(pair.value, from: value, using: inner,
                                                   oldPath: oldPath + [pair.key], newPath: newPath + [pair.key])
                }
            }
            return .object(new)
        case (.array(let inner), .array(let old), .array(let new)),
             (.set(let inner), .array(let old), .array(let new)):
            guard !old.isEmpty, !new.isEmpty else { return edit }
            if identities == nil {
                let decoder = JSONBDecoder()
                identities = try (decoder.identities(of: type, in: original), decoder.identities(of: type, in: edited))
            }
            let before = identities?.0[oldPath] ?? [:]
            let after = identities?.1[newPath] ?? [:]
            let identified = !before.isEmpty || !after.isEmpty
            var indices: [AnyHashable: Int] = [:]
            if identified {
                for (index, id) in before { indices[id] = index }
                guard indices.count == old.count, Set(after.values).count == new.count else {
                    throw Database.Failure.localMergeConflict
                }
            } else if old.count != new.count { return edit }

            var result = new
            for (index, element) in new.enumerated() {
                let prior: Int
                if identified {
                    guard let id = after[index], let match = indices[id] else { continue }
                    prior = match
                } else {
                    prior = index
                }
                let completed = try complete(element, from: old[prior], using: inner,
                                             oldPath: oldPath + [JSONBIndexKey(intValue: prior).stringValue], newPath: newPath + [JSONBIndexKey(intValue: index).stringValue])
                // Without identity, use positions only to prove that the entire array
                // was untouched. A changed array replaces the old one as a unit.
                if !identified, completed != old[prior] { return edit }
                result[index] = completed
            }
            return .array(result)
        default:
            return edit
        }
    }
}
