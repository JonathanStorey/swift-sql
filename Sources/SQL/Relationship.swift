import Foundation
import Synchronization
public import Versioning

/// The types `@Reference` and `@References` use.
///
/// A property that another property answers with `from:`, as `Note.folder` answers `Folder.notes`, is a relationship
/// between the two, and their two shapes decide its kind: many answered by one is one-to-many, one by one is
/// one-to-one, and many by many is many-to-many. A property nothing answers is one-sided: its target knows nothing of
/// it.
///
/// `deleteRule` says what deleting the holder does, and only a side without `from:` has one. The pairing checks it:
/// `.cascade` needs an answer that holds one, so that each target belongs to this holder alone. A target others may
/// hold too, such as a tag, takes `.deleteOrphans`, which any reference can have.
public enum Relationship {

    /// What deleting a value does to the values its reference points at. `.nullify` and `.cascade` mean what they
    /// mean in SwiftData.
    public enum DeleteRule: String, Hashable, Sendable {
        /// The references are deleted, so the targets simply lose their reference back. The default, and what happens
        /// to every reference of a deleted value anyway.
        case nullify
        /// The references and the targets are deleted, and each target's own rules follow. Only a reference whose
        /// answer holds one can cascade, so that each target belongs to this holder alone.
        case cascade
        /// The references are deleted, then each target nothing else refers to is deleted too, by its own rules, as
        /// Hibernate's `orphanRemoval` does. A target another value still holds, through any property, stays.
        ///
        /// A relationship counts from either side, so a tag stays while any note holds it, and while a property of
        /// its own answers a value that stays. A one-sided reference counts only for its target: a value's own
        /// one-sided references never keep it.
        ///
        /// Removing a reference from a `@Reference` or `@References` property under this rule lets go of its
        /// target the same way: when the context saves, or the transaction ends, a target nothing holds is deleted.
        /// So a value moved from one holder to another within one save stays. `.cascade` and `.nullify` act only on
        /// deleting the holder.
        case deleteOrphans
    }
}

public protocol _RelationshipDescription {
    /// The type holding the property.
    associatedtype Holder: Codable & Identifiable & Sendable where Holder.ID: Codable
    /// The type the property points at.
    associatedtype Target: Codable & Identifiable & SendableMetatype where Target.ID: Codable
    /// The property's name, such as `"tags"`.
    static var name: String { get }
    /// Whether the property holds many values.
    static var isMany: Bool { get }
    /// What deleting the holder does to its targets.
    static var deleteRule: Relationship.DeleteRule { get }
    /// The property on `Target` this property answers, its `from:`, such as `"notes"`, `"self"` for its own other side,
    /// or `nil` when it answers nothing.
    static var source: String? { get }
}

/// The macro's marker supplies schema metadata without adding a key to the document.
public struct _RelationshipStorage<Description: _RelationshipDescription>: Hashable, Sendable, Codable {
    public init() {}
    public init(from decoder: any Decoder) throws {}
    public func encode(to encoder: any Encoder) throws {
        var container: any SingleValueEncodingContainer = encoder.singleValueContainer()
        try container.encodeNil()
    }
}

extension KeyedDecodingContainer {
    public func decode<D>(_ type: _RelationshipStorage<D>.Type, forKey key: Key) throws -> _RelationshipStorage<D> {
        try decodeIfPresent(type, forKey: key) ?? type.init()
    }
}

extension KeyedEncodingContainer {
    public mutating func encode<D>(_ value: _RelationshipStorage<D>, forKey key: Key) throws {}
}

/// The holder's schema records the property as `x-reference`, as Swift declares it, such as
/// `"Note.tags: References<Tag>"` or `"Note.folder: Reference<Folder>"`, then `x-source` on an answering side and
/// `x-delete-rule` when it is not `nullify`.
extension _RelationshipStorage: JSONAnnotatable {
    public static var annotations: Set<JSONAnnotation> {
        let target: String = String(describing: Description.Target.self)
        let property: String = "\(String(describing: Description.Holder.self)).\(Description.name)"
        var annotations: Set<JSONAnnotation> = [
            .keyword("reference", values: ["\(property): \(Description.isMany ? "References<\(target)>" : "Reference<\(target)>")"]),
        ]
        if let source = Description.source {
            annotations.insert(.keyword("source", values: [source]))
        }
        if Description.deleteRule != .nullify {
            annotations.insert(.keyword("delete-rule", values: [Description.deleteRule.rawValue]))
        }
        return annotations
    }
}

private protocol RelationshipMarker {
    var field: Relationship.Field { get }
}

extension _RelationshipStorage: RelationshipMarker {
    var field: Relationship.Field {
        Relationship.Field(name: Description.name, many: Description.isMany, rule: Description.deleteRule,
                           source: Description.source, target: Description.Target.self)
    }
}

extension Relationship {
    typealias Model = Codable & SendableMetatype

    struct Field: Sendable {
        let name: String
        let many: Bool
        let rule: DeleteRule
        let source: String?
        let target: any Model.Type

        func inverse(on holder: String) throws -> Field? {
            if source == "self" {
                guard Database.tableName(for: target) == holder else {
                    throw DatabaseError(code: 20, message: "A self relationship must point to its own type.")
                }
                return self
            }
            let matches: [Field] = Relationship.fields(target).filter { (field: Field) -> Bool in
                Database.tableName(for: field.target) == holder && (source.map { field.name == $0 } ?? (field.source == name))
            }
            guard matches.count <= 1, source == nil || (!matches.isEmpty && matches.first?.source == nil),
                  rule != .cascade || matches.first?.many == false,
                  matches.first?.rule != .cascade || !many else {
                throw DatabaseError(code: 20, message: "Invalid inverse or delete rule for \(holder).\(name).")
            }
            return matches.first
        }
    }

    /// The `@Reference` and `@References` properties of `type`, read once per type from a placeholder value's
    /// markers and kept: every link, unlink and predicate over the type asks. A type with none has an empty list.
    static func fields<T: Decodable>(_ type: T.Type) -> [Field] {
        let key: ObjectIdentifier = ObjectIdentifier(type)
        if let kept: [Field] = knownFields.withLock({ (known: inout [ObjectIdentifier: [Field]]) -> [Field]? in known[key] }) { return kept }
        let found: [Field] = (try? JSONSchema.placeholder(for: type).value).map { (value: T) -> [Field] in
            Mirror(reflecting: value).children.compactMap { ($0.value as? any RelationshipMarker)?.field }
        } ?? []
        knownFields.withLock { (known: inout [ObjectIdentifier: [Field]]) -> Void in known[key] = found }
        return found
    }

    /// What ``fields(_:)`` found, by type.
    private static let knownFields: Mutex<[ObjectIdentifier: [Field]]> = Mutex([:])

    /// Reading the generated getter names one property without putting its values in the holder.
    struct Address: Hashable, Sendable {
        var source: Reference.Path
        let field: Field
        var ensureHolder: (@Sendable (Database.Context) throws -> Void)?

        init<H: Codable & Identifiable & Sendable>(holder: H, field: Field) where H.ID: Codable {
            source = Reference.Path(type: Database.tableName(for: H.self), path: field.name,
                                    id: Database.Row.ID(key: holder.id, of: H.self))
            self.field = field
            ensureHolder = { context in
                if try context.fetch(H.self, id: holder.id) == nil { context.insert(holder) }
            }
        }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.source == rhs.source }
        func hash(into hasher: inout Hasher) { hasher.combine(source) }

        final class Reading: Sendable { let values: Mutex<[(Address, ObjectIdentifier)]> = Mutex([]) }
        @TaskLocal static var reading: Reading?

        func report(as type: Any.Type) {
            Self.reading?.values.withLock { $0.append((self, ObjectIdentifier(type))) }
        }

        static func capture<T>(as expected: Any.Type = T.self, _ read: () throws -> T) throws -> Address {
            let recorded: Reading = Reading()
            _ = try $reading.withValue(recorded, operation: read)
            return try recorded.values.withLock { values in
                guard values.count == 1, values[0].1 == ObjectIdentifier(expected) else {
                    throw DatabaseError(code: 20, message: "Expected one @Reference or @References property.")
                }
                return values[0].0
            }
        }
    }
}
