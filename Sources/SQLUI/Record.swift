#if canImport(SwiftUI)
public import SQL
public import SwiftUI

/// One value as a view shows and changes it: the newest the environment's context has with the handed value's id,
/// drafts included, writable as `@State` and `@Bindable` are.
///
/// ```swift
/// struct NoteDetail: View {
///     @Record var note: Note   // memberwise: NoteDetail(note: note)
///
///     var body: some View {
///         TextField("Title", text: $note.title)
///     }
/// }
/// ```
///
/// The value handed over says only which value to show, as ``SQL/Database/Record`` describes, so a parent handing
/// over a copy it read a while ago, such as a navigation route, shows the value as it is now. Setting the value, or
/// an edit through `$note`, drafts the change, unless it is the value shown, so opening an editor on a new value and
/// leaving inserts nothing. A new value belongs to the view that makes it, in `@State`, and is handed down from there:
/// a `Note()` written in a body is made again, with a new id, on every update.
///
/// Without a `database` modifier the handed value is shown, changes go to a scratch database in memory, and the
/// console says so once.
@MainActor @propertyWrapper
public struct Record<Value: Codable & Identifiable & Sendable>: DynamicProperty where Value.ID: Encodable {
    @Environment(Database.Context.self) private var environment: Database.Context?
    /// The wrapper for the context and id read last, kept as long as the view.
    @State private var kept: Kept = Kept()
    /// The value the parent handed over last.
    private let handed: Value

    /// The value with `wrappedValue`'s id in the environment's context, or `wrappedValue` while there is none.
    public init(wrappedValue: Value) {
        handed = wrappedValue
    }

    /// The value, observing it. Setting it drafts the change unless it is the value shown.
    public var wrappedValue: Value {
        get { kept.record?.wrappedValue ?? handed }
        nonmutating set { (kept.record ?? Database.Record(wrappedValue: handed, in: Database.scratch.mainContext)).wrappedValue = newValue }
    }

    /// A binding to the value, which drafts each change as setting the value does.
    public var projectedValue: Binding<Value> {
        Binding(get: { self.wrappedValue }, set: { (value: Value) -> Void in self.wrappedValue = value })
    }

    /// Makes the wrapper again when the context or the handed value's id changed since, before each body.
    /// SwiftUI calls it on the main actor, though `DynamicProperty` declares it nonisolated.
    nonisolated public func update() {
        MainActor.assumeIsolated {
            let context: Database.Context = environment ?? Database.scratch(warning: "@Record of \(Value.self)")
            guard kept.context !== context || kept.id != handed.id else { return }
            kept.context = context
            kept.id = handed.id
            kept.record = Database.Record(wrappedValue: handed, in: context)
        }
    }

    /// What a ``Record`` property keeps across its view's updates.
    private final class Kept {
        var context: Database.Context?
        var id: Value.ID?
        var record: Database.Record<Value>?
    }
}
#endif
