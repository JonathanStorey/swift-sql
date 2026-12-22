#if canImport(SwiftUI)
public import Foundation
import os
public import SQL
public import SwiftUI

extension EnvironmentValues {
    /// The context `@Records` and `@Record` read and draft in, and a view saves or rolls back, as `modelContext` is
    /// for SwiftData; nil where no `database` modifier put one, or its file could not open.
    ///
    /// ```swift
    /// @Environment(\.databaseContext) private var context
    ///
    /// Button("Save") { try? context?.save() }
    ///     .disabled(context?.hasChanges != true)
    /// ```
    @Entry public var databaseContext: Database.Context? = nil
}

extension View {
    /// Opens the database at `url` that syncs with `server`, once, and puts its `mainContext` in the environment for
    /// these views and their `@Records` and `@Record` properties, as `modelContainer(for:)` does for SwiftData.
    ///
    /// ```swift
    /// WindowGroup {
    ///     NoteList()
    ///         .database(server: CKRecordServer(container: .default()))
    /// }
    /// ```
    ///
    /// The database opens the first time any `database(at:)` asks for its file, and every later call for that file,
    /// from any view or window, shares it, so redrawing never reopens it and every window shares one `mainContext`.
    /// `server` is made only then. The main context saves as `autosave` says, and the database syncs as `autosync`
    /// says; with `nil`, only when the app calls `save()` or `sync()`. As the scene becomes active, views hear of
    /// what another process, such as a widget or an app extension, committed to the file.
    ///
    /// When the file cannot open, `onSetup` hears the error and no context goes in the environment, so the views show
    /// no stored values: nothing is quietly kept in memory and lost. A failed save or sync goes to the
    /// `onDatabaseError(perform:)` handler shown last.
    public func database(
        at url: URL = Database.defaultURL,
        server: @autoclosure () -> any SyncableServer = Local(),
        autosave: AutosaveStrategy? = .whenInactive,
        autosync: SyncStrategy? = .automatic(after: .seconds(2)),
        onSetup: @escaping (Result<Database, any Error>) -> Void = { _ in }
    ) -> some View {
        modifier(DatabaseHost(database: Database.opened(at: url, server: server, onSetup: onSetup), autosave: autosave, autosync: autosync))
    }

    /// Puts `database.mainContext` in the environment, for a database the app opened itself, as `modelContainer(_:)`
    /// does for SwiftData. It neither saves nor syncs on its own.
    public func database(_ database: Database) -> some View {
        environment(\.databaseContext, database.mainContext)
    }

    /// Puts `context` in the environment in place of the main context, for views whose drafts are kept apart, such
    /// as a sheet saved or dropped as a whole, as `modelContext(_:)` does for SwiftData.
    ///
    /// ```swift
    /// @State private var editor = Database.Context(database)
    ///
    /// NoteEditor(note: note)
    ///     .databaseContext(editor)   // Save calls editor.save(), Cancel editor.rollback()
    /// ```
    public func databaseContext(_ context: Database.Context) -> some View {
        environment(\.databaseContext, context)
    }

    /// Hands `action` each error that no call of the app's could throw, an autosave or autosync that failed, while
    /// this view is shown: the view shown last hears each error, and when it goes, the one shown before it.
    ///
    /// ```swift
    /// NoteList()
    ///     .onDatabaseError { failure = $0 }
    /// ```
    public func onDatabaseError(perform action: @escaping (any Error) -> Void) -> some View {
        modifier(DatabaseErrorHandler(action: action))
    }
}

extension Scene {
    /// Puts `database.mainContext` in the environment of every window, for a database the app opened itself. It
    /// neither saves nor syncs on its own: give the root view `database(at:server:autosave:autosync:onSetup:)` for
    /// that.
    public func database(_ database: Database) -> some Scene {
        environment(\.databaseContext, database.mainContext)
    }
}

/// When the main context of a database `database(at:)` opened saves on its own.
public enum AutosaveStrategy: Sendable {
    /// As the scene goes inactive or to the background, as SwiftData's main context does.
    case whenInactive
    /// `delay` after the first change since the last save, and as the scene goes inactive.
    case after(Duration)
}

/// When a database `database(at:)` opened syncs on its own.
public enum SyncStrategy: Sendable {
    /// As the scene becomes active, and `delay` after each save of the main context, so a burst of saves syncs once.
    case automatic(after: Duration)
}

extension Database {
    /// Where `database(at:)` keeps the app's database by default: `<bundle id>.sqlite` in Application Support,
    /// whose folder is made the first time it is asked for.
    public static var defaultURL: URL {
        let folder: URL = URL.applicationSupportDirectory
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appending(path: "\(Bundle.main.bundleIdentifier ?? "Database").sqlite")
    }

    /// Each database `database(at:)` opened, by its file's path, so every view asking for a file shares one.
    @MainActor private static var opened: [String: Database] = [:]

    /// The database at `url`, opened with `server` the first time it is asked for, and shared after; or nil when it
    /// cannot open. The first call tells `onSetup` how the open went, on the next turn of the main actor, never during
    /// the body that asked.
    @MainActor static func opened(at url: URL, server: () -> any SyncableServer, onSetup: @escaping (Result<Database, any Error>) -> Void) -> Database? {
        let path: String = url.path(percentEncoded: false)
        if let database: Database = opened[path] { return database }
        let result: Result<Database, any Error> = Result { try Database(at: url, server: server()) }
        if case .success(let database) = result { opened[path] = database }
        Task { @MainActor in onSetup(result) }
        return try? result.get()
    }

    /// A database in memory for views with no context in their environment, as in a preview without a `database`
    /// modifier, so their properties work, and what they change goes nowhere.
    @MainActor static let scratch: Database = {
        do { return try Database() } catch { preconditionFailure("A database in memory could not open: \(error)") }
    }()

    /// The scratch database's main context, saying once on the console that `property` has no context.
    @MainActor static func scratch(warning property: String) -> Database.Context {
        if !warned.contains(property) {
            warned.insert(property)
            Logger(subsystem: "SQLUI", category: "Environment").warning("\(property, privacy: .public) has no database context, so it shows nothing and its changes go nowhere. Give the view a database modifier.")
        }
        return scratch.mainContext
    }

    /// The properties ``scratch(warning:)`` has warned of.
    @MainActor private static var warned: Set<String> = []
}

/// The error handlers `onDatabaseError(perform:)` added, by the context they are for, the last added hearing each error.
@MainActor private var errorHandlers: [ObjectIdentifier: [(view: UUID, action: (any Error) -> Void)]] = [:]

/// Hands `error`, caught saving or syncing `context` on its own, to the handler shown last, and logs it.
@MainActor private func report(_ error: any Error, from context: Database.Context, doing work: String) {
    Logger(subsystem: "SQLUI", category: "Database").error("\(work, privacy: .public) failed: \(String(describing: error), privacy: .public)")
    errorHandlers[ObjectIdentifier(context)]?.last?.action(error)
}

/// Puts an opened database's main context in the environment, and saves and syncs it as its strategies say.
private struct DatabaseHost: ViewModifier {
    let database: Database?
    let autosave: AutosaveStrategy?
    let autosync: SyncStrategy?
    @Environment(\.scenePhase) private var phase: ScenePhase
    /// The autosave waiting out its delay, and the sync waiting out its own.
    @State private var saving: Task<Void, Never>?
    @State private var syncing: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .environment(\.databaseContext, database?.mainContext)
            .onChange(of: phase, initial: true) { (_: ScenePhase, phase: ScenePhase) -> Void in
                guard let database else { return }
                if phase == .active {
                    database.noticeOtherConnectionsCommits()
                    if autosync != nil { sync(database) }
                } else if autosave != nil {
                    save(database)
                }
            }
            .onChange(of: database?.mainContext.hasChanges ?? false) { (_: Bool, hasChanges: Bool) -> Void in
                guard let database, hasChanges, case .after(let delay)? = autosave else { return }
                saving?.cancel()
                saving = Task { @MainActor in
                    try? await Task.sleep(for: delay)
                    if !Task.isCancelled { save(database) }
                }
            }
    }

    /// Saves the main context when it holds drafts, then schedules a sync after it.
    private func save(_ database: Database) {
        saving?.cancel()
        let context: Database.Context = database.mainContext
        guard context.hasChanges else { return }
        do {
            try context.save()
        } catch {
            return report(error, from: context, doing: "Autosave")
        }
        guard case .automatic(let delay)? = autosync else { return }
        syncing?.cancel()
        syncing = Task { @MainActor in
            try? await Task.sleep(for: delay)
            if !Task.isCancelled { sync(database) }
        }
    }

    /// Syncs the database in a task, reporting a failure.
    private func sync(_ database: Database) {
        Task { @MainActor in
            do { try await database.sync() } catch { report(error, from: database.mainContext, doing: "Autosync") }
        }
    }
}

/// Adds a handler for the environment's context while the view is shown, for `onDatabaseError(perform:)`.
private struct DatabaseErrorHandler: ViewModifier {
    @Environment(\.databaseContext) private var context: Database.Context?
    /// Names this view's handler, kept as long as the view.
    @State private var view: UUID = UUID()
    let action: (any Error) -> Void

    func body(content: Content) -> some View {
        content
            .onAppear {
                guard let context else { return }
                errorHandlers[ObjectIdentifier(context), default: []].append((view: view, action: action))
            }
            .onDisappear {
                guard let context else { return }
                errorHandlers[ObjectIdentifier(context)]?.removeAll { (handler: (view: UUID, action: (any Error) -> Void)) -> Bool in handler.view == view }
            }
    }
}
#endif
