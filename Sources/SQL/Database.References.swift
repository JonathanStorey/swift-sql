#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Synchronization
import Versioning

extension Database.Context {
    private typealias Link = Relationship.Reference

    /// Runs `sql`, written with ``Database/Connection/sources(of:as:selecting:where:)`` markers, over this context's
    /// drafts and its container in one snapshot, with `arguments` bound as text in order, after settling the tables
    /// of `types` as a list fetch does, and hands the statement to `read` to step.
    private func query<R: Sendable>(_ sql: String, binding arguments: [String?], settling types: [any Relationship.Model.Type], _ read: (OpaquePointer) throws -> R) throws -> R {
        try requireOpen()
        // Any change to a table it reads may change what it returns.
        for type: any Relationship.Model.Type in types { observe(.table(Database.tableName(for: type))) }
        return try drafts.connection.withLock { (drafts: inout Database.Connection) throws -> R in
            try drafts.snapshot { (drafts: inout Database.Connection) throws -> R in
                for type: any Relationship.Model.Type in types { drafts.watch(nil, in: try update(type, drafts: &drafts)) }
                guard let handle: OpaquePointer = drafts.handle else { throw DatabaseError.closed }
                let statement: OpaquePointer = try drafts.statement(listing: try drafts.expandingSources(sql))
                defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
                for (offset, argument): (Int, String?) in arguments.enumerated() {
                    let code: Int32 = argument.map { (text: String) -> Int32 in
                        sqlite3_bind_text(statement, Int32(offset + 1), text, -1, Database.Connection.transient)
                    } ?? sqlite3_bind_null(statement, Int32(offset + 1))
                    guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
                }
                return try read(statement)
            }
        }
    }

    /// The references this context shows at `end`, the value and property it names, from either side: read through
    /// the index on each end.
    private func links(at end: Link.Path) throws -> [Link] {
        let document: String = "coalesce(link.ours, link.theirs)"
        let sides: String = ["source", "target"].map { (side: String) -> String in
            "((\(document) ->> '$.\(side).type') = ?1 AND (\(document) ->> '$.\(side).path') IS ?2 AND (\(document) ->> '$.\(side).id') = ?3)"
        }.joined(separator: " OR ")
        let sql: String = "SELECT body FROM " + Database.Connection.sources(
            of: Database.tableName(for: Link.self), as: "link", selecting: "\(document) AS body",
            where: "\(document) IS NOT NULL AND \(document) != x'00' AND (\(sides))"
        )
        return try query(sql, binding: [end.type, end.path, end.id], settling: [Link.self]) { (statement: OpaquePointer) throws -> [Link] in
            var links: [Link] = []
            var code: Int32 = sqlite3_step(statement)
            while code == SQLITE_ROW {
                if let body: Data = Database.Connection.blob(statement, 0) { links.append(try JSONBDecoder().decode(Link.self, from: body)) }
                code = sqlite3_step(statement)
            }
            guard code == SQLITE_DONE else { throw DatabaseError(code: code, handle: sqlite3_db_handle(statement)) }
            return links
        }
    }

    /// Adds a reference from `address`'s property to `value` as a draft, and whether it was new: either value this
    /// context has none of is inserted too, and a to-one side's earlier reference is let go of, by its rule. A to-one
    /// side is claimed until the save, which fails with `localMergeConflict` if another context took it first.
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

    /// Removes the reference from `address`'s property to `value`, or every reference it holds for nil, as a draft,
    /// and whether any was there. Under `.deleteOrphans` the save then deletes a target nothing holds.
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

    /// Deletes `link` as a draft, notes its target for the save's `.deleteOrphans` check, and frees any to-one side it
    /// claimed.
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

    /// The values `address`'s property points at, as this context shows them, drafts included, in the order their
    /// references were made: one query through the index on the holder's end and each target's primary key. A
    /// reference whose value is missing, deleted, or another record's is left out.
    private func values<T: Codable & Identifiable & SendableMetatype>(_ type: T.Type, at address: Relationship.Address) throws -> [T] where T.ID: Codable {
        let field: Relationship.Field = address.field
        let sql: String = "SELECT related.id, related.body FROM " + field.references(of: "?4", parameters: 1)
            + " AS edge JOIN " + field.targets + " AS related ON related.id = reference_key(edge.farID) ORDER BY edge.stamp, edge.farID"
        let arguments: [String?] = [address.source.type, field.name, Database.tableName(for: type), address.source.id]
        // Read in the lock, decoded after it, as a list fetch decodes.
        let rows: [(id: Database.Row.ID, body: Data)] = try query(sql, binding: arguments, settling: [Link.self, type]) { (statement: OpaquePointer) throws -> [(id: Database.Row.ID, body: Data)] in
            var rows: [(id: Database.Row.ID, body: Data)] = []
            var code: Int32 = sqlite3_step(statement)
            while code == SQLITE_ROW {
                if let body: Data = Database.Connection.blob(statement, 1) { rows.append((id: try Database.Connection.rowID(statement, 0), body: body)) }
                code = sqlite3_step(statement)
            }
            guard code == SQLITE_DONE else { throw DatabaseError(code: code, handle: sqlite3_db_handle(statement)) }
            return rows
        }
        let decoder: JSONBDecoder = JSONBDecoder(assetsDirectory: container.assetsDirectory)
        return rows.compactMap { (row: (id: Database.Row.ID, body: Data)) -> T? in
            guard let value: T = try? decoder.decode(type, from: row.body), Database.Row.matches(value, id: row.id) else { return nil }
            return value
        }
    }

    /// The values a `@References` property points at, drafts included, in the order they were added.
    ///
    ///     let books: [Book] = try context.fetch(shelf.books)
    ///
    /// - Throws: `DatabaseError` when `property` reads no `@References` property, or more than one.
    public func fetch<T: Codable & Identifiable & SendableMetatype>(_ property: @autoclosure () throws -> [T]) throws -> [T] where T.ID: Codable {
        try values(T.self, at: Relationship.Address.capture(property))
    }

    @discardableResult
    /// Adds `value` to a `@References` property as a draft, inserting it or the holder when this context has none of
    /// them, and returns whether the reference is new.
    ///
    ///     try context.insert(book, into: shelf.books)
    public func insert<T: Codable & Identifiable & SendableMetatype>(_ value: T, into property: @autoclosure () throws -> [T]) throws -> Bool where T.ID: Codable {
        try link(value, at: Relationship.Address.capture(property))
    }

    @discardableResult
    /// Removes `value` from a `@References` property as a draft, and returns whether it was there. The value itself
    /// stays, unless the property's rule is `.deleteOrphans` and nothing holds it when the context saves.
    public func remove<T: Codable & Identifiable & SendableMetatype>(_ value: T, from property: @autoclosure () throws -> [T]) throws -> Bool where T.ID: Codable {
        try unlink(value, at: Relationship.Address.capture(property))
    }

    /// The values the `@References` property at `path` points at for the holder with `id`, without fetching the
    /// holder.
    ///
    ///     let books: [Book] = try context.fetch(\Author.books, of: 7)
    public func fetch<H: Decodable & Identifiable, T: Codable & Identifiable & SendableMetatype>(_ path: KeyPath<H, [T]>, of id: H.ID) throws -> [T] where H.ID: Encodable, T.ID: Codable {
        let holder: H = try JSONSchema.placeholder(for: H.self).value
        var address: Relationship.Address = try .capture { holder[keyPath: path] }
        address.source = Link.Path(type: address.source.type, path: address.source.path, id: try JSONRepresentation(id))
        return try values(T.self, at: address)
    }

    /// The value a `@Reference` property points at, drafts included, or nil.
    ///
    ///     let shelf: Shelf? = try context.fetch(book.shelf)
    public func fetch<T: Codable & Identifiable & SendableMetatype>(_ property: @autoclosure () throws -> T?) throws -> T? where T.ID: Codable {
        try values(T.self, at: Relationship.Address.capture(property)).last
    }

    @discardableResult
    /// Points a `@Reference` property at `value` as a draft, replacing what it pointed at, and returns whether it
    /// changed.
    public func insert<T: Codable & Identifiable & SendableMetatype>(_ value: T, into property: @autoclosure () throws -> T?) throws -> Bool where T.ID: Codable {
        try link(value, at: Relationship.Address.capture(property))
    }

    @discardableResult
    /// Clears a `@Reference` property as a draft when it points at `value`, and returns whether it did.
    public func remove<T: Codable & Identifiable & SendableMetatype>(_ value: T, from property: @autoclosure () throws -> T?) throws -> Bool where T.ID: Codable {
        try unlink(value, at: Relationship.Address.capture(property))
    }

    /// The value the `@Reference` property at `path` points at for the holder with `id`, without fetching the holder.
    public func fetch<H: Decodable & Identifiable, T: Codable & Identifiable & SendableMetatype>(_ path: KeyPath<H, T?>, of id: H.ID) throws -> T? where H.ID: Encodable, T.ID: Codable {
        let holder: H = try JSONSchema.placeholder(for: H.self).value
        var address: Relationship.Address = try .capture { holder[keyPath: path] }
        address.source = Link.Path(type: address.source.type, path: address.source.path, id: try JSONRepresentation(id))
        return try values(T.self, at: address).last
    }

    /// How many values `property` points at, as ``fetch(_:)-([T])`` returns them, without decoding any.
    ///
    ///     let count: Int = try context.fetchCount(shelf.books)
    public func fetchCount<T: Codable & Identifiable & SendableMetatype>(_ property: @autoclosure () throws -> [T]) throws -> Int where T.ID: Codable {
        let address: Relationship.Address = try .capture(property)
        let field: Relationship.Field = address.field
        let sql: String = "SELECT count(*) FROM " + field.references(of: "?4", parameters: 1)
            + " AS edge JOIN " + field.targets + " AS related ON related.id = reference_key(edge.farID)"
        let arguments: [String?] = [address.source.type, field.name, Database.tableName(for: T.self), address.source.id]
        return try query(sql, binding: arguments, settling: [Link.self, T.self]) { (statement: OpaquePointer) throws -> Int in
            let code: Int32 = sqlite3_step(statement)
            guard code == SQLITE_ROW else { throw DatabaseError(code: code, handle: sqlite3_db_handle(statement)) }
            return Int(sqlite3_column_int64(statement, 0))
        }
    }

    @discardableResult
    /// Clears a `@Reference` property as a draft, whatever it points at, and returns whether it pointed at anything.
    public func remove<T: Codable & Identifiable>(_ property: @autoclosure () throws -> T?) throws -> Bool where T.ID: Codable {
        try unlink(nil as T?, at: Relationship.Address.capture(property))
    }
}
