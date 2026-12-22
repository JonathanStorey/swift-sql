import Foundation
import Synchronization

extension Database {
    /// One value as a context shows it now, kept up to date through Observation, and writable: setting it drafts the
    /// change, as ``Context/insert(_:)`` does.
    ///
    ///     @Observable final class NoteEditor {
    ///         @ObservationIgnored @Database.Record var note: Note
    ///
    ///         init(note: Note, context: Database.Context) {
    ///             _note = Database.Record(wrappedValue: note, in: context)
    ///         }
    ///     }
    ///
    /// The value handed in says only which value to show: each read shows the context's value with its id, drafts
    /// included, read again only when it may have changed, and the handed value only while the context has none,
    /// such as a new value not inserted yet. Setting the value as it is shown writes nothing, so opening an editor on
    /// a new value and leaving inserts nothing; any other value is drafted, inserting a new one the first time it
    /// changes. A value with another id is a programmer error, ignored in a release build. A record never deletes:
    /// delete through the context.
    ///
    /// A view takes the context from its environment through SQLUI's `@Record` instead, which holds one of these.
    @propertyWrapper
    public struct Record<Value: Codable & Identifiable & Sendable>: Sendable where Value.ID: Encodable {
        /// The context the value is read from, and changes go to.
        public let context: Context
        /// The value handed in: its id names the value shown, and it is shown while the context has none.
        private let handed: Value
        /// What the value shown depends on.
        private let row: Context.Dependency
        /// The value read last, nil while the context has none, with the version it was read at, nil before the first
        /// read. Shared by every copy of the wrapper.
        private let last: Last

        /// The value with `wrappedValue`'s id in `context`, or `wrappedValue` while there is none.
        ///
        /// A database's `mainContext` does not keep its database open, so keep the database itself while the wrapper
        /// is read.
        public init(wrappedValue: Value, in context: Context) {
            self.context = context
            handed = wrappedValue
            row = .row(Database.tableName(for: Value.self), id: Database.Row.ID(key: wrappedValue.id, of: Value.self))
            last = Last()
        }

        /// The value shown, depending on it. Setting it drafts the change unless it is the value shown.
        public var wrappedValue: Value {
            get {
                context.observe(row)
                return last.read.withLock { (last: inout (value: Value?, version: Int?)) -> Value in
                    // Before the read, so a change during it moves past what is kept.
                    let version: Int = context.versions(of: [row])[0]
                    if last.version != version {
                        // A closed or failing database shows the value handed in.
                        last.value = (try? context.fetch(Value.self, id: handed.id)) ?? nil
                        last.version = version
                    }
                    return last.value ?? handed
                }
            }
            nonmutating set {
                guard newValue.id == handed.id else {
                    return assertionFailure("A Database.Record shows \(Value.self) \(handed.id), so it cannot be set to \(newValue.id).")
                }
                let shown: Value = wrappedValue
                if let equatable: any Equatable = shown as? any Equatable {
                    if equatable.isEqual(to: newValue) { return }
                } else if let before: Data = try? JSONBEncoder().encode(shown), let after: Data = try? JSONBEncoder().encode(newValue), before == after {
                    return
                }
                context.insert(newValue)
            }
        }
    }
}

extension Database.Record {
    /// The value a ``Database/Record`` read last, shared by every copy of the wrapper.
    fileprivate final class Last: Sendable {
        let read: Mutex<(value: Value?, version: Int?)> = Mutex((value: nil, version: nil))
    }
}

extension Equatable {
    /// Whether `other` is a value of this type equal to this one, for a value known only as `any Equatable`.
    fileprivate func isEqual(to other: Any) -> Bool {
        (other as? Self).map { (other: Self) -> Bool in self == other } ?? false
    }
}
