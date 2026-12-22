#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
import Versioning

/// A Foundation `Predicate` as an SQLite condition on stored JSONB, read expression by expression with each one's Swift
/// type, so SQLite selects exactly the values `Predicate.evaluate` accepts, or the translation throws.
///
///     let query: PredicateSQL = try PredicateSQL(#Predicate<Note> { $0.title.contains("plan") && $0.rank > 2 }, on: "document")
///     // query.condition: contains((document ->> '$.title'), ?1) AND ((document ->> '$.rank') > ?2)
///
/// SQLite runs:
/// - stored properties of the value or of a list's element, through optional chaining and `!`, a raw-value enum's
///   `rawValue`, an array's `first`,
///   its element at a constant index, as `$0.tags[0]`, a `[String: Value]`'s value for a constant key, as
///   `$0.scores["math"]` or `$0.scores["math", default: 0]`, and constants that encode as JSON.
/// - `==` and `!=` on any values, text and nested arrays of text by Swift equality, other lists and objects by JSON, except sets and
///   dictionaries, whose JSON has no order.
/// - `<`, `<=`, `>`, `>=` and a range's `contains` on numbers, `Date`s, `UUID`s, `Decimal`s and text, which SQLite
///   orders as Swift does.
/// - `&&`, `||`, `!`, `??` and the ternary.
/// - `+`, `-`, `*` and `-x` on integers and `Double`s, and `/` and `%` on integers, as Swift computes them wherever Swift
///   would not trap.
/// - `count` and `isEmpty` of text, a stored array or set, and a `[String: Value]`.
/// - a stored array's or set's `contains(_:)`, `contains(where:)`, `allSatisfy(_:)`, `min()` and `max()` (of numbers,
///   `Date`s and `UUID`s), and a constant list's `contains(_:)`.
/// - `String`'s `contains(_:)`, `starts(with:)` and, on Apple platforms, `localizedStandardContains(_:)`, through the
///   SQL functions of the same names that ``register(on:)`` adds.
///
/// A value whose evaluation throws, as a forced unwrap of `nil` or an index past the end does, is not selected: they
/// read `NULL`, which fails a test as the throw does, and are refused where a failed test could select, as under `!`.
/// Anything else throws a ``DatabaseError`` naming it, such as a computed property or a method.
///
/// Every read is written on the stored JSONB in place: `->>` for a value, and a list's document and path handed to
/// `json_each` or `json_array_length` as they are, never its JSON text read out and parsed again.
struct PredicateSQL {
    /// The condition, for a `WHERE`: `1`, or `0` or `NULL`, which a `WHERE` takes alike. Every part below its top is
    /// `1` or `0`, never `NULL`, so `NOT` is always its opposite.
    private(set) var condition: String = ""
    /// The constants `condition` binds, each to the numbered parameter of its place, `?1` first: an `Int64`, a
    /// `Double`, a `String`, or the JSONB `Data` of a list or an object. Numbered, so a query that spells `condition`
    /// more than once, as each arm of a list fetch does, binds each constant once.
    fileprivate(set) var arguments: [any Sendable] = []
    /// The predicate's input type, such as `Note`, which each error names.
    private let input: Any.Type
    private let relationship: (AnyKeyPath) -> Relationship.Address?
    private(set) var related: [any Relationship.Model.Type] = []
    fileprivate var singles: [PredicateExpressions.VariableID: Relationship.Address] = [:]
    /// Where each variable's value is.
    fileprivate var scopes: [PredicateExpressions.VariableID: Scope] = [:]
    /// How many lists' elements are open, naming the next one's `e<depth>`.
    fileprivate var depth: Int = 0
    /// Whether a forced unwrap or an index subscript may be written here: where Swift's `evaluate` would throw, they
    /// read `NULL`, which makes a test false and so selects nothing, as the throw does, but not under `!`, `!=`, the
    /// left of `||` or `??`, a ternary's test, an optional's `==` with anything but a value, or a list's test, where
    /// false can select.
    fileprivate var unwraps: Bool = true
    /// The stored values the predicate tests for equality with a constant at its top, where an index on them serves
    /// it, as an index's columns: `(document ->> '$.kind')`, with its collation for text, ` COLLATE SWIFT`. A stored
    /// `Bool` tested alone counts, as it is tested `IS 1`.
    private(set) var equalities: [String] = []
    /// The stored values the predicate orders against a constant at its top, with `<` and its kin, as ``equalities``.
    private(set) var orderings: [String] = []
    /// The top-level keys of the predicate's own value that it reads, or nil when it reads the whole value: what a list
    /// fetch depends on, so an edit to another key leaves the list alone. A relationship's values are in ``related``.
    private(set) var keys: Set<String>? = []
    /// The predicate's own variable, whose stored values an index can keep.
    private let variable: PredicateExpressions.VariableID
    /// The SQL of each stored value of the predicate's own value read so far, by key path: finding a key path's place
    /// in the JSON costs microseconds, and an index column reads the same value its test does.
    private var values: [AnyKeyPath: String] = [:]

    /// `predicate` as a condition on the JSONB that the SQL `document` holds, such as a column of each row. Its name
    /// must not be one of `json_each`'s columns, such as `value`, which a list's subquery would read instead.
    ///
    /// - Throws: A ``DatabaseError`` naming the first part SQLite cannot run as Swift does.
    init<Input: Decodable>(_ predicate: Predicate<Input>, on document: String) throws {
        input = Input.self
        // Only a type with relationships builds a placeholder to read one through: an optional's comparison asks.
        relationship = { (path: AnyKeyPath) -> Relationship.Address? in
            guard !Relationship.fields(Input.self).isEmpty, let key: PartialKeyPath<Input> = path as? PartialKeyPath<Input>,
                  let holder: Input = try? JSONSchema.placeholder(for: Input.self).value else { return nil }
            return try? Relationship.Address.capture(as: type(of: path).valueType) { holder[keyPath: key] }
        }
        variable = predicate.variable.key
        scopes[predicate.variable.key] = Scope(
            path: { (keyPath: AnyKeyPath) -> JSONRepresentation.Path? in
                (keyPath as? PartialKeyPath<Input>).flatMap { (keyPath: PartialKeyPath<Input>) -> JSONRepresentation.Path? in
                    JSONRepresentation.Path(keyPath: keyPath)
                }
            },
            prefix: [],
            document: document,
            own: true
        )
        condition = try terms(of: predicate.expression).joined(separator: " AND ")
    }
}

extension PredicateSQL {
    /// Where a variable's value is in SQL.
    fileprivate struct Scope {
        /// The path in the input's JSON of what a key path from the variable's value reads, or `nil` for a computed one.
        let path: (AnyKeyPath) -> JSONRepresentation.Path?
        /// The path of the variable's value in the input's JSON, which each read within it drops, such as `$.stops[0]`
        /// for an element of `stops`.
        let prefix: JSONRepresentation.Path
        /// The SQL holding the variable's value: the row's JSONB, or an element `json_each` reads.
        let document: String
        /// Whether the variable's value is in the predicate's own value, whose ``PredicateSQL/keys`` a read adds to,
        /// rather than in a related value.
        var own: Bool = false
    }

    /// A stored value an expression reads: the variable it starts from, and the key path from that variable's value.
    fileprivate typealias Read = (variable: PredicateExpressions.VariableID, keyPath: AnyKeyPath)

    /// A constant as JSON, to look at, and for a list or an object, as the JSONB `JSONBEncoder` writes, as a stored
    /// value of its type is written, to bind; a scalar binds by its JSON, and its JSONB may be empty.
    fileprivate typealias Constant = (json: JSONRepresentation, jsonb: Data)

    /// The table-valued function that reads a list's elements: `jsonb_each` keeps a list or object element as JSONB,
    /// so reading inside it parses nothing, but SQLite has it only from 3.51; `json_each` hands it over as text.
    fileprivate static let each: String = sqlite3_libversion_number() >= 3_051_000 ? "jsonb_each" : "json_each"

    /// The locale JSON's numbers are written in, `.` for the decimal point whatever the user's, made once rather than
    /// for every comparison of a `Decimal` SQLite runs.
    fileprivate static let posix: Locale = Locale(identifier: "en_US_POSIX")

    /// Runs `body` where false can select a value, as under `!`, so nothing in it may unwrap or subscript: see
    /// ``unwraps``.
    fileprivate mutating func withoutUnwrapping<R>(_ body: (inout PredicateSQL) throws -> R) rethrows -> R {
        let unwrapped: Bool = unwraps
        unwraps = false
        defer { unwraps = unwrapped }
        return try body(&self)
    }

    /// `expression`'s value as SQL, which an operator can take as its operand without parentheses: a value, a call, or
    /// a parenthesized expression.
    fileprivate mutating func sql(_ expression: Any) throws -> String {
        guard let expression = expression as? any SQLExpression else { throw unsupported(expression) }
        return try expression.sql(in: &self)
    }

    /// The stored value `expression` reads, or `nil` when it reads none, such as a constant or a comparison.
    fileprivate mutating func read(_ expression: Any) -> Read? {
        (expression as? any SQLExpression)?.read(in: &self)
    }

    /// `expression`, a `Bool`, as a condition: `1` or `0`, never `NULL`. A stored `Bool` is true when it holds `true`.
    fileprivate mutating func condition(of expression: Any) throws -> String {
        if let read = read(expression) { return "(\(try sql(of: read)) IS 1)" }
        if expression is any SQLStoredValue { return "(\(try sql(expression)) IS 1)" }
        return try sql(expression)
    }

    /// `expression`, the predicate's own `Bool`, as the conditions a `WHERE` joins with `AND`, where `NULL` fails as `0`
    /// does: each side of an `&&` on its own, and an ordering bare, so an index on what it reads can serve it.
    ///
    /// Each one that tests a stored value of the predicate's own value against a constant also keeps that value as an
    /// index column, in ``equalities`` or ``orderings``.
    fileprivate mutating func terms(of expression: Any) throws -> [String] {
        if let both = expression as? any SQLConjunction { return try terms(of: both.lhs) + terms(of: both.rhs) }
        let term: String
        if let ordering = expression as? any SQLOrdering { term = try ordering.bareSQL(in: &self) } else { term = try condition(of: expression) }
        // Kept once translated, so only what the condition spells as it is, and only at the top, where SQLite can
        // search an index for it: under `||` or `!` it cannot. A list or object compares as `json()` text, which no
        // index on the stored value serves.
        if let indexable = expression as? any SQLIndexable, !term.hasPrefix("(json(") {
            if let indexed: (column: String, isEquality: Bool) = indexable.column(in: &self) {
                if indexed.isEquality { equalities.append(indexed.column) } else { orderings.append(indexed.column) }
            }
        } else if !(expression is any SQLIndexable) {
            let tested: Read? = read(expression)
            if let column: String = column(of: tested, against: nil, of: Bool.self) { equalities.append(column) }
        }
        return [term]
    }

    /// `read` as an index column, when it is a stored value of the predicate's own value, of `type`, compared with
    /// `constant`, a constant, or with no constant for a `Bool` tested alone: the SQL its test spells, with the
    /// collation it compares text by. Otherwise `nil`, as for a `Decimal`, which compares through `decimal_compare`,
    /// which no index serves. The constant is not encoded again to look at it: the caller has left out a list or an
    /// object, which compare as JSON text.
    fileprivate mutating func column(of read: Read?, against constant: Any?, of type: Any.Type) -> String? {
        guard let read, read.variable == variable, Self.unwrapped(type) != Decimal.self, !(Self.unwrapped(type) is any TextArray.Type), constant.map({ (constant: Any) -> Bool in constant is any SQLConstant }) ?? true else {
            return nil
        }
        return (try? sql(of: read)).map { (value: String) -> String in value + Self.collation(type) }
    }

    /// Where `read`'s value is stored: its variable's scope, and its path within the variable's value.
    fileprivate mutating func stored(_ read: Read) throws -> (scope: Scope, path: JSONRepresentation.Path) {
        guard let scope: Scope = scopes[read.variable], let path: JSONRepresentation.Path = scope.path(read.keyPath),
              path.starts(with: scope.prefix) else {
            throw unsupported(because: "reads \(type(of: read.keyPath).valueType) of \(type(of: read.keyPath).rootType), which is not stored")
        }
        if scope.own {
            if case .key(let key)? = path.first { keys?.insert(key) } else { keys = nil }
        }
        return (scope, JSONRepresentation.Path(path.dropFirst(scope.prefix.count)))
    }

    /// The SQL value at `path` in the JSONB `document`: the document itself for no path, and otherwise read with `->>`,
    /// which gives a scalar as its SQL value, `true` and `false` as `1` and `0`, a list or object as its JSON text, and
    /// `NULL` for `null` or a missing key.
    fileprivate func value(at path: JSONRepresentation.Path, in document: String) throws -> String {
        guard !path.isEmpty else { return document }
        guard let location: String = path.sqlLiteral else { throw unsupported(because: "reads a key holding \"") }
        return "(\(document) ->> \(location))"
    }

    /// The SQL value of the stored value `read`.
    fileprivate mutating func sql(of read: Read) throws -> String {
        if let address: Relationship.Address = singles[read.variable] {
            let (scope, path) = try stored(read)
            if path == [.key("id")] {
                let from: String = try rows(address, joining: false)
                return "(SELECT json_extract(edge.farID, '$') \(from) ORDER BY edge.stamp DESC LIMIT 1)"
            }
            let target: String = try rows(address, joining: true)
            return "(SELECT \(try value(at: path, in: scope.document)) \(target) ORDER BY edge.stamp DESC LIMIT 1)"
        }
        let own: Bool = read.variable == variable
        if own, let value: String = values[read.keyPath] { return value }
        let (scope, path): (Scope, JSONRepresentation.Path) = try stored(read)
        let value: String = try value(at: path, in: scope.document)
        if own { values[read.keyPath] = value }
        return value
    }

    /// The arguments that hand the stored list `read` to `json_each` or `json_array_length` in place: its document,
    /// and its path in it, such as `document, '$.tags'`.
    fileprivate mutating func list(_ read: Read) throws -> String {
        let (scope, path): (Scope, JSONRepresentation.Path) = try stored(read)
        guard !path.isEmpty else { return scope.document }
        guard let location: String = path.sqlLiteral else { throw unsupported(because: "reads a key holding \"") }
        return "\(scope.document), \(location)"
    }

    /// `constant` as SQL: `NULL`, or a numbered parameter binding an integer, a number or text, or `json(?N)` binding a
    /// list or object as JSONB, which reads back as the JSON text `->>` gives a stored one.
    fileprivate mutating func bind(_ constant: Constant) throws -> String {
        switch constant.json {
        case .null:
            return "NULL"
        case .bool(let condition):
            arguments.append(Int64(condition ? 1 : 0))
        case .number(let text):
            // An integer binds exactly, since a `Double` rounds past 2^53.
            if let integer: Int64 = Int64(text) {
                arguments.append(integer)
            } else if let number: Double = Double(text) {
                arguments.append(number)
            } else {
                throw unsupported(because: "uses the number \(text), which SQLite cannot hold")
            }
        case .string(let text):
            arguments.append(text)
        case .array, .object:
            arguments.append(constant.jsonb)
            return "json(?\(arguments.count))"
        }
        return "?\(arguments.count)"
    }

    /// Whether `lhs` and `rhs`, both of `type`, are equal, or are not without `isEqual`: text as `String`'s `==` says,
    /// including strings in arrays. Compare Decimal operands using their exact text.
    /// Other containers compare using SQLite's rendered JSON.
    fileprivate mutating func equality(_ lhs: Any, _ rhs: Any, of type: Any.Type, isEqual: Bool) throws -> String {
        if type is any OptionalType.Type {
            for (side, other) in [(lhs, rhs), (rhs, lhs)] {
                guard let read = read(side), let address = reference(read), !address.field.many,
                      let constant = (other as? any SQLConstant)?.constant?.json else { continue }
                let test: String = try membership(address, constant)
                return isEqual ? test : "(NOT \(test))"
            }
        }
        guard !(Self.unwrapped(type) is any UnorderedCollection.Type) else {
            throw unsupported(because: "compares \(type) values, whose JSON lists their elements in no set order")
        }
        let constants: [JSONRepresentation?] = [lhs, rhs].map { (side: Any) -> JSONRepresentation? in (side as? any SQLConstant)?.constant?.json }
        // `!=` holds for a `NULL`, as an optional's `==` does unless it compares with a value, so either could select
        // where Swift throws.
        let comparesWithValue: Bool = constants.contains { (json: JSONRepresentation?) -> Bool in json != nil && json != .null }
        if unwraps, !isEqual || (type is any OptionalType.Type && !comparesWithValue) {
            return try withoutUnwrapping { (query: inout PredicateSQL) throws -> String in try query.equality(lhs, rhs, of: type, isEqual: isEqual) }
        }
        // A failed unwrap reads NULL, which must never equal another failed one: `IS` only for real optionals and a
        // comparison with a value, where an index on the column serves it.
        let optional: Bool = type is any OptionalType.Type
        let symbol: String = isEqual ? (optional || comparesWithValue ? "IS" : "=") : "IS NOT"
        let hasNil: Bool = constants.contains(.null)
        let decimal: Bool = Self.unwrapped(type) == Decimal.self
        if !hasNil, decimal || Self.unwrapped(type) is any TextArray.Type {
            let comparison: String
            let match: Int
            if decimal {
                comparison = try decimalComparison(lhs, rhs)
                match = 0
            } else {
                comparison = "swift_array_equal(json(\(try sql(lhs))), json(\(try sql(rhs))))"
                match = 1
            }
            if optional, !comparesWithValue {
                // Both functions return NULL when either side is missing, as two nils are equal in Swift.
                let bothNil: String = "(\(try sql(lhs)) IS NULL AND \(try sql(rhs)) IS NULL)"
                let equal: String = "((\(comparison) IS \(match)) OR \(bothNil))"
                return isEqual ? equal : "(NOT \(equal))"
            }
            return "(\(comparison) \(symbol) \(match))"
        }
        let isContainer: Bool = constants.contains { (json: JSONRepresentation?) -> Bool in
            switch json {
            case .array?, .object?: true
            default: false
            }
        }
        if isContainer { return "(json(\(try sql(lhs))) \(symbol) json(\(try sql(rhs))))" }
        return "(\(try sql(lhs)) \(symbol) \(try sql(rhs))\(Self.collation(type)))"
    }

    /// `lhs` and `rhs`, numbers of `type`, combined by `symbol`: as integers for an integer type, and in floating point
    /// for a `Double`, so `2.0` stays a `Double`.
    fileprivate mutating func arithmetic(_ lhs: Any, _ symbol: String, _ rhs: Any, of type: Any.Type) throws -> String {
        if type is any BinaryInteger.Type { return "(\(try sql(lhs)) \(symbol) \(try sql(rhs)))" }
        // Only a `Double`, since SQLite computes in 64 bits, and a `Float` rounds each step to 32.
        guard type == Double.self, symbol != "/", symbol != "%" else {
            throw unsupported(because: "does arithmetic on \(type) values, which SQLite cannot do exactly as Swift does")
        }
        return "(CAST(\(try sql(lhs)) AS REAL) \(symbol) CAST(\(try sql(rhs)) AS REAL))"
    }

    /// Whether some element of the stored array or set `sequence`, of type `list`, or with `all` every one, meets
    /// `test`, which reads the element as `variable`.
    fileprivate mutating func elements(
        of sequence: Any, _ list: Any.Type, as variable: PredicateExpressions.VariableID, meet test: Any, all: Bool
    ) throws -> String {
        if let read = read(sequence), let address = reference(read) {
            scopes[variable] = Self.targetScope(address.field.target)
            // An id comparison needs only the link, even when the target has yet to arrive.
            if !all, let equality = test as? any ReferenceEquality {
                for (operand, other) in equality.operands {
                    guard let key = self.read(operand), key.variable == variable,
                          try stored(key).path == [.key("id")],
                          let id = (other as? any SQLConstant)?.constant?.json else { continue }
                    return try holding(address, id)
                }
            }
            let field: Relationship.Field = address.field
            let first: Int = arguments.count + 1
            arguments.append(contentsOf: [address.source.type, field.name, Database.tableName(for: field.target)] as [any Sendable])
            let met: String = try withoutUnwrapping { query in try query.condition(of: test) }
            if !related.contains(where: { $0 == Relationship.Reference.self }) { related.append(Relationship.Reference.self) }
            if !related.contains(where: { $0 == field.target }) { related.append(field.target) }
            // A test reading only the values finds them once, then their holders through the values' end. One that
            // also reads the holder runs for each holder, over its own references.
            if !all, !met.contains(Database.Connection.document) {
                let found: String = "IN (SELECT reference_id(related.id) FROM \(field.targets) AS related WHERE \(met))"
                return "shown.id IN (\(try field.holders(matching: found, parameters: first, holder: address.source.type)))"
            }
            let from: String = "FROM " + field.references(of: "reference_id(shown.id)", parameters: first) + " AS edge JOIN "
                + field.targets + " AS related ON related.id = reference_key(edge.farID) WHERE 1"
            return all ? "(NOT EXISTS (SELECT 1 \(from) AND NOT (\(met))))" : "EXISTS (SELECT 1 \(from) AND (\(met)))"
        }
        /// The key path to a collection's first element, which every placeholder holds, to find where elements are
        /// stored. A set's placeholder holds one element too, so it is found the same way.
        func firstElement<List: Collection>(of list: List.Type) -> AnyKeyPath { \List.first! }
        guard let read = read(sequence), let collection = list as? any Collection.Type, !(list is any SQLObject.Type),
              let first: AnyKeyPath = read.keyPath.appending(path: firstElement(of: collection)) else {
            throw unsupported(because: "tests the elements of a \(list) that is not a stored array or set")
        }
        let (scope, path): (Scope, JSONRepresentation.Path) = try stored(read)
        let source: String = try self.list(read)
        let parent: (AnyKeyPath) -> JSONRepresentation.Path? = scope.path
        let alias: String = "e\(depth)"
        depth += 1
        defer { depth -= 1 }
        var prefix: JSONRepresentation.Path = scope.prefix
        prefix.append(contentsOf: path)
        prefix.append(.index(0))
        scopes[variable] = Scope(
            path: { (keyPath: AnyKeyPath) -> JSONRepresentation.Path? in first.appending(path: keyPath).flatMap(parent) },
            prefix: prefix,
            document: "\(alias).value",
            own: scope.own
        )
        let met: String = try withoutUnwrapping { (query: inout PredicateSQL) throws -> String in try query.condition(of: test) }
        return all
            ? "(NOT EXISTS (SELECT 1 FROM \(Self.each)(\(source)) AS \(alias) WHERE NOT \(met)))"
            : "EXISTS (SELECT 1 FROM \(Self.each)(\(source)) AS \(alias) WHERE \(met))"
    }

    /// The smallest or largest element, by `function`, `min` or `max`, of the stored array or set `sequence`, whose
    /// elements are of type `element`, or `NULL` when it has none, as `min()` gives `nil`.
    fileprivate mutating func extreme(_ function: String, of sequence: Any, _ list: Any.Type, _ element: Any.Type) throws -> String {
        // Text orders as Swift does only through a collation, which SQLite's `min` and `max` do not take from a column.
        guard Self.unwrapped(element) != String.self, Self.orders(element) else {
            throw unsupported(because: "finds the \(function) of \(element) values, which SQLite cannot order as their < does")
        }
        guard let read = read(sequence), !(list is any SQLObject.Type) else {
            throw unsupported(because: "finds the \(function) of a \(list) that is not a stored array or set")
        }
        let alias: String = "e\(depth)"
        return "(SELECT \(function)(\(alias).value) FROM \(Self.each)(\(try self.list(read))) AS \(alias))"
    }

    /// The value of the stored `[String: Value]` `dictionary` for `key`, a constant, or `NULL` when it holds none.
    fileprivate mutating func value(in dictionary: Any, for key: Any, of type: Any.Type) throws -> String {
        guard type == String.self, let read = read(dictionary), case .string(let name)? = (key as? any SQLConstant)?.constant?.json else {
            throw unsupported(because: "reads a dictionary that is not a stored [String: Value] by a constant key")
        }
        let location: (scope: Scope, path: JSONRepresentation.Path) = try stored(read)
        var path: JSONRepresentation.Path = location.path
        path.append(.key(name))
        return try value(at: path, in: location.scope.document)
    }

    /// Whether SQLite orders values of `type` as Swift's `<` does: integers of up to 64 bits and floating-point numbers
    /// by value, `Date`s by time, `UUID`s by their uppercase text, whose bytes order as their own, and text with the
    /// `SWIFT` collation.
    static func orders(_ type: Any.Type) -> Bool {
        let type: Any.Type = unwrapped(type)
        if let integer = type as? any FixedWidthInteger.Type { return integer.bitWidth <= 64 }
        return type is any BinaryFloatingPoint.Type || type == Date.self || type == UUID.self || type == String.self
    }

    /// `lhs` against `rhs`, two `Decimal`s, as `-1`, `0` or `1`, or `NULL` when either is missing, which
    /// `decimal_compare` works out from each one's exact text, since SQLite reads a stored `Decimal` as a `Double`,
    /// which rounds past 15 digits.
    fileprivate mutating func decimalComparison(_ lhs: Any, _ rhs: Any) throws -> String {
        var sides: [String] = []
        for side: Any in [lhs, rhs] {
            if let read = read(side) {
                // The stored JSON number's own text, with `->` where every other read takes `->>`.
                let (scope, path): (Scope, JSONRepresentation.Path) = try stored(read)
                guard let location: String = path.sqlLiteral else { throw unsupported(because: "reads a key holding \"") }
                sides.append(path.isEmpty ? scope.document : "(\(scope.document) -> \(location))")
            } else if case .number(let text)? = (side as? any SQLConstant)?.constant?.json {
                arguments.append(text)
                sides.append("?\(arguments.count)")
            } else {
                sides.append(try sql(side))
            }
        }
        return "decimal_compare(\(sides[0]), \(sides[1]))"
    }

    /// ` COLLATE SWIFT` for text, which then compares as `String` does, and nothing for anything else.
    fileprivate static func collation(_ type: Any.Type) -> String {
        unwrapped(type) == String.self ? " COLLATE SWIFT" : ""
    }

    /// The type an `Optional` of any depth wraps, or `type` itself.
    static func unwrapped(_ type: Any.Type) -> Any.Type {
        (type as? any OptionalType.Type).map { (optional: any OptionalType.Type) -> Any.Type in unwrapped(optional.wrappedType) } ?? type
    }

    /// The error for a predicate that uses `expression`, named by its type, such as `CollectionRangeSubscript`.
    fileprivate func unsupported(_ expression: Any) -> DatabaseError {
        unsupported(because: "uses \(String(describing: type(of: expression)).prefix { $0 != "<" })")
    }

    /// The error for a predicate that does what `reason` says.
    fileprivate func unsupported(because reason: String) -> DatabaseError {
        DatabaseError(code: SQLITE_MISUSE, message: "A Predicate<\(input)> \(reason), which SQLite cannot run.")
    }
}

extension SortDescriptor where Compared: Decodable {
    /// This descriptor as an `ORDER BY` term on the JSONB `document`, or `nil` when SQLite cannot sort exactly as it
    /// does, such as by a computed property, or by a value whose Swift order is not its stored order, such as an enum.
    ///
    ///     SortDescriptor(\Note.rank, order: .reverse).sql(on: "document")   // (document ->> '$.rank') DESC
    ///
    /// Text sorts with the collation of the descriptor's comparator: `SWIFT` for `String`'s own `<`, `LEXICAL`, and
    /// on Apple platforms, which alone have them, `LOCALIZED` and `LOCALIZED_STANDARD`, so `SortDescriptor(\.title)`
    /// sorts as the Finder does there. A `Decimal` sorts by its exact text, numbers, `Date`s and `UUID`s by value.
    /// `nil` sorts first, as in Swift, and last in reverse.
    func sql(on document: String) -> String? {
        guard let keyPath, let path = JSONRepresentation.Path(keyPath: keyPath), let location: String = path.sqlLiteral else { return nil }
        let direction: String = order == .forward ? "ASC" : "DESC"
        let type: Any.Type = PredicateSQL.unwrapped(Swift.type(of: keyPath).valueType)
        if type == Decimal.self {
            // The stored number's own text, with `->` where a `Double` would round past 15 digits.
            return "CAST(\(path.isEmpty ? document : "(\(document) -> \(location))") AS TEXT) COLLATE DECIMAL \(direction)"
        }
        guard PredicateSQL.orders(type) else { return nil }
        let value: String = path.isEmpty ? document : "(\(document) ->> \(location))"
        guard type == String.self else { return "\(value) \(direction)" }
        let collation: String
        if let comparator: String.StandardComparator = stringComparator {
            if comparator == .lexical {
                collation = "LEXICAL"
            } else {
                #if canImport(Darwin)
                if comparator == .localized {
                    collation = "LOCALIZED"
                } else if comparator == .localizedStandard {
                    collation = "LOCALIZED_STANDARD"
                } else {
                    return nil
                }
                #else
                return nil
                #endif
            }
        } else {
            collation = "SWIFT"
        }
        return "\(value) COLLATE \(collation) \(direction)"
    }
}

extension JSONRepresentation.Path {
    /// The path as a quoted SQLite JSON path, such as `'$.rooms[0].name'`, or `nil` when a key holds `"`, which
    /// SQLite's paths cannot quote. A key of ASCII letters, digits and underscores, not starting with a digit, is
    /// written bare, as an index's expression would be.
    var sqlLiteral: String? {
        var text: String = "$"
        for segment: Segment in self {
            switch segment {
            case .index(let index):
                text += "[\(index)]"
            case .key(let key) where key.first.map({ !$0.isNumber }) ?? false
                && key.allSatisfy({ (character: Character) -> Bool in character == "_" || (character.isASCII && (character.isLetter || character.isNumber)) }):
                text += "." + key
            case .key(let key):
                guard !key.contains("\"") else { return nil }
                text += ".\"\(key)\""
            }
        }
        return "'" + text.replacingOccurrences(of: "'", with: "''") + "'"
    }
}

// MARK: - SQL functions

extension PredicateSQL {
    /// Adds to the SQLite connection `handle` the collations and functions that predicates and sorts call, so SQL
    /// filters and sorts exactly as Swift does, and returns `SQLITE_OK` or the first error's code. Every connection a
    /// ``Database`` opens has them, a context's drafts included.
    ///
    /// - Collations `SWIFT`, with `String`'s own `<` and `==`, and `LEXICAL`, with `String.StandardComparator.lexical`,
    ///   and on Apple platforms `LOCALIZED` and `LOCALIZED_STANDARD`, whose indexes a file rebuilds when it opens under
    ///   another locale.
    /// - Functions `contains`, `starts_with` and, on Apple platforms, `localized_standard_contains`, as
    ///   `JSONFilter.StringMethod` names them: `1` when the first text argument's method holds for the second.
    /// - `decimal_compare(_:_:)` and the `DECIMAL` collation, which compare two numbers' text as `Decimal` does.
    /// - `character_count(_:)`, `String.count`, where SQLite's `length()` counts Unicode scalars.
    ///
    /// ASCII text skips making `String`s: `String`'s `<` compares Unicode scalars, which ASCII bytes are, and text
    /// without a carriage return, which `"\r\n"` joins into one character, holds one character per byte.
    static func register(on handle: OpaquePointer?) -> Int32 {
        let reference: Int32 = Database.Connection.registerReferenceFunctions(on: handle)
        guard reference == SQLITE_OK else { return reference }
        // The context pointer numbers each collation from 1, since a C callback captures nothing.
        #if canImport(Darwin)
        let collations: [String] = ["SWIFT", "LEXICAL", "LOCALIZED", "LOCALIZED_STANDARD"]
        #else
        let collations: [String] = ["SWIFT", "LEXICAL"]
        #endif
        for (index, name): (Int, String) in collations.enumerated() {
            let code: Int32 = sqlite3_create_collation_v2(handle, name, SQLITE_UTF8, UnsafeMutableRawPointer(bitPattern: index + 1), { context, lhsCount, lhsBytes, rhsCount, rhsBytes in
                let lhs: UnsafeRawBufferPointer = UnsafeRawBufferPointer(start: lhsBytes, count: Int(lhsCount))
                let rhs: UnsafeRawBufferPointer = UnsafeRawBufferPointer(start: rhsBytes, count: Int(rhsCount))
                let kind: Int = Int(bitPattern: context)
                if kind == 1, lhs.allSatisfy({ $0 < 0x80 }), rhs.allSatisfy({ $0 < 0x80 }) {
                    for (left, right): (UInt8, UInt8) in zip(lhs, rhs) where left != right { return left < right ? -1 : 1 }
                    return lhsCount < rhsCount ? -1 : lhsCount == rhsCount ? 0 : 1
                }
                let left: String = String(decoding: lhs, as: UTF8.self)
                let right: String = String(decoding: rhs, as: UTF8.self)
                var comparator: String.StandardComparator? = nil
                switch kind {
                case 2: comparator = .lexical
                #if canImport(Darwin)
                case 3: comparator = .localized
                case 4: comparator = .localizedStandard
                #endif
                default: comparator = nil
                }
                guard let comparator else { return left < right ? -1 : left == right ? 0 : 1 }
                switch comparator.compare(left, right) {
                case .orderedAscending: return -1
                case .orderedSame: return 0
                case .orderedDescending: return 1
                }
            }, nil)
            guard code == SQLITE_OK else { return code }
        }

        // Each function tests text with the `String` method it is named after. The context pointer numbers them from 1.
        for (index, method): (Int, JSONFilter.StringMethod) in JSONFilter.StringMethod.allCases.enumerated() {
            let code: Int32 = sqlite3_create_function_v2(handle, method.rawValue, 2, SQLITE_UTF8 | SQLITE_DETERMINISTIC, UnsafeMutableRawPointer(bitPattern: index + 1), { context, _, arguments in
                guard let arguments, sqlite3_value_type(arguments[0]) == SQLITE_TEXT, sqlite3_value_type(arguments[1]) == SQLITE_TEXT,
                      let stringBytes = sqlite3_value_text(arguments[0]), let otherBytes = sqlite3_value_text(arguments[1]) else {
                    return sqlite3_result_int(context, 0)
                }
                let string: UnsafeRawBufferPointer = UnsafeRawBufferPointer(start: stringBytes, count: Int(sqlite3_value_bytes(arguments[0])))
                let other: UnsafeRawBufferPointer = UnsafeRawBufferPointer(start: otherBytes, count: Int(sqlite3_value_bytes(arguments[1])))
                let method: JSONFilter.StringMethod = JSONFilter.StringMethod.allCases[Int(bitPattern: sqlite3_user_data(context)) - 1]
                let isPlain: (UnsafeRawBufferPointer) -> Bool = { (bytes: UnsafeRawBufferPointer) -> Bool in
                    bytes.allSatisfy { (byte: UInt8) -> Bool in byte < 0x80 && byte != 0x0D }
                }
                var result: Bool
                if method != .localizedStandardContains, !other.isEmpty, isPlain(string), isPlain(other) {
                    // One character per byte, so characters match where bytes do.
                    if method == .startsWith {
                        result = string.starts(with: other)
                    } else {
                        result = string.count >= other.count && (0...(string.count - other.count)).contains { (start: Int) -> Bool in
                            string[start..<start + other.count].elementsEqual(other)
                        }
                    }
                } else {
                    let text: String = String(decoding: string, as: UTF8.self)
                    let pattern: String = String(decoding: other, as: UTF8.self)
                    switch method {
                    case .contains:
                        // The expression a predicate builds, since it calls `Collection.contains(_:)`, which Foundation's
                        // `StringProtocol.contains(_:)` would shadow here, and the two differ on the empty string.
                        let expression = PredicateExpressions.CollectionContainsCollection(base: PredicateExpressions.Value(text), other: PredicateExpressions.Value(pattern))
                        result = (try? expression.evaluate(PredicateBindings())) ?? false
                    case .startsWith:
                        result = text.starts(with: pattern)
                    case .localizedStandardContains:
                        #if canImport(Darwin)
                        result = text.localizedStandardContains(pattern)
                        #else
                        result = false
                        #endif
                    }
                }
                sqlite3_result_int(context, result ? 1 : 0)
            }, nil, nil, nil)
            guard code == SQLITE_OK else { return code }
        }

        // Two arrays of text, as JSON, equal as Swift compares them: escapes decoded, and text compared as `String`
        // compares it, so canonically equivalent spellings match, at any depth.
        let arrays: Int32 = sqlite3_create_function_v2(handle, "swift_array_equal", 2, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { context, _, arguments in
            guard let arguments, let left: UnsafePointer<UInt8> = sqlite3_value_text(arguments[0]),
                  let right: UnsafePointer<UInt8> = sqlite3_value_text(arguments[1]) else { return sqlite3_result_null(context) }
            let a: UnsafeBufferPointer<UInt8> = UnsafeBufferPointer(start: left, count: Int(sqlite3_value_bytes(arguments[0])))
            let b: UnsafeBufferPointer<UInt8> = UnsafeBufferPointer(start: right, count: Int(sqlite3_value_bytes(arguments[1])))
            if a.elementsEqual(b) { return sqlite3_result_int(context, 1) }
            // Different ASCII with no escapes cannot be the same text spelled another way.
            let plain: (UInt8) -> Bool = { (byte: UInt8) -> Bool in byte < 128 && byte != UInt8(ascii: "\\") }
            if a.allSatisfy(plain), b.allSatisfy(plain) { return sqlite3_result_int(context, 0) }
            guard let lhs: JSONRepresentation = try? JSONRepresentation(parsing: String(decoding: a, as: UTF8.self)),
                  let rhs: JSONRepresentation = try? JSONRepresentation(parsing: String(decoding: b, as: UTF8.self)) else {
                return sqlite3_result_null(context)
            }
            sqlite3_result_int(context, lhs == rhs ? 1 : 0)
        }, nil, nil, nil)
        guard arrays == SQLITE_OK else { return arrays }

        // `Decimal`'s `<`, as -1, 0 or 1, from each side's text, such as a stored JSON number read with `->`, so prices
        // compare exactly as Swift compares them. `NULL` when either is missing or no number.
        let compare: Int32 = sqlite3_create_function_v2(handle, "decimal_compare", 2, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { context, _, arguments in
            var decimals: [Decimal] = []
            for index: Int in 0..<2 {
                guard let arguments, sqlite3_value_type(arguments[index]) != SQLITE_NULL, let bytes = sqlite3_value_text(arguments[index]),
                      let decimal = Decimal(string: String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_value_bytes(arguments[index]))), as: UTF8.self),
                                            locale: PredicateSQL.posix) else {
                    return sqlite3_result_null(context)
                }
                decimals.append(decimal)
            }
            sqlite3_result_int(context, decimals[0] < decimals[1] ? -1 : decimals[0] == decimals[1] ? 0 : 1)
        }, nil, nil, nil)
        guard compare == SQLITE_OK else { return compare }

        // `Decimal`'s `<` on two stored JSON numbers' text, so a sort by a price orders exactly as Swift does. Text that
        // is no number, such as `null` for `nil`, sorts first, as `nil` does in Swift.
        let order: Int32 = sqlite3_create_collation_v2(handle, "DECIMAL", SQLITE_UTF8, nil, { _, lhsCount, lhsBytes, rhsCount, rhsBytes in
            let lhs: Decimal? = Decimal(string: String(decoding: UnsafeRawBufferPointer(start: lhsBytes, count: Int(lhsCount)), as: UTF8.self), locale: PredicateSQL.posix)
            let rhs: Decimal? = Decimal(string: String(decoding: UnsafeRawBufferPointer(start: rhsBytes, count: Int(rhsCount)), as: UTF8.self), locale: PredicateSQL.posix)
            switch (lhs, rhs) {
            case (nil, nil): return 0
            case (nil, _): return -1
            case (_, nil): return 1
            case (let lhs?, let rhs?): return lhs < rhs ? -1 : lhs == rhs ? 0 : 1
            }
        }, nil)
        guard order == SQLITE_OK else { return order }

        // `String.count`, which counts characters, where SQLite's `length()` counts scalars. `NULL` for anything else.
        return sqlite3_create_function_v2(handle, "character_count", 1, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { context, _, arguments in
            guard let arguments, sqlite3_value_type(arguments[0]) == SQLITE_TEXT, let bytes = sqlite3_value_text(arguments[0]) else {
                return sqlite3_result_null(context)
            }
            let text: UnsafeRawBufferPointer = UnsafeRawBufferPointer(start: bytes, count: Int(sqlite3_value_bytes(arguments[0])))
            // One character per byte in ASCII without a carriage return.
            if text.allSatisfy({ (byte: UInt8) -> Bool in byte < 0x80 && byte != 0x0D }) { return sqlite3_result_int64(context, Int64(text.count)) }
            sqlite3_result_int64(context, Int64(String(decoding: text, as: UTF8.self).count))
        }, nil, nil, nil)
    }
}

// MARK: - Expressions

/// A part of a Foundation predicate that SQLite can run.
private protocol SQLExpression {
    /// The stored value this reads, or `nil` when it reads none.
    func read(in query: inout PredicateSQL) -> PredicateSQL.Read?
    /// This expression's value as SQL, binding its constants onto `query`'s arguments.
    func sql(in query: inout PredicateSQL) throws -> String
}

extension SQLExpression {
    func read(in query: inout PredicateSQL) -> PredicateSQL.Read? { nil }

    /// The stored value this reads.
    func sql(in query: inout PredicateSQL) throws -> String {
        guard let read = read(in: &query) else { throw query.unsupported(self) }
        return try query.sql(of: read)
    }
}

/// An ordering, `<` and its kin or a range's `contains`, which is `NULL` when a value it orders is missing.
private protocol SQLOrdering: SQLExpression {
    /// This ordering as SQL, `NULL` when a value it orders is missing, which only the top of a `WHERE` takes as it
    /// takes `0`, and which an index on what it reads can serve there.
    func bareSQL(in query: inout PredicateSQL) throws -> String
}

extension SQLOrdering {
    /// This ordering as `1` or `0`: a missing value orders as false, never `NULL`.
    func sql(in query: inout PredicateSQL) throws -> String {
        "COALESCE(\(try bareSQL(in: &query)), 0)"
    }
}

/// A test of one stored value against a constant, which an index on that value can serve at the top of a `WHERE`.
private protocol SQLIndexable {
    /// The stored value this tests, as an index column, and whether it tests equality rather than order, or `nil` when
    /// it tests no stored value of the predicate's own value against a constant.
    func column(in query: inout PredicateSQL) -> (column: String, isEquality: Bool)?
}

/// An `&&`, whose sides the top of a `WHERE` takes as conditions of their own.
private protocol SQLConjunction {
    associatedtype LHS
    associatedtype RHS
    var lhs: LHS { get }
    var rhs: RHS { get }
}

/// A constant, whose JSON a list's `contains`, a comparison with `nil`, and a subscript's index or key read.
private protocol SQLConstant {
    /// The constant as JSON and JSONB, or `nil` when it does not encode.
    var constant: PredicateSQL.Constant? { get }
}

/// A stored value read other than by a key path, such as an array's element at an index, which is `NULL` when it is
/// not there, so a `Bool` one is a condition only when it holds `true`.
private protocol SQLStoredValue {}

/// A type whose `count` and `isEmpty` SQLite reads: text by its characters, a stored array or set by its JSON array,
/// and a `[String: Value]` by its JSON object's keys.
private protocol Counted {
    static var countKeyPath: AnyKeyPath { get }
    static var isEmptyKeyPath: AnyKeyPath { get }
    /// The one other property a predicate may read: an array's `first`, stored at index 0. `nil` for text, a set and a
    /// dictionary, whose other properties are not stored where a placeholder finds them: a placeholder's array or set
    /// holds one element, so `last` would read as `first`, and a set's `first` is in no stored order.
    static var firstKeyPath: AnyKeyPath? { get }
}

extension String: Counted {
    fileprivate static var countKeyPath: AnyKeyPath { \String.count }
    fileprivate static var isEmptyKeyPath: AnyKeyPath { \String.isEmpty }
    fileprivate static var firstKeyPath: AnyKeyPath? { nil }
}

private protocol TextElement {}
extension String: TextElement {}
extension Optional: TextElement where Wrapped: TextElement {}
private protocol TextArray: TextElement {}
extension Array: TextElement, TextArray where Element: TextElement {}

extension Array: Counted {
    fileprivate static var countKeyPath: AnyKeyPath { \Self.count }
    fileprivate static var isEmptyKeyPath: AnyKeyPath { \Self.isEmpty }
    fileprivate static var firstKeyPath: AnyKeyPath? { \Self.first }
}

extension Set: Counted {
    fileprivate static var countKeyPath: AnyKeyPath { \Self.count }
    fileprivate static var isEmptyKeyPath: AnyKeyPath { \Self.isEmpty }
    fileprivate static var firstKeyPath: AnyKeyPath? { nil }
}

extension Dictionary: Counted where Key == String {
    fileprivate static var countKeyPath: AnyKeyPath { \Self.count }
    fileprivate static var isEmptyKeyPath: AnyKeyPath { \Self.isEmpty }
    fileprivate static var firstKeyPath: AnyKeyPath? { nil }
}

/// A collection stored as a JSON object, whose keys `json_array_length` does not count.
private protocol SQLObject {}

extension Dictionary: SQLObject {}

/// A collection whose JSON lists its elements in no set order, so two equal ones can differ as text.
private protocol UnorderedCollection {}

extension Set: UnorderedCollection {}

extension Dictionary: UnorderedCollection {}

/// An `Optional`, so the type it wraps can be read from its metatype.
private protocol OptionalType {
    static var wrappedType: Any.Type { get }
}

extension Optional: OptionalType {
    fileprivate static var wrappedType: Any.Type { Wrapped.self }
}

/// A range expression, whose bounds a range's `contains` compares with.
private protocol SQLRange {
    var lowerBound: Any { get }
    var upperBound: Any { get }
    /// Whether the range holds its upper bound, as `a...b` does and `a..<b` does not.
    var isClosed: Bool { get }
}

private extension Optional {
    /// The value `keyPath` reads on the wrapped value, or `nil` when there is none, so a key path chains through an
    /// optional as `?.` does.
    subscript(chaining keyPath: PartialKeyPath<Wrapped>) -> Any? {
        map { (wrapped: Wrapped) -> Any in wrapped[keyPath: keyPath] }
    }
}

extension PredicateExpressions.Variable: SQLExpression {
    fileprivate func read(in query: inout PredicateSQL) -> PredicateSQL.Read? {
        query.scopes[key] == nil ? nil : (key, \Output.self)
    }
}

extension PredicateExpressions.KeyPath: SQLExpression {
    /// What SQLite counts when this is the `count` or `isEmpty` of a ``Counted`` value, rather than reads.
    private var counted: (any Counted.Type)? { Root.Output.self as? any Counted.Type }

    /// Whether this is the `count` or `isEmpty` of a ``Counted`` value.
    private var isCounting: Bool {
        guard let counted else { return false }
        return keyPath as AnyKeyPath == counted.countKeyPath || keyPath as AnyKeyPath == counted.isEmptyKeyPath
    }

    fileprivate func read(in query: inout PredicateSQL) -> PredicateSQL.Read? {
        /// Whether the key path reads each case's raw value, opened on the enum's type. Tried on every case rather
        /// than compared with `\Raw.rawValue`, which names the protocol's requirement where the predicate's key path
        /// names the enum's own property, so the two are never equal.
        func readsRawValue<Raw: RawRepresentable & CaseIterable>(of type: Raw.Type) -> Bool {
            guard let keyPath = keyPath as AnyKeyPath as? KeyPath<Raw, Raw.RawValue> else { return false }
            return Raw.allCases.allSatisfy { (value: Raw) -> Bool in "\(value[keyPath: keyPath])" == "\(value.rawValue)" }
        }
        // A raw-value enum is stored as its raw value, so its `rawValue` reads the enum's own JSON. Only a
        // `CaseIterable` one: a stored type must list its cases, and the key path's own placeholder finds no path for
        // it, since its schema lists the cases where the raw type's does not.
        if let raw = Root.Output.self as? any (RawRepresentable & CaseIterable).Type, readsRawValue(of: raw) {
            return query.read(root)
        }
        // Of text or a collection, only an array's `first` is stored where its key path finds it.
        if let counted, keyPath as AnyKeyPath != counted.firstKeyPath { return nil }
        guard let root = query.read(root) else { return nil }
        return root.keyPath.appending(path: keyPath).map { (keyPath: AnyKeyPath) -> PredicateSQL.Read in (root.variable, keyPath) }
    }

    /// The stored value this reads, or the `count` or `isEmpty` of one.
    fileprivate func sql(in query: inout PredicateSQL) throws -> String {
        guard isCounting, let counted else {
            guard let read = read(in: &query) else {
                throw query.unsupported(because: "reads \(Output.self) from a \(Root.Output.self) that is not stored")
            }
            return try query.sql(of: read)
        }
        let isEmpty: Bool = keyPath as AnyKeyPath == counted.isEmptyKeyPath
        guard let root = query.read(root) else { throw query.unsupported(because: "counts a \(Root.Output.self) that is not stored") }
        if let address = query.reference(root) {
            let from: String = try query.rows(address, joining: false)
            return isEmpty ? "(NOT EXISTS (SELECT 1 \(from)))" : "(SELECT count(*) \(from))"
        }
        if Root.Output.self == String.self {
            let value: String = try query.sql(of: root)
            // Characters, as `String.count` counts them, where SQLite's `length()` counts scalars.
            return isEmpty ? "(\(value) IS '')" : "character_count(\(value))"
        }
        let list: String = try query.list(root)
        let count: String = Root.Output.self is any SQLObject.Type
            ? "(SELECT count(*) FROM \(PredicateSQL.each)(\(list)))"
            : "json_array_length(\(list))"
        return isEmpty ? "(\(count) = 0)" : count
    }
}

extension PredicateExpressions.OptionalFlatMap: SQLExpression {
    /// Gives the transform's variable the wrapped value, read through the same JSON, and returns what `wrapped` reads.
    private func unwrap(in query: inout PredicateSQL) -> PredicateSQL.Read? {
        guard let wrapped = query.read(wrapped), let scope = query.scopes[wrapped.variable] else { return nil }
        if let address = query.reference(wrapped) {
            query.singles[variable.key] = address
            query.scopes[variable.key] = PredicateSQL.targetScope(address.field.target)
            return wrapped
        }
        let parent: (AnyKeyPath) -> JSONRepresentation.Path? = scope.path
        query.scopes[variable.key] = PredicateSQL.Scope(
            path: { (keyPath: AnyKeyPath) -> JSONRepresentation.Path? in
                (keyPath as? PartialKeyPath<Wrapped>)
                    .flatMap { (keyPath: PartialKeyPath<Wrapped>) -> AnyKeyPath? in wrapped.keyPath.appending(path: \Optional<Wrapped>.[chaining: keyPath]) }
                    .flatMap(parent)
            },
            prefix: scope.prefix,
            document: scope.document,
            own: scope.own
        )
        return wrapped
    }

    /// Optional chaining to a stored value, such as `$0.address?.city`, which reads `NULL` when `address` is `nil`.
    fileprivate func read(in query: inout PredicateSQL) -> PredicateSQL.Read? {
        guard unwrap(in: &query) != nil else { return nil }
        // `nil` reads `NULL` too, so the transform must not unwrap.
        return query.withoutUnwrapping { (query: inout PredicateSQL) -> PredicateSQL.Read? in query.read(transform) }
    }

    /// Optional chaining to anything else, such as `$0.subtitle?.isEmpty`, `NULL` when the wrapped value is `nil`.
    fileprivate func sql(in query: inout PredicateSQL) throws -> String {
        if let read = read(in: &query) { return try query.sql(of: read) }
        guard let wrapped = unwrap(in: &query) else {
            throw query.unsupported(because: "chains through a \(Wrapped.self)? that is not stored")
        }
        let value: String = try query.withoutUnwrapping { (query: inout PredicateSQL) throws -> String in try query.sql(transform) }
        return "CASE WHEN \(try query.sql(of: wrapped)) IS NULL THEN NULL ELSE \(value) END"
    }
}

extension PredicateExpressions.ForcedUnwrap: SQLExpression {
    /// What `inner` reads, through `!`, so a key path chains on, as `$0.address!.city`. A placeholder holds every
    /// optional, so the unwrap reads a value whenever the path is found.
    fileprivate func read(in query: inout PredicateSQL) -> PredicateSQL.Read? {
        guard query.unwraps, let inner = query.read(inner) else { return nil }
        return inner.keyPath.appending(path: \Optional<Wrapped>.unsafelyUnwrapped).map { (keyPath: AnyKeyPath) -> PredicateSQL.Read in
            (inner.variable, keyPath)
        }
    }

    /// The value itself: `NULL` for `nil`, which selects nothing, as Swift's unwrap throws.
    fileprivate func sql(in query: inout PredicateSQL) throws -> String {
        guard query.unwraps else { throw query.unsupported(because: "unwraps with ! where SQL's NULL could select a value Swift's error would not, such as under !") }
        return try query.sql(inner)
    }
}

extension PredicateExpressions.CollectionIndexSubscript: SQLExpression, SQLStoredValue {
    /// A stored array's element at a constant index, as `$0.tags[0]`, or `NULL` past its end, which selects nothing,
    /// as Swift's subscript throws there.
    fileprivate func sql(in query: inout PredicateSQL) throws -> String {
        guard query.unwraps else { throw query.unsupported(because: "subscripts an array where SQL's NULL could select a value Swift's error would not, such as under !") }
        guard (Wrapped.Output.self as? any Counted.Type)?.firstKeyPath != nil, let read = query.read(wrapped),
              case .number(let text)? = (index as? any SQLConstant)?.constant?.json, let position = Int(text), position >= 0 else {
            throw query.unsupported(because: "subscripts a \(Wrapped.Output.self) other than a stored array at a constant index")
        }
        let location: (scope: PredicateSQL.Scope, path: JSONRepresentation.Path) = try query.stored(read)
        var path: JSONRepresentation.Path = location.path
        path.append(.index(position))
        return try query.value(at: path, in: location.scope.document)
    }
}

extension PredicateExpressions.DictionaryKeySubscript: SQLExpression, SQLStoredValue {
    fileprivate func sql(in query: inout PredicateSQL) throws -> String {
        try query.value(in: wrapped, for: key, of: Key.Output.self)
    }
}

extension PredicateExpressions.DictionaryKeyDefaultValueSubscript: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws -> String {
        let value: String = try query.value(in: wrapped, for: key, of: Key.Output.self)
        let fallback: String = Output.self == Bool.self ? try query.condition(of: `default`) : try query.sql(`default`)
        return "COALESCE(\(value), \(fallback))"
    }
}

extension PredicateExpressions.Value: SQLExpression, SQLConstant {
    fileprivate var constant: PredicateSQL.Constant? {
        // Text, a `Bool` and an integer, the constants most predicates hold, are their JSON as they are: encoding one
        // and reading it back costs microseconds per fetch for the same JSON. A scalar binds by its JSON, so it needs
        // no JSONB.
        switch value {
        case let text as String: return (.string(text), Data())
        case let flag as Bool: return (.bool(flag), Data())
        case let integer as any BinaryInteger: return (.number("\(integer)"), Data())
        default: break
        }
        guard let type = Output.self as? any Encodable.Type else { return nil }
        return encoded(as: type)
    }

    /// The value as `JSONBEncoder` writes it, so a list or object binds as the bytes a stored one of its type holds, and
    /// as JSON read back from them.
    private func encoded<T: Encodable>(as type: T.Type) -> PredicateSQL.Constant? {
        guard let jsonb: Data = try? JSONBEncoder().encode(value as! T),
              let json: JSONRepresentation = try? JSONBDecoder().decode(JSONRepresentation.self, from: jsonb) else { return nil }
        return (json, jsonb)
    }

    fileprivate func sql(in query: inout PredicateSQL) throws -> String {
        guard let constant else { throw query.unsupported(because: "uses a \(Output.self) constant that does not encode as JSON") }
        return try query.bind(constant)
    }
}

extension PredicateExpressions.NilLiteral: SQLExpression, SQLConstant {
    fileprivate var constant: PredicateSQL.Constant? { (.null, Data([0x00])) }

    fileprivate func sql(in query: inout PredicateSQL) throws -> String { "NULL" }
}

private protocol ReferenceEquality {
    var operands: [(Any, Any)] { get }
}

extension PredicateExpressions.Equal: ReferenceEquality {
    fileprivate var operands: [(Any, Any)] { [(lhs, rhs), (rhs, lhs)] }
}

extension PredicateExpressions.Equal: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws -> String {
        try query.equality(lhs, rhs, of: LHS.Output.self, isEqual: true)
    }
}

extension PredicateExpressions.Equal: SQLIndexable {
    fileprivate func column(in query: inout PredicateSQL) -> (column: String, isEquality: Bool)? {
        // Either side may be the stored value, as `$0.rank > 2` or `2 < $0.rank`.
        let left: PredicateSQL.Read? = query.read(lhs)
        let right: PredicateSQL.Read? = query.read(rhs)
        let column: String? = query.column(of: left, against: rhs, of: LHS.Output.self) ?? query.column(of: right, against: lhs, of: RHS.Output.self)
        return column.map { (column: String) -> (column: String, isEquality: Bool) in (column, true) }
    }
}

extension PredicateExpressions.NotEqual: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws -> String {
        try query.equality(lhs, rhs, of: LHS.Output.self, isEqual: false)
    }
}

extension PredicateExpressions.Comparison: SQLOrdering {
    /// Matched by equality rather than a `switch`, so an operator Foundation adds is refused.
    fileprivate func bareSQL(in query: inout PredicateSQL) throws -> String {
        let symbols: [(PredicateExpressions.ComparisonOperator, String)] = [(.lessThan, "<"), (.lessThanOrEqual, "<="), (.greaterThan, ">"), (.greaterThanOrEqual, ">=")]
        guard let symbol: String = symbols.first(where: { $0.0 == op })?.1 else { throw query.unsupported(self) }
        if PredicateSQL.unwrapped(LHS.Output.self) == Decimal.self {
            return "(\(try query.decimalComparison(lhs, rhs)) \(symbol) 0)"
        }
        guard PredicateSQL.orders(LHS.Output.self) else {
            throw query.unsupported(because: "orders \(LHS.Output.self) values, which SQLite cannot order as their < does")
        }
        return "(\(try query.sql(lhs)) \(symbol) \(try query.sql(rhs))\(PredicateSQL.collation(LHS.Output.self)))"
    }
}

extension PredicateExpressions.Comparison: SQLIndexable {
    fileprivate func column(in query: inout PredicateSQL) -> (column: String, isEquality: Bool)? {
        // Either side may be the stored value, as `$0.rank > 2` or `2 < $0.rank`.
        let left: PredicateSQL.Read? = query.read(lhs)
        let right: PredicateSQL.Read? = query.read(rhs)
        let column: String? = query.column(of: left, against: rhs, of: LHS.Output.self) ?? query.column(of: right, against: lhs, of: RHS.Output.self)
        return column.map { (column: String) -> (column: String, isEquality: Bool) in (column, false) }
    }
}

extension PredicateExpressions.Conjunction: SQLExpression, SQLConjunction {
    fileprivate func sql(in query: inout PredicateSQL) throws -> String {
        "(\(try query.condition(of: lhs)) AND \(try query.condition(of: rhs)))"
    }
}

extension PredicateExpressions.Disjunction: SQLExpression {
    /// Swift tests the right only when the left is false, so only the left's false can select where Swift throws.
    fileprivate func sql(in query: inout PredicateSQL) throws -> String {
        let left: String = try query.withoutUnwrapping { (query: inout PredicateSQL) throws -> String in try query.condition(of: lhs) }
        return "(\(left) OR \(try query.condition(of: rhs)))"
    }
}

extension PredicateExpressions.Negation: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws -> String {
        "(NOT \(try query.withoutUnwrapping { (query: inout PredicateSQL) throws -> String in try query.condition(of: wrapped) }))"
    }
}

extension PredicateExpressions.NilCoalesce: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws -> String {
        let value: String = try query.withoutUnwrapping { (query: inout PredicateSQL) throws -> String in try query.sql(lhs) }
        let fallback: String = Output.self == Bool.self ? try query.condition(of: rhs) : try query.sql(rhs)
        return "COALESCE(\(value), \(fallback))"
    }
}

extension PredicateExpressions.Conditional: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws -> String {
        let condition: String = try query.withoutUnwrapping { (query: inout PredicateSQL) throws -> String in try query.condition(of: test) }
        guard Output.self == Bool.self else {
            return "CASE WHEN \(condition) THEN \(try query.sql(trueBranch)) ELSE \(try query.sql(falseBranch)) END"
        }
        return "CASE WHEN \(condition) THEN \(try query.condition(of: trueBranch)) ELSE \(try query.condition(of: falseBranch)) END"
    }
}

extension PredicateExpressions.Arithmetic: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws -> String {
        let symbols: [(PredicateExpressions.ArithmeticOperator, String)] = [(.add, "+"), (.subtract, "-"), (.multiply, "*")]
        guard let symbol: String = symbols.first(where: { $0.0 == op })?.1 else { throw query.unsupported(self) }
        return try query.arithmetic(lhs, symbol, rhs, of: Output.self)
    }
}

extension PredicateExpressions.IntDivision: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws -> String {
        try query.arithmetic(lhs, "/", rhs, of: Output.self)
    }
}

extension PredicateExpressions.IntRemainder: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws -> String {
        try query.arithmetic(lhs, "%", rhs, of: Output.self)
    }
}

extension PredicateExpressions.UnaryMinus: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws -> String {
        guard Output.self is any BinaryInteger.Type || Output.self == Double.self else { throw query.unsupported(self) }
        return "(- \(try query.sql(wrapped)))"
    }
}

extension PredicateExpressions.ClosedRange: SQLRange {
    fileprivate var lowerBound: Any { lower }
    fileprivate var upperBound: Any { upper }
    fileprivate var isClosed: Bool { true }
}

extension PredicateExpressions.Range: SQLRange {
    fileprivate var lowerBound: Any { lower }
    fileprivate var upperBound: Any { upper }
    fileprivate var isClosed: Bool { false }
}

extension PredicateExpressions.RangeExpressionContains: SQLOrdering {
    /// A range written in the predicate, such as `(1...5).contains($0.rank)`.
    fileprivate func bareSQL(in query: inout PredicateSQL) throws -> String {
        guard let range = range as? any SQLRange else { throw query.unsupported(because: "tests a range it does not write out, such as a captured one") }
        guard PredicateSQL.orders(Element.Output.self) else {
            throw query.unsupported(because: "orders \(Element.Output.self) values, which SQLite cannot order as their < does")
        }
        let collation: String = PredicateSQL.collation(Element.Output.self)
        let lower: String = "\(try query.sql(element)) >= \(try query.sql(range.lowerBound))\(collation)"
        let upper: String = "\(try query.sql(element)) \(range.isClosed ? "<=" : "<") \(try query.sql(range.upperBound))\(collation)"
        return "(\(lower) AND \(upper))"
    }
}

extension PredicateExpressions.SequenceContains: SQLExpression {
    /// A constant list holding a value, such as `ids.contains($0.id)`, as one `IN` whatever its length, or a stored array
    /// or set holding one, such as `$0.labels.contains("A")`.
    fileprivate func sql(in query: inout PredicateSQL) throws -> String {
        let collation: String = PredicateSQL.collation(RHS.Output.self)
        if let list = (sequence as? any SQLConstant)?.constant, case .array(let constants) = list.json {
            // `IN` never matches `NULL`, so a list holding `nil` tests for it on its own. The element is written, and
            // binds, once for each.
            let isNil: String = constants.contains(.null) ? "\(try query.sql(element)) IS NULL OR " : ""
            let value: String = try query.sql(element)
            query.arguments.append(list.jsonb)
            return "(\(isNil)COALESCE(\(value)\(collation) IN (SELECT value FROM json_each(?\(query.arguments.count))), 0))"
        }
        guard let read = query.read(sequence), !(LHS.Output.self is any SQLObject.Type) else {
            throw query.unsupported(because: "looks in a \(LHS.Output.self) that is neither a stored array or set nor constant")
        }
        if let address = query.reference(read), let constant = (element as? any SQLConstant)?.constant?.json {
            return try query.membership(address, constant)
        }
        let source: String = try query.list(read)
        let alias: String = "e\(query.depth)"
        // A list or object element compares by its JSON text, as `json()` writes it from JSONB and from text alike.
        let test: String
        switch (element as? any SQLConstant)?.constant?.json {
        case .array?, .object?: test = "json(\(alias).value) IS \(try query.sql(element))"
        default: test = "\(alias).value IS \(try query.sql(element))\(collation)"
        }
        return "EXISTS (SELECT 1 FROM \(PredicateSQL.each)(\(source)) AS \(alias) WHERE \(test))"
    }
}

extension PredicateExpressions.SequenceContainsWhere: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws -> String {
        try query.elements(of: sequence, LHS.Output.self, as: variable.key, meet: test, all: false)
    }
}

extension PredicateExpressions.SequenceAllSatisfy: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws -> String {
        try query.elements(of: sequence, LHS.Output.self, as: variable.key, meet: test, all: true)
    }
}

extension PredicateExpressions.SequenceMinimum: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws -> String {
        try query.extreme("min", of: elements, Elements.Output.self, Elements.Output.Element.self)
    }
}

extension PredicateExpressions.SequenceMaximum: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws -> String {
        try query.extreme("max", of: elements, Elements.Output.self, Elements.Output.Element.self)
    }
}

extension PredicateExpressions.CollectionContainsCollection: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws -> String {
        guard Base.Output.self == String.self, Other.Output.self == String.self else { throw query.unsupported(self) }
        return "\(JSONFilter.StringMethod.contains.rawValue)(\(try query.sql(base)), \(try query.sql(other)))"
    }
}

extension PredicateExpressions.SequenceStartsWith: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws -> String {
        guard Base.Output.self == String.self, Prefix.Output.self == String.self else { throw query.unsupported(self) }
        return "\(JSONFilter.StringMethod.startsWith.rawValue)(\(try query.sql(base)), \(try query.sql(prefix)))"
    }
}

#if canImport(Darwin)
// Only Apple's Foundation has the expression, so only there can a predicate call the method.
extension PredicateExpressions.StringLocalizedStandardContains: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws -> String {
        guard Root.Output.self == String.self, Other.Output.self == String.self else { throw query.unsupported(self) }
        return "\(JSONFilter.StringMethod.localizedStandardContains.rawValue)(\(try query.sql(root)), \(try query.sql(other)))"
    }
}
#endif

extension PredicateSQL {
    /// A relationship has no path in the holder's JSON. Only the outer model may start a traversal.
    fileprivate func reference(_ read: Read) -> Relationship.Address? {
        guard read.variable == variable else { return nil }
        return relationship(read.keyPath)
    }

    fileprivate static func targetScope<T: Decodable>(_ type: T.Type) -> Scope {
        Scope(path: { key in
            (key as? PartialKeyPath<T>).flatMap { JSONRepresentation.Path(keyPath: $0) }
        }, prefix: [], document: "related.body")
    }

    /// `FROM` and `WHERE` of the references `address`'s property holds for the row the query reads, `shown`, as
    /// `edge`, each with its other end's id, `edge.farID`, and when it was made, `edge.stamp`, and when `joining`, the
    /// value it points at as `related`, `related.body` its document, found by its key. A caller adds its own tests
    /// with `AND`.
    ///
    /// Read through the index on the holder's end of each reference, and the target's primary key, so a test costs
    /// the references of the row it tests, never every reference in the file.
    fileprivate mutating func rows(_ address: Relationship.Address, joining: Bool) throws -> String {
        let field: Relationship.Field = address.field
        if !related.contains(where: { $0 == Relationship.Reference.self }) { related.append(Relationship.Reference.self) }
        let first: Int = arguments.count + 1
        arguments.append(contentsOf: [address.source.type, field.name, Database.tableName(for: field.target)] as [any Sendable])
        var from: String = "FROM " + field.references(of: "reference_id(shown.id)", parameters: first) + " AS edge"
        if joining {
            if !related.contains(where: { $0 == field.target }) { related.append(field.target) }
            from += " JOIN " + field.targets + " AS related ON related.id = reference_key(edge.farID)"
        }
        return from + " WHERE 1"
    }

    fileprivate mutating func membership(_ address: Relationship.Address, _ value: JSONRepresentation) throws -> String {
        if value == .null { return "(NOT EXISTS (SELECT 1 \(try rows(address, joining: false))))" }
        guard let id: JSONRepresentation = value["id"] else { throw unsupported(because: "compares a relationship with a value without an id") }
        return try holding(address, id)
    }

    /// Whether the row the query reads, `shown`, holds the value with `id` through `address`'s property: its key
    /// among the holders the value's references name, read once through the index on the value's end, so a test
    /// costs that value's references, never one lookup per row.
    fileprivate mutating func holding(_ address: Relationship.Address, _ id: JSONRepresentation) throws -> String {
        let field: Relationship.Field = address.field
        if !related.contains(where: { $0 == Relationship.Reference.self }) { related.append(Relationship.Reference.self) }
        let first: Int = arguments.count + 1
        arguments.append(contentsOf: [address.source.type, field.name, Database.tableName(for: field.target), id.referenceText] as [any Sendable])
        return "shown.id IN (\(try field.holders(matching: "= ?\(first + 3)", parameters: first, holder: address.source.type)))"
    }
}
