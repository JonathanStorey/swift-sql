#if canImport(SwiftUI)
public import Foundation
public import SQL
public import SwiftUI

/// The values of `Value` a view shows, from the context in its environment, as SwiftData's `@Query`: drafts included,
/// sorted by `sort`, and read `batchSize` at a time.
///
/// ```swift
/// @Records(where: #Predicate { !$0.isArchived }, sortedBy: [SortDescriptor(\.title)]) private var notes: [Note]
///
/// @Records private var matches: [Note]
/// init(search: String) { _matches = Records(where: #Predicate { $0.title.contains(search) }) }
/// ```
///
/// It holds a ``SQL/Database/Records`` for the environment's context, kept as long as the view, and made again only
/// when the context or what the query reads changes, such as a new search. So the view reads again only what
/// changed: the list when a value is added or removed or an edit touches a key `predicate` or `sort` reads, and
/// otherwise each value that changed. `$notes` depends on the list alone, so `ForEach($notes) { $note in … }` hands
/// each row a `Binding` it reads and edits alone, and an edit redraws that row, not the list.
///
/// The context is the one the nearest `database` or `databaseContext` modifier put in the environment. Without one,
/// as in a preview without the modifier, there are no values, changes go to a scratch database in memory, and the
/// console says so once.
@MainActor @propertyWrapper
public struct Records<Value: Codable & Identifiable & Sendable>: DynamicProperty where Value.ID: Encodable {
    @Environment(Database.Context.self) private var environment: Database.Context?
    /// The wrapper for the context and query read last, kept as long as the view.
    @State private var kept: Kept = Kept()
    private let predicate: Predicate<Value>?
    private let sort: [SortDescriptor<Value>]
    private let batchSize: Int?

    /// The values of `Value` that `predicate` selects, sorted by `sort`, read `batchSize` at a time, or all at once
    /// without one, as `Context.fetch(_:where:sortedBy:limit:)` reads them.
    public init(where predicate: Predicate<Value>? = nil, sortedBy sort: [SortDescriptor<Value>] = [], batchSize: Int? = nil) {
        self.predicate = predicate
        self.sort = sort
        self.batchSize = batchSize
    }

    /// The values read, observing each.
    public var wrappedValue: [Value] {
        records.wrappedValue
    }

    /// The values read, with what it takes to change them and read more, observing the list alone.
    public var projectedValue: Database.Records<Value>.Collection {
        records.projectedValue
    }

    /// The wrapper `update()` made for the environment's context, or one over the scratch database before it ran.
    private var records: Database.Records<Value> {
        kept.records ?? Database.Records(in: Database.scratch.mainContext, where: predicate, sortedBy: sort, batchSize: batchSize)
    }

    /// Makes the wrapper again when the context or what the query reads changed since, before each body.
    /// SwiftUI calls it on the main actor, though `DynamicProperty` declares it nonisolated.
    nonisolated public func update() {
        MainActor.assumeIsolated {
            let context: Database.Context = environment ?? Database.scratch(warning: "@Records of \(Value.self)")
            // A query SQLite cannot run never matches, so its error shows each time.
            let key: [String] = (context.key(of: Value.self, where: predicate, sortedBy: sort) ?? [UUID().uuidString]) + [String(describing: batchSize)]
            guard kept.context !== context || kept.key != key else { return }
            kept.context = context
            kept.key = key
            kept.records = Database.Records(in: context, where: predicate, sortedBy: sort, batchSize: batchSize)
        }
    }

    /// What a ``Records`` property keeps across its view's updates.
    private final class Kept {
        var context: Database.Context?
        var key: [String] = []
        var records: Database.Records<Value>?
    }
}

extension ForEach where Content: View {
    /// A view for each value `records` read, handed a binding that reads it as the context shows it now and drafts
    /// each edit, as SwiftUI's own `ForEach` does for a `Binding` to a collection.
    ///
    /// ```swift
    /// ForEach($notes) { $note in TextField("Title", text: $note.title) }
    /// ```
    ///
    /// Each row reads its value through its binding, so an edit redraws that row alone.
    public init<Value: Codable & Identifiable & Sendable>(
        _ records: Database.Records<Value>.Collection, @ViewBuilder content: @escaping (Binding<Value>) -> Content
    ) where Data == [Value.ID], ID == Value.ID, Value.ID: Encodable {
        // Identified by id alone, so laying out the rows reads no value.
        let ids: [Value.ID] = records.map(\.id)
        let positions: [Value.ID: Int] = Dictionary(zip(ids, ids.indices)) { (first: Int, _: Int) -> Int in first }
        self.init(ids, id: \.self) { (id: Value.ID) -> Content in
            let position: Int = positions[id] ?? 0
            return content(Binding(
                get: { records.current(at: position) },
                set: { (value: Value) -> Void in records.insert(value) }
            ))
        }
    }
}
#endif
