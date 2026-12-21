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
memory removes its temporary folder when released. The schema marks each file with `x-asset` so a future sync
adapter can transfer it as a separate record field.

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

`rollback()` drops every draft a context holds.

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

The sync interface is internal while it is designed. A sync adapter receives a server's versions, deletions and
answers through a context of its own, with each record's tag, such as an ETag or CloudKit's system fields. It collects
what to upload with `fetchPending(type:limit:)`. Each upload carries an idempotency key the server keeps, so an upload
whose answer was lost is sent again and answered as the first one was, and no change is ever saved twice.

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
