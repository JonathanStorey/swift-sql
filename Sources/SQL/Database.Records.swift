public import Foundation
import Observation
import Synchronization

extension Database {
    /// The values of `Value` a context shows, kept up to date through Observation: in a view's body, an `@Observable`
    /// model, a test, or any code that reads them in `withObservationTracking`, as swift-storage's `@Refreshable` is.
    ///
    ///     @Observable final class NoteList {
    ///         @ObservationIgnored @Database.Records private var notes: [Note]
    ///
    ///         init(context: Database.Context) {
    ///             _notes = Database.Records(in: context, where: #Predicate { !$0.isArchived }, sortedBy: [SortDescriptor(\.title)])
    ///         }
    ///     }
    ///
    /// A view takes the context from its environment through SQLUI's `@Records` instead, which holds one of these.
    ///
    /// The values are what ``Context/fetch(_:where:sortedBy:limit:)`` returns, drafts included, read again only when
    /// that may have changed: a value added or removed, an edit to a key the predicate or sort reads, a rollback, or
    /// a commit to the table, such as the server's. An edit to another key reads that value alone again. Reading
    /// `wrappedValue` makes the reader depend on the list and on each value; reading `$` depends on the list alone,
    /// leaving each value to whoever reads it, such as a row.
    ///
    /// Mark it `@ObservationIgnored` in an `@Observable` class: the macro and a property wrapper cannot both own the
    /// property, and the wrapper tells its readers itself.
    @propertyWrapper
    public struct Records<Value: Codable & Identifiable & Sendable>: Sendable where Value.ID: Encodable {
        /// The context the values are read from, and changes go to.
        public let context: Context
        private let predicate: Predicate<Value>?
        private let sort: [SortDescriptor<Value>]
        /// How many values each batch reads, or nil when every value is read at once.
        private let batchSize: Int?
        /// What was read last, shared by every copy of the wrapper.
        private let last: Last

        /// The values of `Value` in `context` that `predicate` selects, sorted by `sort`, read `batchSize` at a time, or
        /// all at once without one.
        ///
        /// Reading the values themselves checks each one's version, so a list of thousands without a batch size is
        /// best shown through its `$` collection, as `ForEach($notes)` does, which checks only the list's.
        ///
        /// A context made with `Context(_:)` keeps its database open while the wrapper holds it. A database's
        /// `mainContext` does not, so keep the database itself while the wrapper is read.
        public init(in context: Context, where predicate: Predicate<Value>? = nil, sortedBy sort: [SortDescriptor<Value>] = [], batchSize: Int? = nil) {
            self.context = context
            self.predicate = predicate
            self.sort = sort
            self.batchSize = batchSize.map { (size: Int) -> Int in Swift.max(size, 1) }
            last = Last()
        }

        /// The values read, each as the context shows it now. Reading them depends on the list and on each value.
        public var wrappedValue: [Value] {
            read(observingValues: true).values
        }

        /// The values read, with what it takes to change them and read more, depending on the list alone.
        public var projectedValue: Collection {
            read(observingValues: false)
        }

        /// The values as `last` keeps them, read again where they may have changed: the whole list when its
        /// dependencies moved or more batches were asked for, otherwise only the values whose own versions moved,
        /// when `observingValues`, which also makes the reader depend on each value.
        private func read(observingValues: Bool) -> Collection {
            last.registrar.access(last, keyPath: \.batches)
            return last.state.withLock { (state: inout State) -> Collection in
                do {
                    let dependencies: [Context.Dependency]
                    if let kept: [Context.Dependency] = state.dependencies {
                        dependencies = kept
                    } else {
                        dependencies = try context.dependencies(of: Value.self, where: predicate)
                        state.dependencies = dependencies
                    }
                    for dependency: Context.Dependency in dependencies { context.observe(dependency) }
                    // Versions before the read, so a change during it moves them past what is kept.
                    let versions: [Int] = context.versions(of: dependencies)
                    if state.versions != versions || state.read != state.batches {
                        let table: String = Database.tableName(for: Value.self)
                        let limit: Int? = batchSize.map { (size: Int) -> Int in size * state.batches }
                        // Drafts edited between the fetch and noting each row's version would count as read: if any
                        // were, every row's version is left unknown, so the next read fetches each one again.
                        let edits: Int = context.edits()
                        state.values = try context.fetch(Value.self, where: predicate, sortedBy: sort, limit: limit)
                        state.ids = state.values.map { (value: Value) -> Context.Dependency in .row(table, id: Database.Row.ID(key: value.id, of: Value.self)) }
                        state.rows = context.versions(of: state.ids)
                        if context.edits() != edits { state.rows = Array(repeating: -1, count: state.rows.count) }
                        state.total = batchSize == nil ? state.values.count : try context.fetchCount(Value.self, where: predicate)
                        state.versions = versions
                        state.read = state.batches
                        state.error = nil
                    } else if observingValues {
                        let now: [Int] = context.versions(of: state.ids)
                        for index: Int in state.values.indices where now[index] != state.rows[index] {
                            // Gone, it stays until the list itself is read again.
                            if let fresh: Value = try context.fetch(Value.self, id: state.values[index].id) { state.values[index] = fresh }
                            state.rows[index] = now[index]
                        }
                    }
                } catch {
                    // A predicate or sort SQLite cannot run, or a failing database: no values, and the error to show.
                    state.values = []
                    state.ids = []
                    state.rows = []
                    state.total = 0
                    state.error = error
                }
                if observingValues {
                    for row: Context.Dependency in state.ids { context.observe(row) }
                }
                return Collection(values: state.values, total: state.total, error: state.error, context: context, batchSize: batchSize, batches: state.batches, last: last)
            }
        }
    }
}

extension Database.Records {
    /// What a ``Database/Records`` read last: its values with each one's version, the list's dependencies and their
    /// versions, and how many batches were asked for and read.
    fileprivate struct State {
        var dependencies: [Database.Context.Dependency]? = nil
        var versions: [Int] = []
        var values: [Value] = []
        /// Each value's dependency, and its version when read.
        var ids: [Database.Context.Dependency] = []
        var rows: [Int] = []
        var total: Int = 0
        var error: (any Error)? = nil
        /// How many batches are asked for, at least 1, and how many the values hold, 0 before the first read.
        var batches: Int = 1
        var read: Int = 0
    }

    /// The state every copy of a wrapper shares, which tells its readers when more batches are asked for.
    fileprivate final class Last: Observable, Sendable {
        let registrar: ObservationRegistrar = ObservationRegistrar()
        let state: Mutex<State> = Mutex(State())

        /// The key path asking for more batches is observed through, never read for its value.
        var batches: Int { 0 }

        /// Asks for one more batch, and tells whoever read the list.
        func loadMore() {
            registrar.withMutation(of: self, keyPath: \.batches) {
                state.withLock { (state: inout State) -> Void in state.batches += 1 }
            }
        }
    }

    /// The values a ``Database/Records`` read, as `FetchedResults` is for `@FetchRequest`: read-only, in order, and
    /// able to change them through the context they came from.
    ///
    ///     ForEach(notes.indices, id: \.self) { … }
    ///     if $notes.count < $notes.totalCount { ProgressView().onAppear { $notes.loadMore() } }
    ///
    /// With a batch size, the values are always the first ones in order, so those already shown keep their places as
    /// ``loadMore()`` adds a batch.
    public struct Collection: RandomAccessCollection, Sendable {
        fileprivate let values: [Value]
        /// How many values there are, read or not, as ``Database/Context/fetchCount(_:where:)`` counts them, never below
        /// how many were read. Without a batch size, every value is read.
        public let totalCount: Int
        /// Why the values could not be read, such as a predicate SQLite cannot run, or nil.
        public let error: (any Error)?
        /// The context the values came from, and changes go to.
        public let context: Database.Context
        private let batchSize: Int?
        private let batches: Int
        private let last: Last

        fileprivate init(values: [Value], total: Int, error: (any Error)?, context: Database.Context, batchSize: Int?, batches: Int, last: Last) {
            self.values = values
            totalCount = Swift.max(total, values.count)
            self.error = error
            self.context = context
            self.batchSize = batchSize
            self.batches = batches
            self.last = last
        }

        public var startIndex: Int { values.startIndex }
        public var endIndex: Int { values.endIndex }

        /// The value at `position` as the list read it.
        public subscript(position: Int) -> Value { values[position] }

        /// The value at `position` as the context shows it now, read again when it changed since the list was read,
        /// and depended on by whoever reads it, such as a row, so an edit reaches that row alone.
        public func current(at position: Int) -> Value {
            let value: Value = values[position]
            return (try? context.fetch(Value.self, id: value.id)) ?? value
        }

        /// Reads one more batch, or nothing once every value is read.
        public func loadMore() {
            if let batchSize, batchSize * batches < totalCount { last.loadMore() }
        }

        /// Drafts `value` in the context, as ``Database/Context/insert(_:)`` does. It shows wherever the sort puts it.
        public func insert(_ value: Value) {
            context.insert(value)
        }

        /// Drafts the deletion of `value`, as ``Database/Context/delete(_:id:)`` does.
        public func delete(_ value: Value) {
            context.delete(Value.self, id: value.id)
        }

        /// Drafts the deletion of the values at `offsets`, for `onDelete`.
        public func delete(atOffsets offsets: IndexSet) {
            for offset: Int in offsets { delete(values[offset]) }
        }
    }
}
