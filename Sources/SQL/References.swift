/// Declares a relationship to one optional value. A context reads or changes its links.
@attached(accessor, names: named(get))
@attached(peer, names: prefixed(`$`), prefixed(_relationship_), prefixed(_Relationship_))
public macro Reference(deleteRule: Relationship.DeleteRule = .nullify) =
    #externalMacro(module: "SQLMacros", type: "ReferenceMacro")

/// Declares the inverse of the target property named by the key path.
@attached(accessor, names: named(get))
@attached(peer, names: prefixed(`$`), prefixed(_relationship_), prefixed(_Relationship_))
public macro Reference<Root>(from inverse: PartialKeyPath<Root>) =
    #externalMacro(module: "SQLMacros", type: "ReferenceMacro")

/// The address of a relationship. Read its values through a database context.
public struct Reference<Target: Codable & Identifiable & SendableMetatype>: Hashable, Sendable where Target.ID: Codable {
    let address: Relationship.Address

    public var inverse: String? { address.field.source }
    public var deleteRule: Relationship.DeleteRule { address.field.rule }

    public init<D>(holder: D.Holder, storage: _RelationshipStorage<D>) where D.Target == Target {
        address = Relationship.Address(holder: holder, field: storage.field)
    }

    public var wrappedValue: Target? {
        address.report(as: Target?.self)
        return nil
    }

    @discardableResult
    public func insert(_ value: Target, using context: Database.Context) throws -> Bool {
        try context.link(value, at: address)
    }

    @discardableResult
    public func remove(_ value: Target, using context: Database.Context) throws -> Bool {
        try context.unlink(value, at: address)
    }

    @discardableResult
    public func remove(using context: Database.Context) throws -> Bool {
        try context.unlink(nil as Target?, at: address)
    }
}

/// Declares a relationship to a collection of values. A context reads or changes its links.
@attached(accessor, names: named(get))
@attached(peer, names: prefixed(`$`), prefixed(_relationship_), prefixed(_Relationship_))
public macro References(deleteRule: Relationship.DeleteRule = .nullify) =
    #externalMacro(module: "SQLMacros", type: "ReferencesMacro")

/// Declares the inverse of the target property named by the key path.
@attached(accessor, names: named(get))
@attached(peer, names: prefixed(`$`), prefixed(_relationship_), prefixed(_Relationship_))
public macro References<Root>(from inverse: PartialKeyPath<Root>) =
    #externalMacro(module: "SQLMacros", type: "ReferencesMacro")

/// The address of a relationship. Read its values through a database context.
public struct References<Target: Codable & Identifiable & SendableMetatype>: Hashable, Sendable where Target.ID: Codable {
    let address: Relationship.Address

    public var inverse: String? { address.field.source }
    public var deleteRule: Relationship.DeleteRule { address.field.rule }

    public init<D>(holder: D.Holder, storage: _RelationshipStorage<D>) where D.Target == Target {
        address = Relationship.Address(holder: holder, field: storage.field)
    }

    public var wrappedValue: [Target] {
        address.report(as: [Target].self)
        return []
    }

    @discardableResult
    public func insert(_ value: Target, using context: Database.Context) throws -> Bool {
        try context.link(value, at: address)
    }

    @discardableResult
    public func remove(_ value: Target, using context: Database.Context) throws -> Bool {
        try context.unlink(value, at: address)
    }
}
