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

    /// The property on `Target` this one answers, its `from:`, or nil when it answers none.
    public var inverse: String? { address.field.source }
    /// What deleting the holder does to the targets, as the attribute says.
    public var deleteRule: Relationship.DeleteRule { address.field.rule }

    /// The property `storage` describes, of `holder`: what the macro's `$` property returns.
    public init<D>(holder: D.Holder, storage: _RelationshipStorage<D>) where D.Target == Target {
        address = Relationship.Address(holder: holder, field: storage.field)
    }

    /// Always nil: a model holds no related value. Reading it inside a context call names the property.
    public var wrappedValue: Target? {
        address.report(as: Target?.self)
        return nil
    }

    /// Adds a reference to `value` through `context`, as ``Database/Context`` does for the property itself.
    @discardableResult
    public func insert(_ value: Target, using context: Database.Context) throws -> Bool {
        try context.link(value, at: address)
    }

    /// Removes the reference to `value` through `context`.
    @discardableResult
    public func remove(_ value: Target, using context: Database.Context) throws -> Bool {
        try context.unlink(value, at: address)
    }

    /// Clears the reference through `context`, whatever it points at.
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

    /// The property on `Target` this one answers, its `from:`, or nil when it answers none.
    public var inverse: String? { address.field.source }
    /// What deleting the holder does to the targets, as the attribute says.
    public var deleteRule: Relationship.DeleteRule { address.field.rule }

    /// The property `storage` describes, of `holder`: what the macro's `$` property returns.
    public init<D>(holder: D.Holder, storage: _RelationshipStorage<D>) where D.Target == Target {
        address = Relationship.Address(holder: holder, field: storage.field)
    }

    /// Always empty: a model holds no related values. Reading it inside a context call names the property.
    public var wrappedValue: [Target] {
        address.report(as: [Target].self)
        return []
    }

    /// Adds a reference to `value` through `context`, as ``Database/Context`` does for the property itself.
    @discardableResult
    public func insert(_ value: Target, using context: Database.Context) throws -> Bool {
        try context.link(value, at: address)
    }

    /// Removes the reference to `value` through `context`.
    @discardableResult
    public func remove(_ value: Target, using context: Database.Context) throws -> Bool {
        try context.unlink(value, at: address)
    }
}
