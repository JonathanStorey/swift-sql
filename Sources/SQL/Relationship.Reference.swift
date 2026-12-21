import Foundation
import Versioning

extension Relationship {
    /// One reference between two values, stored as its own row.
    ///
    /// The source is the value whose property is answered, or answers nothing, such as a folder's `notes`, and the
    /// target is the value it points at, with the property answering it with `from:`, such as a note's `folder`. A
    /// target with no property is the target of a one-sided reference, which its type knows nothing of.
    ///
    /// ```json
    /// {"id": "…", "source": {"type": "Folder", "path": "notes", "id": "\"f1\""},
    ///  "target": {"type": "Note", "path": "folder", "id": "\"n1\""}, "timestamp": "…"}
    /// ```
    ///
    /// The id is the checksum of the source, then the target, so the same reference always makes the same row. A path's
    /// property is part of it, so a one-sided reference from `Note.tags` to `Tag` and a relationship from `Note.tags`
    /// to `Tag.notes` between the same two values are different rows. The timestamp is not part of it: it only orders
    /// references on a to-many side, so references are appended and never reordered. The kind of relationship is not
    /// stored: the schemas say it.
    ///
    /// A property that is its own other side, such as `Contact.friends`, is both source and target, so its reference
    /// puts the lesser id first, and references from either end are the same row.
    struct Reference: Identifiable, Codable, Sendable {
        /// One value in a reference, and the property that holds it.
        struct Path: Codable, Hashable, Sendable {
            /// The value's type name, such as `"Note"`.
            let type: String
            /// The property holding the reference, such as `"tags"`, or `nil` when the type declares nothing for it.
            let path: String?
            /// The value's id as canonical JSON text, so a schema can record it and an index can match it exactly,
            /// whatever the key order of a composite id.
            let id: String

            /// The path to the value of `type` whose id is `id`, held by its property `path`.
            init(type: String, path: String?, id: JSONRepresentation) {
                self.type = type
                self.path = path
                self.id = id.referenceText
            }

            /// The side's name, such as `"Note.tags"`, or the type alone, such as `"Tag"`, when no property holds it.
            var name: String {
                path.map { "\(type).\($0)" } ?? type
            }
        }

        /// The checksum of the source, then the target.
        let id: UUID
        /// The value whose property is answered, or answers nothing.
        let source: Path
        /// The value the source points at.
        let target: Path
        /// When the reference was made, which orders it among the references on a to-many side.
        let timestamp: Timestamp

        /// The reference from `source` to `target`, made at `timestamp`. Two ends of one property are put in order of
        /// their ids.
        ///
        /// - Precondition: `source` and `target` differ, and `source` has a property.
        init(source: Path, target: Path, timestamp: Timestamp = Timestamp()) {
            precondition(source != target, "A reference joins two different paths.")
            precondition(source.path != nil, "A reference's source has a property.")
            self.init(unchecked: source, target: target, timestamp: timestamp)
        }

        /// The reference from `source` to `target`, as ``init(source:target:timestamp:)`` makes it, without its checks.
        private init(unchecked source: Path, target: Path, timestamp: Timestamp) {
            let isOneProperty: Bool = source.type == target.type && source.path == target.path
            let ends: [Path] = isOneProperty && target.id < source.id ? [target, source] : [source, target]
            self.source = ends[0]
            self.target = ends[1]
            self.timestamp = timestamp
            id = ends.checksum().uuid
        }
    }
}

extension Relationship.Reference.Path: Digestible {
    func digest(into digester: inout Digester) {
        digester.combine(type)
        digester.combine(path)
        digester.combine(id)
    }
}

extension Relationship.Reference {
    /// Reads the source and target and derives the id from them, so the id always matches its paths. The stored id is
    /// read only so the schema declares it.
    ///
    /// The paths are not checked, since recording a schema decodes placeholders for both. Whoever reads a reference
    /// checks that it holds the value it reads from, as ``Reference`` does.
    init(from decoder: any Decoder) throws {
        let container: KeyedDecodingContainer<CodingKeys> = try decoder.container(keyedBy: CodingKeys.self)
        _ = try container.decode(UUID.self, forKey: .id)
        self.init(unchecked: try container.decode(Path.self, forKey: .source),
                  target: try container.decode(Path.self, forKey: .target),
                  timestamp: try container.decode(Timestamp.self, forKey: .timestamp))
    }

    private enum CodingKeys: String, CodingKey {
        case id, source, target, timestamp
    }
}

/// Two versions of one reference differ only in when it was made, since its id is the checksum of its ends, so a
/// conflict keeps the later one. Its timestamp is its place on a to-many side, so the place it was last given wins, as
/// when the app moves a reference by removing it and adding it again. A version only one side changed is that side's.
extension Relationship.Reference: Mergeable {
    func merging(with theirs: Self, from base: Self) -> Self {
        if theirs.timestamp == base.timestamp { return self }
        if timestamp == base.timestamp { return theirs }
        return merging(with: theirs)
    }

    func merging(with theirs: Self) -> Self {
        theirs.timestamp > timestamp ? theirs : self
    }
}

extension JSONRepresentation {
    /// The id as a reference keeps it: compact JSON with sorted keys, so a composite id reads the same whatever order
    /// its type encodes its keys in, and SQL compares it as text, through an index on a reference's ends.
    ///
    /// A string of plain ASCII and an integer, nearly every id, are written directly. SQLite asks for this once per row
    /// a relationship test reads, through `reference_id`, where a `JSONEncoder` costs more than the rest of the test.
    var referenceText: String {
        if case .string(let text) = self, text.utf8.allSatisfy({ (byte: UInt8) -> Bool in byte >= 0x20 && byte < 0x7F && byte != UInt8(ascii: "\"") && byte != UInt8(ascii: "\\") }) {
            return "\"" + text + "\""
        }
        if case .number(let text) = self, let integer: Int64 = Int64(text) { return String(integer) }
        let encoder: JSONEncoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data: Data = try? encoder.encode(self) else { preconditionFailure("An id \(self) that is not JSON.") }
        return String(decoding: data, as: UTF8.self)
    }
}
