#if canImport(SwiftUI) && os(macOS)
import AppKit
import Foundation
import SQL
import SQLUI
import SwiftUI
import Testing

/// SQLUI's wrappers in real views, hosted in an `NSHostingView` and laid out after each change, counting body runs.
@MainActor @Suite(.serialized) struct SQLUITests {
    struct Note: Codable, Identifiable, Equatable, Sendable {
        var id: String
        var title: String
        var body: String = ""
    }

    /// What the views saw, and how often each body ran.
    @MainActor final class Seen {
        var titles: [String] = []
        var listRuns: Int = 0
        var rowRuns: [String: Int] = [:]
        var detail: String = ""
        var hasChanges: Bool?
    }

    struct NoteList: View {
        @Records(sortedBy: [SortDescriptor(\Note.title)]) private var notes: [Note]
        let seen: Seen

        var body: some View {
            seen.listRuns += 1
            seen.titles = $notes.map(\.title)
            return VStack {
                ForEach($notes) { (note: Binding<Note>) in
                    Row(note: note, seen: seen)
                }
            }
        }
    }

    struct Row: View {
        @Binding var note: Note
        let seen: Seen

        var body: some View {
            seen.rowRuns[note.id, default: 0] += 1
            return Text(note.title + note.body)
        }
    }

    struct SaveButton: View {
        @Environment(\.databaseContext) private var context: Database.Context?
        let seen: Seen

        var body: some View {
            seen.hasChanges = context?.hasChanges
            return Button("Save") { try? context?.save() }
        }
    }

    struct Detail: View {
        @Record var note: Note
        let seen: Seen

        var body: some View {
            seen.detail = note.title
            return Text(note.title)
        }
    }

    /// Hosts `view`, lays it out, and returns the host, to lay out again after each change.
    private func host(_ view: some View) -> NSHostingView<AnyView> {
        let host: NSHostingView<AnyView> = NSHostingView(rootView: AnyView(view))
        host.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
        settle(host)
        return host
    }

    /// Lets SwiftUI apply what changed, then lays the host out.
    private func settle(_ host: NSHostingView<AnyView>) {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()
    }

    /// A database holding two saved notes.
    private func database() throws -> Database {
        let database: Database = try Database()
        database.mainContext.insert(Note(id: "n1", title: "Apples"))
        database.mainContext.insert(Note(id: "n2", title: "Pears"))
        try database.mainContext.save()
        return database
    }

    @Test func aListShowsTheContextsValuesAndFollowsThem() throws {
        let database: Database = try database()
        let seen: Seen = Seen()
        let host: NSHostingView<AnyView> = host(NoteList(seen: seen).database(database))
        #expect(seen.titles == ["Apples", "Pears"])
        database.mainContext.insert(Note(id: "n0", title: "Almonds"))
        settle(host)
        #expect(seen.titles == ["Almonds", "Apples", "Pears"])
    }

    @Test func anEditToOneRowRedrawsThatRowAlone() throws {
        let database: Database = try database()
        let seen: Seen = Seen()
        let host: NSHostingView<AnyView> = host(NoteList(seen: seen).database(database))
        let listRuns: Int = seen.listRuns
        let otherRuns: Int = seen.rowRuns["n1", default: 0]
        let editedRuns: Int = seen.rowRuns["n2", default: 0]
        database.mainContext.insert(Note(id: "n2", title: "Pears", body: "Ripe"))
        settle(host)
        #expect(seen.listRuns == listRuns, "The list's body did not run again.")
        #expect(seen.rowRuns["n1", default: 0] == otherRuns, "The other row did not redraw.")
        #expect(seen.rowRuns["n2", default: 0] > editedRuns, "The edited row redrew.")
    }

    @Test func aRecordShowsTheNewestValue() throws {
        let database: Database = try database()
        let seen: Seen = Seen()
        let host: NSHostingView<AnyView> = host(Detail(note: Note(id: "n1", title: "Stale"), seen: seen).database(database))
        #expect(seen.detail == "Apples")
        database.mainContext.insert(Note(id: "n1", title: "Figs"))
        settle(host)
        #expect(seen.detail == "Figs")
    }

    @Test func aViewReadsTheContextFromTheEnvironment() throws {
        let database: Database = try database()
        let seen: Seen = Seen()
        let editor: Database.Context = Database.Context(database)
        let host: NSHostingView<AnyView> = host(SaveButton(seen: seen).databaseContext(editor).database(database))
        #expect(seen.hasChanges == false)
        database.mainContext.insert(Note(id: "n1", title: "Figs"))
        settle(host)
        #expect(seen.hasChanges == false, "The inner modifier's context is the one read.")
        editor.insert(Note(id: "n1", title: "Dates"))
        settle(host)
        #expect(seen.hasChanges == true)
        editor.rollback()
        settle(host)
        #expect(seen.hasChanges == false)
    }

    @Test func aViewWithoutADatabaseShowsNothing() throws {
        let seen: Seen = Seen()
        _ = host(NoteList(seen: seen))
        #expect(seen.titles.isEmpty)
    }

    @Test func openingTheSameFileTwiceSharesOneDatabase() async throws {
        let url: URL = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).sqlite")
        defer { for suffix: String in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path(percentEncoded: false) + suffix) } }
        var opened: [Database] = []
        let first: Seen = Seen()
        let second: Seen = Seen()
        _ = host(VStack {
            NoteList(seen: first).database(at: url, autosave: nil, autosync: nil) { (result: Result<Database, any Error>) -> Void in
                if case .success(let database) = result { opened.append(database) }
            }
            NoteList(seen: second).database(at: url, autosave: nil, autosync: nil) { (result: Result<Database, any Error>) -> Void in
                if case .success(let database) = result { opened.append(database) }
            }
        })
        // onSetup runs in a main-actor task, which starts once the test suspends.
        try await Task.sleep(for: .milliseconds(100))
        #expect(opened.count == 1, "Only the first call reports the open.")
    }
}
#endif
