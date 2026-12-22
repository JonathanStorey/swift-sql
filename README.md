# swift-sql

A SQLite store for plain `Codable` Swift values, shaped like SwiftData: a `Database` holds your values, and a
`Database.Context` keeps your changes until you save them. Every value is stored as SQLite's binary JSON (JSONB), one
table per type, so a type needs no schema, no macros and no protocol beyond `Codable` and `Identifiable`. Fields your
app does not know, such as ones a newer version of the app added, survive every edit.

The store is built for sync. Each row keeps the server's version beside your own change, so a change that arrives from
a server merges with an edit made on the device, field by field, by the merge rules of
[swift-versioning](https://github.com/JonathanStorey/swift-versioning).

## Requirements

- Swift 6.2 or later.
- macOS, iOS, tvOS, watchOS and visionOS 26 or later, whose SQLite 3.51 reads and writes JSONB.
- Linux with `libsqlite3-dev`, SQLite 3.45 or later.

## Adding the package

```swift
dependencies: [
    .package(url: "https://github.com/JonathanStorey/swift-sql", branch: "main"),
],
targets: [
    .target(name: "MyApp", dependencies: [.product(name: "SQL", package: "swift-sql")]),
]
```

## Storing values

Any `Codable` and `Identifiable` type can be stored, as it is.

```swift
import SQL

struct Note: Codable, Identifiable {
    var id: UUID = UUID()
    var title: String
    var body: String = ""
    var isDone: Bool = false
}

let database: Database = try Database(at: URL.documentsDirectory.appending(path: "Notes.sqlite"))
let context: Database.Context = database.mainContext

var note: Note = Note(title: "Groceries")
context.insert(note)
try context.save()

note.isDone = true
context.insert(note)          // Inserting a value with the same id replaces it.
context.delete(Note.self, id: note.id)
try context.save()
```

`Database()` with no URL opens a database in memory, which lasts as long as the database and its contexts.

`insert(_:)` and `delete(_:id:)` never throw, as SwiftData's do not: they only write the context's drafts, which live
in memory. `save()` merges every draft into the database in one transaction. It is all or nothing: if any draft fails,
nothing is written, and every draft still waits.

## Files beside a value

Use `@Asset` on a top-level optional property. Its value can be `Data` or a `RawRepresentable` whose raw value is
`Data`. A custom type that conforms to `Mergeable` can merge concurrent edits to the file.

```swift
struct Page: Codable, Identifiable {
    var id: UUID = UUID()
    @Asset var scan: Data? = nil
}

var page: Page = Page()
page.$scan = fileURL
context.insert(page)
try context.save()
```

Assigning `page.scan` writes a temporary file. Assigning `page.$scan` points to an existing file. Keep that file
available through save. Inserting a draft leaves it in place. Saving copies it into `Notes.sqlite.assets` beside
`Notes.sqlite`, publishing the copy under its checksum only once complete. Equal files share a copy. Treat fetched
files as read-only and assign a new value to edit one. A missing file reads as `nil`.

Move or back up the folder with the database. Rows store relative names, and fetching resolves them to file URLs.
Each write counts how many versions of a row name each file: its value, the server's version, a merge's base and an unanswered upload. Reopening removes the files whose count reached zero, and copies from a save that rolled back, without reading any row. While another
process, such as an app extension, is saving, reopening skips this rather than wait, and the next open does it. A database in
memory removes its temporary folder when released. The schema marks each file with `x-asset`, and a server sends each
file as its own record field, as the next section describes.

## Reading values

A context reads its own drafts first, then the database's last commit.

```swift
let one: Note? = try context.fetch(Note.self, id: id)

let open: [Note] = try context.fetch(
    Note.self,
    where: #Predicate { !$0.isDone },
    sortedBy: [SortDescriptor(\.title)],
    limit: 50
)

let count: Int = try context.fetchCount(Note.self, where: #Predicate { !$0.isDone })
```

Predicates and sorts run in SQLite, translated from Foundation's `Predicate` and `SortDescriptor`. Each one gives the
same answer Swift's own `evaluate` and `sorted(using:)` would, or the fetch throws before reading anything. Text
compares as `String` compares it, and a `Decimal` compares exactly.

A fetch never waits on a save running on another thread. A context reads the database's file through a read-only
attachment, from the last commit.

The second fetch of a shape in a launch asks for an index on what it filters and sorts by, and the next save builds it.
From then on, in this launch and later ones, the fetch reads through that index. A table keeps at most six such
indexes, and one no fetch has asked for in a launch gives way to a new one.

## Relationships

Declare a to-many property with `@References` and a to-one property with `@Reference`. The macros generate a
getter and private storage, so give the model an initializer. Holders must be `Sendable` and both IDs must be
`Codable`. Each link is a `Relationship.Reference`, its own row, synced like any other value and identified by the
two endpoints and their property names, so two devices making the same link make one row. Fetching a holder doesn't
load the related values or put them in its JSON.

```swift
struct Shelf: Codable, Identifiable, Sendable {
    let id: String
    @References(deleteRule: .cascade) var books: [Book]

    init(id: String) { self.id = id }
}

struct Book: Codable, Identifiable, Sendable {
    let id: String
    var title: String
    @Reference(from: \Shelf.books) var shelf: Shelf?

    init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}

let shelf = Shelf(id: "history")
let book = Book(id: "b1", title: "The Silk Roads")
try context.insert(book, into: shelf.books)
try context.save()

let books = try context.fetch(shelf.books)
let owner = try context.fetch(book.shelf)
let count = try context.fetchCount(shelf.books)
let byID = try context.fetch(\Shelf.books, of: "history")
let matches = try context.fetch(Shelf.self, where: #Predicate {
    $0.books.contains { $0.title.starts(with: "The") }
})
```

Pass the property directly to the context. On its own, `shelf.books` is empty and `book.shelf` is nil.
The projected handle supports the same edits, such as `try shelf.$books.remove(book, using: context)`.
Adding a link inserts either missing endpoint, preserves existing values, and replaces an earlier to-one link.
The inverse reads the same row. A property can also stand alone, or answer itself with `from: \Person.self`.

The default `.nullify` removes links when a holder is deleted. Use `.cascade` with a to-one inverse to delete
its targets too. With `.deleteOrphans`, removing a link or deleting the holder deletes a target only if nothing
holds it at save time. Moving a target within a save is safe.

Predicates can test one relationship hop. Compare a to-one property to nil or a value, or read a stored property
through optional chaining. Use `contains`, `allSatisfy`, `count` and `isEmpty` on a to-many property. Membership
compares IDs. In a predicate, counts and ID lookups can see links before the target arrives during sync. A fetch
of the related values or a test of their fields skips missing targets. All reads include the context's drafts.
Each read goes through an index on the holder's end of its links and the target's primary key, so it costs the
holder's own links, never every link in the file.

## Contexts

`database.mainContext` is the context an app uses on its main thread, as `ModelContainer.mainContext` is. It does not
keep the database alive, so keep the database for as long as you use it.

Background work makes a context of its own, which keeps its database alive:

```swift
let background: Database.Context = Database.Context(database)
background.insert(Note(title: "Imported"))
try background.save()
```

Each context keeps its own drafts, so two contexts can edit the same value. Changes to different fields both survive,
and where both changed the same field, the later save wins.

`rollback()` drops every draft a context holds, and `hasChanges` says whether any wait.

## Watching values

Every read through a context tells its reader when what it read changes, through Observation, which ships with Swift
on every platform: a SwiftUI view's body, `withObservationTracking`, and `Observations` hear it alike. A list hears of
values added or removed and of edits to the keys its predicate and sort read, a value read by id hears of its own
changes, and every read hears of commits to its table, such as another context's save or the server's. A change
another thread makes during the read itself may go untold, since Observation starts watching once the read ends, and
the next read shows it.

`Database.Records` and `Database.Record` keep a list or one value up to date, reading again only what changed, in a
view model, a test, or anywhere else:

```swift
@Observable final class NoteList {
    @ObservationIgnored @Database.Records var notes: [Note]

    init(context: Database.Context) {
        _notes = Database.Records(in: context, sortedBy: [SortDescriptor(\.title)], batchSize: 50)
    }
}
```

`$notes` is the list's collection, with `totalCount`, `loadMore()`, `insert(_:)` and `delete(atOffsets:)`. Reading
`notes` depends on each value too, and reading `$notes` on the list alone, so a row that reads its own value redraws
alone. Without a batch size, a list of thousands reads fastest through `$notes`. A wrapper on a context made with
`Context(_:)` keeps its database open; one on `mainContext` does not, so keep the database while it is read. A `Database.Record` shows the context's value with the handed value's id, and setting it drafts the change
unless it is what it shows.

## SwiftUI

The `SQLUI` library adds what only SwiftUI has. It builds empty on Linux, and `SQL` never imports SwiftUI.

```swift
import SQLUI

WindowGroup {
    NoteList()
        .database(server: MyServer())   // opens Database.defaultURL once, saves when inactive, syncs
}

struct NoteList: View {
    @Records(sortedBy: [SortDescriptor(\.title)]) private var notes: [Note]

    var body: some View {
        List {
            ForEach($notes) { $note in TextField("Title", text: $note.title) }
                .onDelete { $notes.delete(atOffsets: $0) }
        }
        .refreshable { try? await $notes.context.refresh() }
    }
}
```

`@Records` and `@Record` take the context from the environment and hold a `Database.Records` or `Database.Record`.
`ForEach($notes)` hands each row a binding that edits its note as a draft, and an edit redraws that row alone.
`.database(_:)` and `.databaseContext(_:)` put a database's main context, or another context, in the environment, where
a Save button finds it with `@Environment(\.databaseContext)`. `onDatabaseError(perform:)` hears an autosave or autosync
that failed. When the file cannot open, `onSetup` hears the error and the views show nothing, rather than keeping
changes in memory that would be lost.

## When a save cannot merge

A save merges each draft with the value it was made from and the database's current value. Most changes merge without
help. A few cannot, such as a deletion here of a value another device edited, and then the row keeps a
`Database.Failure` that says why:

```swift
if let failure: Database.Failure = try context.failure(of: Note.self, id: note.id) {
    // Show it beside the note. Inserting or deleting the note again saves the app's choice.
}
```

## Registering types

Nothing needs to be registered. A type is registered on its first save. An app may register its types at launch, so
that changes a server or another version of the app left waiting are merged in one transaction, before anything reads
them:

```swift
try database.register(Note.self, Folder.self)
```

Stored enums must be raw-value enums that conform to `CaseIterable`, and dictionaries must be keyed by `String`. A type
that breaks these rules is a programmer error, and traps on its first use.

## Syncing

A database syncs with any `SyncableServer`, given when it opens. `Database` stays one concrete type, so a server's own
types never reach the app: records travel as JSON text, and a server keeps its tags and change token as `Data`.

```swift
let database: Database = try Database(at: url, server: MyServer())
try await database.sync()   // fetchChanges(into:), then sendChanges(from:)
```

A server implements `fetchChanges(into:)` and `sendChanges(from:)`, and `start(session:)` if it syncs on its own
schedule. Both work through a `Database.Session`:

- `token()` is where the last fetch ended. Each page of changes is saved by `transaction(_:)`, whose `Batch` inserts
  each `Database.Snapshot` (type, id, JSON or nil for a deletion, and the server's tag) and then the page's token.
- `pending(limit:)` hands out the uploads. Each carries an `upload` key the server must keep with the version it saves,
  so an upload sent again after a lost answer is answered as the first send was, and no change is saved twice. A
  server answers each in a transaction with `insert(_:tag:)`, `insert(_:failure:)` or `insert(conflicted:)`.
- An upload's `theirs` is the server's version as stored here, to compute a patch against with swift-versioning's
  `JSONRepresentation.difference(from:)`; the server's package depends on swift-versioning itself.
- An upload's `assets` maps each `@Asset` field to its file's name, and `url(forAsset:)` is the file to send. A
  download hands its files to `insert(_:assets:)`, and the save copies them into the database's folder.

A download never merges inside the server's transaction. It merges with a change made here at the app's next save,
or once its type registers, so a server needs no list of the app's types and syncs types it cannot read. Calls to
`sync()` made while one runs share the next run, and `Context.refresh()` runs one for a pull to refresh. `Local`, the default server, never syncs.

## JSONB coders

`JSONBEncoder` and `JSONBDecoder` are public, and read and write SQLite's JSONB directly. They encode dates, data and
numbers as `JSONEncoder` and `JSONDecoder` do with their default strategies, and run about twice as fast.

```swift
let blob: Data = try JSONBEncoder().encode(note)
let copy: Note = try JSONBDecoder().decode(Note.self, from: blob)
```

## Tests

`swift test` runs the unit suites and the sync scenarios. [Tests/README.md](Tests/README.md) describes every suite,
the benchmarks, and how to compare a branch's speed with `main`.
