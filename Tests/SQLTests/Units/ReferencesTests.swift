import Foundation
@testable import SQL
import Testing
import Versioning

@Suite struct ReferencesTests {
    // A shelf's books cascade, answered by each book's one shelf. A book's authors are many-to-many, answered by each
    // author's books.
    struct Shelf: Codable, Hashable, Identifiable {
        var id: String
        var name: String = ""
        @References(deleteRule: .cascade) var books: [Book]
        init(id: String, name: String = "") {
            self.id = id
            self.name = name
        }
    }

    struct Book: Codable, Hashable, Identifiable {
        var id: String
        var title: String = ""
        @Reference(from: \Shelf.books) var shelf: Shelf?
        @Reference(deleteRule: .deleteOrphans) var cover: Cover?
        @References var authors: [Author]
        @References(deleteRule: .deleteOrphans) var tags: [Tag]
        init(id: String) { self.id = id }
    }

    struct Cover: Codable, Hashable, Identifiable {
        var id: String
    }

    struct Tag: Codable, Hashable, Identifiable {
        var id: String
        var name: String = ""
        @References(from: \Book.tags) var books: [Book]
        init(id: String, name: String = "") {
            self.id = id
            self.name = name
        }
    }

    struct Author: Codable, Hashable, Identifiable {
        var id: Int
        @References(from: \Book.authors) var books: [Book]
        init(id: Int) { self.id = id }
    }
    func context() throws -> Database.Context { Database.Context(try Database()) }

    @Test func aModelHoldsNoValuesButKnowsItsProperty() {
        let shelf = Shelf(id: "s1")
        #expect(shelf.books.isEmpty)
        #expect(shelf.$books.wrappedValue.isEmpty)
        #expect(shelf.$books.deleteRule == .cascade)
        #expect(shelf.$books.inverse == nil)
        #expect(Author(id: 1).$books.inverse == "authors")
        #expect(Author(id: 1).$books.deleteRule == .nullify)
    }

    @Test func theJSONLeavesItOut() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(String(decoding: try encoder.encode(Shelf(id: "s1")), as: UTF8.self) == #"{"id":"s1","name":""}"#)
        let decoded: Shelf = try JSONDecoder().decode(Shelf.self, from: Data(#"{"id":"s1","name":""}"#.utf8))
        #expect(decoded.$books.deleteRule == .cascade, "The rule is the type's, so decoding keeps it.")
        #expect(decoded == Shelf(id: "s1"))
    }

    @Test func theSchemaDescribesItBeforeAnyValueExists() throws {
        let shelf: String = try JSONSchema(for: Shelf.self).description
        #expect(shelf.contains(#""x-delete-rule":"cascade","x-reference":"Shelf.books: References<Book>""#), "\(shelf)")
        let author: String = try JSONSchema(for: Author.self).description
        #expect(author.contains(#""x-reference":"Author.books: References<Book>","x-source":"authors""#), "\(author)")

    }

    @Test func insertAndRemoveGoThroughAContext() throws {
        let context = try context()
        let shelf = Shelf(id: "s1")
        #expect(try shelf.$books.insert(Book(id: "b1"), using: context))
        #expect(try shelf.$books.insert(Book(id: "b2"), using: context))
        #expect(try !shelf.$books.insert(Book(id: "b1"), using: context), "A book already here keeps its place.")
        #expect(try context.fetch(shelf.books).map(\.id) == ["b1", "b2"])
        #expect(try context.fetch(Shelf.self, id: "s1") != nil, "The shelf is inserted with its first book.")
        let fetched: Book = try #require(try context.fetch(Book.self, id: "b2"))
        #expect(try context.fetch(fetched.shelf)?.id == "s1", "The other side reads it.")
        #expect(fetched.shelf == nil, "A model holds no value.")

        #expect(try shelf.$books.remove(Book(id: "b1"), using: context))
        #expect(try !shelf.$books.remove(Book(id: "b1"), using: context))
        #expect(try context.fetch(shelf.books).map(\.id) == ["b2"])
        #expect(try context.fetch(Book.self, id: "b1") != nil, "Both values stay.")
    }

    @Test func aFetchedValueCarriesItsAddressAlone() throws {
        let context = try context()
        try Shelf(id: "s1").$books.insert(Book(id: "b1"), using: context)
        try context.save()
        let fetched: Shelf = try #require(try Database.Context(context.container).fetch(Shelf.self, id: "s1"))
        #expect(fetched.books.isEmpty && fetched.$books.wrappedValue.isEmpty, "A model never holds the values.")
        let again: Shelf = try #require(try Database.Context(context.container).fetch(Shelf.self, id: "s1"))
        #expect(fetched.$books == again.$books, "Equal by address: the same shelf's books in the same zone.")
        #expect(fetched.$books.deleteRule == .cascade)
        #expect(try context.fetch(fetched.books).map(\.id) == ["b1"], "The context reads them.")
        let inContext: Shelf = try #require(try context.fetch(Shelf.self, id: "s1"))
        #expect(inContext.$books == fetched.$books, "A context's fetch carries the same address.")
    }

    @Test func aKeyPathToThePropertyReadsItFromTheValue() throws {
        let context = try context()
        let shelf = Shelf(id: "s1"), book = Book(id: "b1")
        try shelf.$books.insert(book, using: context)
        #expect(try context.fetch(shelf.books).map(\.id) == ["b1"], "As fetch(shelf.books) reads it.")
        #expect(try context.fetch(book.shelf)?.id == "s1")
        #expect(try context.fetch(book.authors).isEmpty)
        try context.save()
        let saved: Shelf = try #require(try Database.Context(context.container).fetch(Shelf.self, id: "s1"))
        #expect(try Database.Context(context.container).fetch(saved.books).map(\.id) == ["b1"])
        #expect(try Database.Context(context.container).fetch(book.shelf)?.id == "s1", "A value made in code is in the default zone.")
    }

    @Test func manyToManyReadsFromEitherSide() throws {
        let context = try context()
        try Book(id: "b1").$authors.insert(Author(id: 1), using: context)
        try Author(id: 2).$books.insert(Book(id: "b1"), using: context)
        let book: Book = try #require(try context.fetch(Book.self, id: "b1"))
        #expect(try context.fetch(book.authors).map(\.id) == [1, 2])
        let author: Author = try #require(try context.fetch(Author.self, id: 1))
        #expect(try context.fetch(author.books).map(\.id) == ["b1"])
    }

    @Test func deletingTheHolderCascades() throws {
        let context = try context()
        try Shelf(id: "s1").$books.insert(Book(id: "b1"), using: context)
        try context.save()
        context.delete(Shelf.self, id: "s1")
        try context.save()
        #expect(try Database.Context(context.container).fetch(Book.self, id: "b1") == nil)
    }

    @Test func aHoldersRelationshipsReadByIDAlone() throws {
        let context = try context()
        try Book(id: "b1").$authors.insert(Author(id: 1), using: context)
        try Book(id: "b2").$authors.insert(Author(id: 1), using: context)
        #expect(try context.fetch(\Author.books, of: 1).map(\.id) == ["b1", "b2"], "Drafts included.")
        #expect(try context.fetch(\Book.authors, of: "b1").map(\.id) == [1])
        try context.save()
        #expect(try Database.Context(context.container).fetch(\Author.books, of: 1).map(\.id) == ["b1", "b2"])
        #expect(try Database.Context(context.container).fetch(\Author.books, of: 9).isEmpty)
    }

    @Test func aPredicateReadsTheReferences() throws {
        let context = try context()
        try Book(id: "b1").$authors.insert(Author(id: 1), using: context)
        try Book(id: "b2").$authors.insert(Author(id: 2), using: context)
        try Book(id: "b2").$authors.insert(Author(id: 3), using: context)
        context.insert(Book(id: "b3"))
        try context.save()
        let database: Database.Context = Database.Context(context.container)
        let one: Int = 1, author = Author(id: 1)
        #expect(try database.fetch(Book.self, where: #Predicate { $0.authors.contains { $0.id == one } }).map(\.id) == ["b1"])
        #expect(try database.fetch(Book.self, where: #Predicate { $0.authors.contains(author) }).map(\.id) == ["b1"])
        #expect(try database.fetch(Book.self, where: #Predicate { $0.authors.isEmpty }).map(\.id) == ["b3"])
        #expect(try database.fetch(Book.self, where: #Predicate { $0.authors.count > 1 }).map(\.id) == ["b2"])
        #expect(try database.fetch(Book.self, where: #Predicate { $0.authors.count == 1 }).map(\.id) == ["b1"])
        #expect(try database.fetch(Author.self, where: #Predicate { $0.books.contains { $0.id == "b2" } }).map(\.id) == [2, 3], "From the answering side.")
        #expect(try context.fetch(Book.self, where: #Predicate { !$0.authors.contains { $0.id == one } }).map(\.id).sorted() == ["b2", "b3"])
    }

    @Test func aPredicateReadsDraftedReferences() throws {
        let context = try context()
        try Book(id: "b1").$authors.insert(Author(id: 1), using: context)
        try context.save()
        // Unsaved: b2 gains author 1, b1 loses it, and b3 is new with none.
        try Book(id: "b2").$authors.insert(Author(id: 1), using: context)
        try Book(id: "b1").$authors.remove(Author(id: 1), using: context)
        context.insert(Book(id: "b3"))
        let one: Int = 1
        #expect(try context.fetch(Book.self, where: #Predicate { $0.authors.contains { $0.id == one } }).map(\.id) == ["b2"])
        #expect(try context.fetch(Book.self, where: #Predicate { $0.authors.isEmpty }).map(\.id).sorted() == ["b1", "b3"])
        #expect(try context.fetchCount(Book.self, where: #Predicate { $0.authors.contains { $0.id == one } }) == 1)
        #expect(try context.fetch(Author.self, where: #Predicate { $0.books.contains { $0.id == "b2" } }).map(\.id) == [1], "From the answering side.")
        #expect(try Database.Context(context.container).fetch(Book.self, where: #Predicate { $0.authors.contains { $0.id == one } }).map(\.id) == ["b1"], "Nothing saved.")
    }

    /// Books b1 tagged Rock, b2 tagged Jazz, b3 tagged both, and b4 untagged, saved.
    func taggedBooks() throws -> Database.Context {
        let context = try context()
        let rock = Tag(id: "rock", name: "Rock"), jazz = Tag(id: "jazz", name: "Jazz")
        for (id, tags) in [("b1", [rock]), ("b2", [jazz]), ("b3", [rock, jazz])] {
            let book = Book(id: id)
            context.insert(book)
            for tag in tags { try book.$tags.insert(tag, using: context) }
        }
        context.insert(Book(id: "b4"))
        try context.save()
        return context
    }

    @Test func aPredicateTestsTheRelatedValues() throws {
        let context = try taggedBooks()
        let database: Database.Context = Database.Context(context.container)
        #expect(try database.fetch(Book.self, where: #Predicate { $0.tags.contains { $0.name == "Rock" } }).map(\.id) == ["b1", "b3"])
        #expect(try database.fetch(Book.self, where: #Predicate { $0.tags.allSatisfy { $0.name == "Rock" } }).map(\.id) == ["b1", "b4"],
                "Every one of none holds, as in Swift.")
        #expect(try database.fetch(Book.self, where: #Predicate { !$0.tags.contains { $0.name.starts(with: "J") } }).map(\.id) == ["b1", "b4"])
        #expect(try database.fetchCount(Book.self, where: #Predicate { $0.tags.contains { $0.name == "Jazz" || $0.name == "Rock" } }) == 3)
        #expect(try database.fetch(Tag.self, where: #Predicate { $0.books.contains { $0.id == "b2" } }).map(\.id) == ["jazz"], "From the answering side.")
        #expect(try database.fetch(Book.self, where: #Predicate { $0.tags.contains { $0.name == "Rock" } && $0.tags.contains { $0.name == "Jazz" } }).map(\.id) == ["b3"])
    }

    @Test func aPredicateFindsARelatedValueByItsID() throws {
        let context = try taggedBooks()
        // Renamed in code only: still the same tag to the database.
        let rock = Tag(id: "rock", name: "Renamed")
        #expect(try Database.Context(context.container).fetch(Book.self, where: #Predicate { $0.tags.contains(rock) }).map(\.id) == ["b1", "b3"])
        #expect(try Database.Context(context.container).fetch(Book.self, where: #Predicate { !$0.tags.contains(rock) }).map(\.id) == ["b2", "b4"])
    }

    @Test func aPredicateComparesASingleValue() throws {
        let database: Database.Context = try context()
        do {
            let batch: Database.Context = database
            try batch.insert(Shelf(id: "s1", name: "Jazz"), into: Book(id: "b1").shelf)
            try batch.insert(Shelf(id: "s2", name: "Rock"), into: Book(id: "b2").shelf)
            batch.insert(Book(id: "b3"))
        }
        let jazz = Shelf(id: "s1")
        let predicates: [(Predicate<Book>, [String])] = [
            (#Predicate { $0.shelf == nil }, ["b3"]),
            (#Predicate { $0.shelf != nil }, ["b1", "b2"]),
            (#Predicate { $0.shelf == jazz }, ["b1"]),
            (#Predicate { $0.shelf != jazz }, ["b2", "b3"]),
            (#Predicate { $0.shelf?.id == "s2" }, ["b2"]),
            (#Predicate { $0.shelf?.name == "Jazz" }, ["b1"]),
            (#Predicate { $0.shelf?.name != "Jazz" }, ["b2", "b3"]),
            (#Predicate { $0.shelf?.name == nil }, ["b3"]),
            (#Predicate { $0.shelf?.name == "Rock" || $0.shelf == nil }, ["b2", "b3"]),
        ]
        for (predicate, expected) in predicates {
            #expect(try database.fetch(Book.self, where: predicate).map(\.id) == expected, "\(predicate.expression)")
            #expect(try database.fetchCount(Book.self, where: predicate) == expected.count, "\(predicate.expression)")
        }
        database.insert(Shelf(id: "s1", name: "Blues"))
        #expect(try database.fetch(Book.self, where: #Predicate { $0.shelf?.name == "Blues" }).map(\.id) == ["b1"], "Reads the shelf as saved.")
    }

    @Test func aPredicateTestsDraftedRelatedValues() throws {
        let context = try taggedBooks()
        context.insert(Tag(id: "jazz", name: "Rock"))
        try Book(id: "b4").$tags.insert(Tag(id: "punk", name: "Rock"), using: context)
        #expect(try context.fetch(Book.self, where: #Predicate { $0.tags.contains { $0.name == "Rock" } }).map(\.id) == ["b1", "b2", "b3", "b4"])
        #expect(try Database.Context(context.container).fetch(Book.self, where: #Predicate { $0.tags.contains { $0.name == "Rock" } }).map(\.id) == ["b1", "b3"], "Nothing saved.")
    }

    @Test func aRelatedValuesRelationshipCannotBeTested() throws {
        let context = try taggedBooks()
        #expect(throws: DatabaseError.self) {
            try Database.Context(context.container).fetch(Book.self, where: #Predicate { $0.tags.contains { $0.books.isEmpty } })
        }
    }

    @Test func aContextWritesThroughTheProperty() throws {
        let context = try context()
        let shelf = Shelf(id: "s1"), book = Book(id: "b1")
        try context.insert(Book(id: "b1"), into: shelf.books)
        try context.insert(Book(id: "b2"), into: shelf.books)
        try context.remove(Book(id: "b2"), from: shelf.books)
        #expect(try context.fetch(shelf.books).map(\.id) == ["b1"])

        try context.insert(Shelf(id: "s2"), into: book.shelf)
        #expect(try context.fetch(book.shelf)?.id == "s2", "Pointing elsewhere replaces what it held.")
        try context.remove(Shelf(id: "s2"), from: book.shelf)
        #expect(try context.fetch(book.shelf) == nil)
    }

    @Test func aReadOfNoPropertyThrows() throws {
        let context = try context()
        let shelf = Shelf(id: "s1"), book = Book(id: "b1")
        let books: [Book] = shelf.books
        #expect(throws: DatabaseError.self, "A copy is a plain array.") { try context.fetch(books) }
        #expect(throws: DatabaseError.self) { try context.insert(Book(id: "b2"), into: books) }
        #expect(throws: DatabaseError.self, "Past the property.") { try context.fetch(shelf.books.first) }
        #expect(throws: DatabaseError.self, "Two holders, as each property reads.") {
            try context.fetch(book.tags.isEmpty ? shelf.books : book.shelf.map { _ in [] } ?? [])
        }
        try context.insert(Shelf(id: "s1"), into: book.shelf)
        #expect(try context.fetch(try context.fetch(book.shelf)!.books).map(\.id) == ["b1"], "A holder fetched inside, which throws there.")
    }

    @Test func fetchCountCountsWithoutDecodingAsFetchReads() throws {
        let context = try context()
        let book = Book(id: "b1")
        for id in ["t1", "t2", "t3"] { try context.insert(Tag(id: id), into: book.tags) }
        try context.save()
        #expect(try context.fetchCount(book.tags) == 3)

        try context.insert(Tag(id: "t4"), into: book.tags)
        #expect(try context.fetchCount(book.tags) == 4, "A drafted reference counts.")
        context.delete(Tag.self, id: "t1")
        let fetched: Int = try context.fetch(book.tags).count
        #expect(try context.fetchCount(book.tags) == fetched && fetched == 3, "A deleted value is left out, as fetch leaves it out.")
        #expect(throws: DatabaseError.self) { try context.fetchCount([Tag]()) }
    }

    @Test func removingFromADeleteOrphansPropertyDeletesWhatNothingHoldsAtSave() throws {
        let context = try context()
        let (one, two) = (Book(id: "b1"), Book(id: "b2"))
        try one.$tags.insert(Tag(id: "lone"), using: context)
        try one.$tags.insert(Tag(id: "shared"), using: context)
        try two.$tags.insert(Tag(id: "shared"), using: context)
        try context.save()

        try one.$tags.remove(Tag(id: "lone"), using: context)
        try one.$tags.remove(Tag(id: "shared"), using: context)
        #expect(try context.fetch(Tag.self, id: "lone") != nil, "Checked at save, not at the remove.")
        try context.save()
        #expect(try context.fetch(Tag.self, id: "lone") == nil, "Nothing holds it.")
        #expect(try context.fetch(Tag.self, id: "shared") != nil, "Another book holds it.")
    }

    @Test func aValueMovedWithinOneSaveStays() throws {
        let context = try context()
        let (one, two) = (Book(id: "b1"), Book(id: "b2"))
        try one.$tags.insert(Tag(id: "t"), using: context)
        context.insert(two)
        try context.save()

        try one.$tags.remove(Tag(id: "t"), using: context)
        try two.$tags.insert(Tag(id: "t"), using: context)
        try context.save()
        #expect(try context.fetch(Tag.self, id: "t") != nil)
        #expect(try context.fetch(\Book.tags, of: "b2").map(\.id) == ["t"])
    }

    @Test func removingFromOtherRulesKeepsBothValues() throws {
        let context = try context()
        let book = Book(id: "b1")
        try book.$authors.insert(Author(id: 1), using: context)
        try Shelf(id: "s1").$books.insert(book, using: context)
        try context.save()
        try book.$authors.remove(Author(id: 1), using: context)
        try Shelf(id: "s1").$books.remove(book, using: context)
        try context.save()
        #expect(try context.fetch(Author.self, id: 1) != nil, ".nullify")
        #expect(try context.fetch(Book.self, id: "b1") != nil, ".cascade is for deleting the holder only.")
    }

    @Test func aSingleValueIsSetAndRemovedThroughAContext() throws {
        let context = try context()
        let book = Book(id: "b1")
        #expect(try book.$shelf.insert(Shelf(id: "s1"), using: context))
        #expect(try !book.$shelf.insert(Shelf(id: "s1"), using: context), "Held already.")
        #expect(try context.fetch(book.shelf)?.id == "s1")
        #expect(try context.fetch(Shelf(id: "s1").books).map(\.id) == ["b1"], "The other side reads it.")

        #expect(try book.$shelf.insert(Shelf(id: "s2"), using: context))
        #expect(try context.fetch(book.shelf)?.id == "s2", "Setting another replaces it.")
        #expect(try context.fetch(Shelf(id: "s1").books).isEmpty)

        #expect(try !book.$shelf.remove(Shelf(id: "s1"), using: context), "Not the shelf it holds.")
        #expect(try context.fetch(book.shelf)?.id == "s2")
        #expect(try book.$shelf.remove(Shelf(id: "s2"), using: context))
        #expect(try !book.$shelf.remove(using: context))
        try book.$shelf.insert(Shelf(id: "s2"), using: context)
        #expect(try book.$shelf.remove(using: context))
        #expect(try context.fetch(book.shelf) == nil)
        #expect(try context.fetch(Shelf.self, id: "s2") != nil, ".nullify keeps it.")
    }

    @Test func pointingADeleteOrphansValueElsewhereLetsGoOfTheOldOne() throws {
        let context = try context()
        let book = Book(id: "b1")
        try book.$cover.insert(Cover(id: "c1"), using: context)
        try context.save()
        try book.$cover.insert(Cover(id: "c2"), using: context)
        try context.save()
        #expect(try context.fetch(Cover.self, id: "c1") == nil, "Nothing holds it.")
        #expect(try context.fetch(\Book.cover, of: "b1")?.id == "c2")
        try book.$cover.remove(using: context)
        try context.save()
        #expect(try context.fetch(Cover.self, id: "c2") == nil)
    }
}

/// Edge cases: every kind of id through the SQL functions, references whose other end is missing, deleted or of a type
/// this device never registered, drafts undone before a save, cascades around a cycle, a property this app version
/// lacks, and misuse.
extension ReferencesTests {
    struct UUIDNode: Codable, Hashable, Identifiable {
        var id: UUID
        var name: String
        @References var next: [UUIDNode]
        init(_ id: UUID, _ name: String) { self.id = id; self.name = name }
    }

    struct IntNode: Codable, Hashable, Identifiable {
        var id: Int
        var name: String
        @References var next: [IntNode]
        init(_ id: Int, _ name: String) { self.id = id; self.name = name }
    }

    struct UnsignedNode: Codable, Hashable, Identifiable {
        var id: UInt64
        var name: String
        @References var next: [UnsignedNode]
        init(_ id: UInt64, _ name: String) { self.id = id; self.name = name }
    }

    struct DoubleNode: Codable, Hashable, Identifiable {
        var id: Double
        var name: String
        @References var next: [DoubleNode]
        init(_ id: Double, _ name: String) { self.id = id; self.name = name }
    }

    struct TextNode: Codable, Hashable, Identifiable {
        var id: String
        var name: String
        @References var next: [TextNode]
        init(_ id: String, _ name: String) { self.id = id; self.name = name }
    }

    /// Declared out of sorted order, as a composite key is stored with its keys sorted.
    struct Pair: Codable, Hashable { var b: String; var a: Int }

    struct PairNode: Codable, Hashable, Identifiable {
        var id: Pair
        var name: String
        @References var next: [PairNode]
        init(_ id: Pair, _ name: String) { self.id = id; self.name = name }
    }

    /// `from` holds `to` through `next`: the fetch, the count, and predicates on the holder find each other by the
    /// text a reference keeps for each id, `reference_id`, and by the key it turns back into, `reference_key`, in
    /// drafts, in the database, and in both.
    func findsItsReferences<N: Codable & Hashable & Identifiable & SendableMetatype>(
        _ from: N, _ to: N, next: (N) -> [N], holdsTo: Predicate<N>, holdsNone: Predicate<N>
    ) throws where N.ID: Codable {
        let context: Database.Context = try context()
        #expect(try context.insert(to, into: next(from)))
        for reader: Database.Context in [context, Database.Context(context.container)] {
            if reader !== context { try context.save() }
            #expect(try reader.fetch(next(from)) == [to], "\(N.self)")
            #expect(try reader.fetchCount(next(from)) == 1, "\(N.self)")
            #expect(try reader.fetch(N.self, where: holdsTo) == [from], "\(N.self)")
            #expect(try reader.fetch(N.self, where: holdsNone) == [to], "\(N.self)")
        }
        #expect(try context.remove(to, from: next(from)))
        #expect(try context.fetch(N.self, where: holdsTo).isEmpty, "A drafted removal over a saved reference: \(N.self)")
    }

    @Test func everyKindOfIDFindsItsReferences() throws {
        try findsItsReferences(UUIDNode(UUID(), "a"), UUIDNode(UUID(), "b"), next: { $0.next },
                               holdsTo: #Predicate { $0.next.contains { $0.name == "b" } }, holdsNone: #Predicate { $0.next.isEmpty })
        try findsItsReferences(IntNode(-7, "a"), IntNode(Int.max, "b"), next: { $0.next },
                               holdsTo: #Predicate { $0.next.contains { $0.name == "b" } }, holdsNone: #Predicate { $0.next.isEmpty })
        try findsItsReferences(UnsignedNode(UInt64(Int64.max) + 1, "a"), UnsignedNode(.max, "b"), next: { $0.next },
                               holdsTo: #Predicate { $0.next.contains { $0.name == "b" } }, holdsNone: #Predicate { $0.next.isEmpty })
        try findsItsReferences(DoubleNode(1.5, "a"), DoubleNode(-0.25, "b"), next: { $0.next },
                               holdsTo: #Predicate { $0.next.contains { $0.name == "b" } }, holdsNone: #Predicate { $0.next.isEmpty })
        try findsItsReferences(TextNode(#"say "hi" \ back"#, "a"), TextNode("日本 café", "b"), next: { $0.next },
                               holdsTo: #Predicate { $0.next.contains { $0.name == "b" } }, holdsNone: #Predicate { $0.next.isEmpty })
        try findsItsReferences(TextNode("42", "a"), TextNode(UUID().uuidString.lowercased(), "b"), next: { $0.next },
                               holdsTo: #Predicate { $0.next.contains { $0.name == "b" } }, holdsNone: #Predicate { $0.next.isEmpty })
        try findsItsReferences(PairNode(Pair(b: "x", a: 1), "a"), PairNode(Pair(b: "y \"z\"", a: 2), "b"), next: { $0.next },
                               holdsTo: #Predicate { $0.next.contains { $0.name == "b" } }, holdsNone: #Predicate { $0.next.isEmpty })
    }

    /// A reference whose target never arrived, or is deleted in a draft, is left out of a fetch, of `fetchCount`, and
    /// of a predicate on the target's fields alike.
    @Test func aReferenceToAMissingOrDeletedValueIsLeftOut() throws {
        let context: Database.Context = try context()
        let shelf: Shelf = Shelf(id: "s1")
        var dune: Book = Book(id: "b1")
        dune.title = "Dune"
        try context.insert(dune, into: shelf.books)
        context.insert(Relationship.Reference(source: shelf.$books.address.source, target: Book(id: "missing").$shelf.address.source))
        try context.save()
        #expect(try context.fetch(shelf.books).map(\.id) == ["b1"])
        #expect(try context.fetchCount(shelf.books) == 1, "As the fetch reads them.")
        context.delete(Book.self, id: "b1")
        #expect(try context.fetch(shelf.books).isEmpty)
        #expect(try context.fetchCount(shelf.books) == 0)
        #expect(try context.fetch(Shelf.self, where: #Predicate { $0.books.contains { $0.title == "Dune" } }).isEmpty)
        #expect(try Database.Context(context.container).fetch(Shelf.self, where: #Predicate { $0.books.contains { $0.title == "Dune" } }).map(\.id) == ["s1"],
                "Nothing saved.")
    }

    /// A reference that arrived before this device ever stored a value of its target's type: no table to read, and
    /// no error.
    @Test func aReferenceToATypeNeverRegisteredHereReadsAsNone() throws {
        let context: Database.Context = try context()
        let shelf: Shelf = Shelf(id: "s1")
        context.insert(shelf)
        context.insert(Relationship.Reference(source: shelf.$books.address.source, target: Book(id: "b1").$shelf.address.source))
        try context.save()
        let reader: Database.Context = Database.Context(context.container)
        #expect(try reader.fetch(shelf.books).isEmpty)
        #expect(try reader.fetchCount(shelf.books) == 0)
        #expect(try reader.fetch(Shelf.self, where: #Predicate { $0.books.contains { $0.title == "Dune" } }).isEmpty)
        #expect(try reader.fetch(Book.self, where: #Predicate { $0.shelf == shelf }).isEmpty)
    }

    /// A link undone in the same context before a save, or rolled back, leaves no reference to upload.
    @Test func aLinkUndoneBeforeASaveLeavesNoReference() throws {
        let context: Database.Context = try context()
        let shelf: Shelf = Shelf(id: "s1")
        context.insert(shelf)
        try context.save()
        try context.insert(Book(id: "b1"), into: shelf.books)
        try context.remove(Book(id: "b1"), from: shelf.books)
        try context.save()
        #expect(try context.fetch(Relationship.Reference.self).isEmpty)
        #expect(try context.fetch(shelf.books).isEmpty)

        try context.insert(Book(id: "b2"), into: shelf.books)
        context.rollback()
        #expect(try context.fetch(shelf.books).isEmpty)
        #expect(try context.fetch(Book.self).map(\.id) == ["b1"], "b1 was saved with the link undone.")
        try context.save()
        #expect(try Database.Context(context.container).fetch(Relationship.Reference.self).isEmpty)
    }

    struct Node: Codable, Hashable, Identifiable {
        var id: String
        @References(deleteRule: .cascade) var children: [Node]
        @Reference(from: \Node.children) var parent: Node?
        init(id: String) { self.id = id }
    }

    /// a → b → c → a, with d hanging from b: deleting a cascades around the cycle once and stops.
    @Test func aCascadeAroundACycleVisitsEachValueOnce() throws {
        let context: Database.Context = try context()
        let (a, b, c, d) = (Node(id: "a"), Node(id: "b"), Node(id: "c"), Node(id: "d"))
        try context.insert(b, into: a.children)
        try context.insert(c, into: b.children)
        try context.insert(a, into: c.children)
        try context.insert(d, into: b.children)
        context.insert(Node(id: "e"))
        try context.save()
        context.delete(Node.self, id: "a")
        try context.save()
        #expect(try context.fetch(Node.self).map(\.id) == ["e"])
        #expect(try context.fetch(Relationship.Reference.self).isEmpty)
    }

    /// A reference made through a property this app version doesn't have, such as one an older version named
    /// differently, is never read through another property, and stays for the version that has it.
    @Test func aPropertyThisVersionLacksIsLeftAlone() throws {
        let context: Database.Context = try context()
        let shelf: Shelf = Shelf(id: "s1")
        context.insert(shelf)
        context.insert(Book(id: "b1"))
        let source: Relationship.Reference.Path = shelf.$books.address.source
        let renamed: Relationship.Reference.Path = Relationship.Reference.Path(type: source.type, path: "oldBooks", id: .string("s1"))
        context.insert(Relationship.Reference(source: renamed, target: Book(id: "b1").$shelf.address.source))
        try context.save()
        #expect(try context.fetch(shelf.books).isEmpty)
        #expect(try context.fetch(Book(id: "b1").shelf) == nil)
        #expect(try context.fetch(Shelf.self, where: #Predicate { $0.books.isEmpty }).map(\.id) == ["s1"])
        #expect(try context.fetch(Relationship.Reference.self).count == 1)
    }

    /// Every misuse throws `DatabaseError` with code 20, `SQLITE_MISMATCH`, and never traps: a copy of the property,
    /// two properties at once, and a value read past the property.
    @Test func misuseThrowsCode20() throws {
        let context: Database.Context = try context()
        let shelf: Shelf = Shelf(id: "s1")
        let copy: [Book] = shelf.books
        func code(_ body: () throws -> Void) -> Int32 {
            do { try body(); return 0 } catch let error as DatabaseError { return error.code } catch { return -1 }
        }
        let codes: [Int32] = [
            code { _ = try context.fetch(copy) },
            code { _ = try context.fetchCount(copy) },
            code { _ = try context.insert(Book(id: "b"), into: copy) },
            code { _ = try context.remove(Book(id: "b"), from: copy) },
            code { _ = try context.fetch(shelf.books + Shelf(id: "s2").books) },
            code { _ = try context.fetch(shelf.books.first) },
        ]
        #expect(codes == [20, 20, 20, 20, 20, 20])
    }
}
