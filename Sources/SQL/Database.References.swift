import Foundation
import Synchronization
import Versioning

extension Database.Context {
    private typealias Link = Relationship.Reference

    private func matching(_ end: Link.Path) -> Predicate<Link> {
        // An OR across the two directions can use a separate index for each.
        for side: String in ["source", "target"] {
            let columns: [String] = ["type", "id", "path"].map { key in
                "(\(Database.Connection.document) ->> '$.\(side).\(key)') COLLATE SWIFT"
            }
            container.index(columns, on: Database.tableName(for: Link.self))
        }
        let type: String = end.type
        let id: String = end.id
        let path: String? = end.path
        return #Predicate {
            ($0.source.type == type && $0.source.id == id && $0.source.path == path) ||
            ($0.target.type == type && $0.target.id == id && $0.target.path == path)
        }
    }

    private func links(at end: Link.Path) throws -> [Link] {
        try fetch(Link.self, where: matching(end))
    }

    func link<T: Codable & Identifiable & SendableMetatype>(_ value: T, at address: Relationship.Address) throws -> Bool where T.ID: Codable {
        let field: Relationship.Field = address.field
        let near: Link.Path = address.source
        let inverse: Relationship.Field? = try field.inverse(on: near.type)
        let far: Link.Path = Link.Path(type: Database.tableName(for: T.self), path: inverse?.name,
                                      id: Database.Row.ID(key: value.id, of: T.self))
        guard near != far else { return false }
        let link: Link = field.source == nil ? Link(source: near, target: far) : Link(source: far, target: near)
        guard try fetch(Link.self, id: link.id) == nil else { return false }
        let displaced: [Link] = try (field.many ? [] : links(at: near)) + (inverse?.many == false ? links(at: far) : [])
        try address.ensureHolder?(self)
        if try fetch(T.self, id: value.id) == nil { insert(value) }
        for previous: Link in displaced { try release(previous, at: address) }
        insert(link)
        // A second context can save a different target between checkout and commit.
        if !field.many || inverse?.many == false {
            drafts.connection.withLock { drafts in
                if !field.many { drafts.exclusive[near] = link.id }
                if inverse?.many == false { drafts.exclusive[far] = link.id }
            }
        }
        return true
    }

    func unlink<T: Codable & Identifiable>(_ value: T?, at address: Relationship.Address) throws -> Bool where T.ID: Codable {
        let id: String? = value.map { Database.Row.ID(key: $0.id, of: T.self).referenceText }
        var changed: Bool = false
        for link: Link in try links(at: address.source) {
            let other: Link.Path = link.source == address.source ? link.target : link.source
            if let id, other.id != id { continue }
            try release(link, at: address)
            changed = true
        }
        return changed
    }

    private func release(_ link: Link, at address: Relationship.Address) throws {
        let field: Relationship.Field = address.field
        let owner: Relationship.Field? = try field.source == nil ? field : field.inverse(on: address.source.type)
        drafts.connection.withLock { drafts in
            if let owner, owner.rule == .deleteOrphans {
                drafts.released[Relationship.Endpoint(link.target)] = owner.target
            }
            for end in [link.source, link.target] where drafts.exclusive[end] == link.id {
                drafts.exclusive[end] = nil
            }
        }
        delete(Link.self, id: link.id)
    }

    private func values<T: Codable & Identifiable & SendableMetatype>(_ type: T.Type, at address: Relationship.Address) throws -> [T] where T.ID: Codable {
        let end: Link.Path = address.source
        try requireOpen()
        let predicate: PredicateSQL = try PredicateSQL(matching(end), on: Database.Connection.document)
        // Hold a single read snapshot across the links and their targets. A concurrent save must not mix
        // one version of the relationship with a different version of its values.
        typealias Entry = (row: Database.Row, draft: Bool)
        return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> [T] in
            let rows: [Entry] = try drafts.snapshot { (drafts: inout Database.Connection) throws -> [Entry] in
                let table: String = try update(Link.self, drafts: &drafts)
                let links: [Link] = try drafts.fetch(Link.self, in: table, where: predicate, orderedBy: [], limit: nil)
                let ordered: [Link] = links.sorted { (lhs: Link, rhs: Link) -> Bool in
                    if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
                    return (lhs.source == end ? lhs.target : lhs.source).id < (rhs.source == end ? rhs.target : rhs.source).id
                }
                let schema: Database.Schema = drafts.draftSchema(for: type)
                var result: [Entry] = []
                for link: Link in ordered {
                    let other: Link.Path = link.source == end ? link.target : link.source
                    guard other.type == schema.table,
                          let id: T.ID = try? JSONDecoder().decode(T.ID.self, from: Data(other.id.utf8)) else { continue }
                    let key: Database.Row.ID = Database.Row.ID(key: id, of: type)
                    if drafts.changed.contains(schema.table), let draft = try drafts.fetch(id: key, in: schema.table) {
                        result.append((draft, true))
                    } else if let row = try drafts.fetch(id: key, in: schema.table, of: "container") {
                        result.append((row, false))
                    }
                }
                return result
            }
            let schema: Database.Schema = drafts.draftSchema(for: type)
            return rows.compactMap { (entry: Entry) -> T? in
                let value: T? = entry.draft ? try? entry.row.decode(type) : entry.row.read(type, using: schema)
                guard let value, Database.Row.matches(value, id: entry.row.id) else { return nil }
                return value
            }
        }
    }

    public func fetch<T: Codable & Identifiable & SendableMetatype>(_ property: @autoclosure () throws -> [T]) throws -> [T] where T.ID: Codable {
        try values(T.self, at: Relationship.Address.capture(property))
    }

    @discardableResult
    public func insert<T: Codable & Identifiable & SendableMetatype>(_ value: T, into property: @autoclosure () throws -> [T]) throws -> Bool where T.ID: Codable {
        try link(value, at: Relationship.Address.capture(property))
    }

    @discardableResult
    public func remove<T: Codable & Identifiable & SendableMetatype>(_ value: T, from property: @autoclosure () throws -> [T]) throws -> Bool where T.ID: Codable {
        try unlink(value, at: Relationship.Address.capture(property))
    }

    public func fetch<H: Decodable & Identifiable, T: Codable & Identifiable & SendableMetatype>(_ path: KeyPath<H, [T]>, of id: H.ID) throws -> [T] where H.ID: Encodable, T.ID: Codable {
        let holder: H = try JSONSchema.placeholder(for: H.self).value
        var address: Relationship.Address = try .capture { holder[keyPath: path] }
        address.source = Link.Path(type: address.source.type, path: address.source.path, id: try JSONRepresentation(id))
        return try values(T.self, at: address)
    }

    public func fetch<T: Codable & Identifiable & SendableMetatype>(_ property: @autoclosure () throws -> T?) throws -> T? where T.ID: Codable {
        try values(T.self, at: Relationship.Address.capture(property)).last
    }

    @discardableResult
    public func insert<T: Codable & Identifiable & SendableMetatype>(_ value: T, into property: @autoclosure () throws -> T?) throws -> Bool where T.ID: Codable {
        try link(value, at: Relationship.Address.capture(property))
    }

    @discardableResult
    public func remove<T: Codable & Identifiable & SendableMetatype>(_ value: T, from property: @autoclosure () throws -> T?) throws -> Bool where T.ID: Codable {
        try unlink(value, at: Relationship.Address.capture(property))
    }

    public func fetch<H: Decodable & Identifiable, T: Codable & Identifiable & SendableMetatype>(_ path: KeyPath<H, T?>, of id: H.ID) throws -> T? where H.ID: Encodable, T.ID: Codable {
        let holder: H = try JSONSchema.placeholder(for: H.self).value
        var address: Relationship.Address = try .capture { holder[keyPath: path] }
        address.source = Link.Path(type: address.source.type, path: address.source.path, id: try JSONRepresentation(id))
        return try values(T.self, at: address).last
    }

    public func fetchCount<T: Codable & Identifiable & SendableMetatype>(_ property: @autoclosure () throws -> [T]) throws -> Int where T.ID: Codable {
        try requireOpen()
        let address: Relationship.Address = try .capture(property)
        let predicate: PredicateSQL = PredicateSQL(targetsOf: address, as: T.self)
        return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> Int in
            try drafts.snapshot { (drafts: inout Database.Connection) throws -> Int in
                _ = try update(Link.self, drafts: &drafts)
                let table: String = try update(T.self, drafts: &drafts)
                return try drafts.count(in: table, where: predicate)
            }
        }
    }

    @discardableResult
    public func remove<T: Codable & Identifiable>(_ property: @autoclosure () throws -> T?) throws -> Bool where T.ID: Codable {
        try unlink(nil as T?, at: Relationship.Address.capture(property))
    }
}
