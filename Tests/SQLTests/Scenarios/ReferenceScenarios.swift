import Foundation
@testable import SQL
import Testing

extension Scenarios {
    @Suite struct Relationships {
        struct Person: Codable, Hashable, Identifiable {
            let id: UUID
            var name: String
            @References(from: \Person.self) var friends: [Person]

            init(_ name: String) {
                self.id = UUID()
                self.name = name
            }
        }

        @Test func friendsSyncFromEitherDirectionAndSurviveRelaunch() throws {
            try Scenarios.play {
                try Scenarios.onFile { (url: URL) throws -> Void in
                    let server: TestServer = TestServer()
                    let phone: TestDevice = try TestDevice(server, at: url)
                    let mac: TestDevice = try TestDevice(server)
                    let ada: Person = Person("Ada")
                    let grace: Person = Person("Grace")
                    try phone.database.mainContext.insert(grace, into: ada.friends)
                    try phone.database.mainContext.save()
                    try phone.sync()
                    try mac.sync()
                    let context: Database.Context = mac.database.mainContext
                    #expect(try context.fetch(grace.friends) == [ada])
                    #expect(try !context.insert(ada, into: grace.friends))
                    #expect(try context.fetch(Person.self, where: #Predicate { $0.friends.contains { $0.name == "Grace" } }) == [ada])
                    try phone.relaunch()
                    #expect(try phone.database.mainContext.fetch(\Person.friends, of: ada.id) == [grace])
                    try context.remove(ada, from: grace.friends)
                    try context.save()
                    try mac.sync()
                    try phone.sync()
                    #expect(try phone.database.mainContext.fetchCount(Person.self, where: #Predicate { $0.friends.isEmpty }) == 2)
                }
            }
        }

        @Test func anIDCanMatchBeforeItsTargetArrives() throws {
            try Scenarios.play {
                let database: Database = try Database()
                let context: Database.Context = database.mainContext
                let ada: Person = Person("Ada")
                let grace: Person = Person("Grace")
                let id: UUID = grace.id
                context.insert(ada)
                context.insert(Relationship.Reference(source: ada.$friends.address.source, target: grace.$friends.address.source))
                try context.save()
                #expect(try context.fetch(ada.friends).isEmpty)
                #expect(try context.fetch(Person.self, where: #Predicate { $0.friends.contains { $0.id == id } }) == [ada])
                #expect(try context.fetchCount(Person.self, where: #Predicate { $0.friends.count == 1 }) == 1)
                #expect(try context.fetchCount(Person.self, where: #Predicate { $0.friends.contains { $0.name == "Grace" } }) == 0)
                context.insert(grace)
                #expect(try context.fetch(ada.friends) == [grace])
                context.rollback()
                #expect(try context.fetch(ada.friends).isEmpty)
            }
        }
    }
}

extension Scenarios.Relationships {
    @Test func twoContextsCannotGiveOneBookTwoShelves() throws {
        try Scenarios.play {
            typealias Book = ReferencesTests.Book
            typealias Shelf = ReferencesTests.Shelf
            let database: Database = try Database()
            let first: Database.Context = database.mainContext
            let second: Database.Context = Database.Context(database)
            let book: Book = Book(id: "b")
            first.insert(book)
            try first.save()
            try first.insert(Shelf(id: "one"), into: book.shelf)
            try second.insert(Shelf(id: "two"), into: book.shelf)
            try first.save()
            #expect(throws: Database.Failure.localMergeConflict) { try second.save() }
            #expect(try first.fetch(book.shelf)?.id == "one")
            #expect(try first.fetch(Shelf.self, id: "two") == nil)
            second.rollback()
            try second.insert(Shelf(id: "two"), into: book.shelf)
            try second.save()
            #expect(try first.fetch(book.shelf)?.id == "two")
            #expect(try first.fetch(Shelf(id: "one").books).isEmpty)
        }
    }
}

extension Scenarios.Relationships {
    typealias Book = ReferencesTests.Book
    typealias Shelf = ReferencesTests.Shelf
    typealias Tag = ReferencesTests.Tag

    /// Deleting a shelf deletes its books, by `.cascade`, and the other device receives every deletion: the shelf, its
    /// books, and their references, each a synced row of its own.
    @Test func aCascadeOnOneDeviceDeletesTheBooksOnTheOther() throws {
        try Scenarios.play {
            let server: TestServer = TestServer()
            let phone: TestDevice = try TestDevice(server)
            let mac: TestDevice = try TestDevice(server)
            let shelf: Shelf = Shelf(id: "history")
            try phone.database.mainContext.insert(Book(id: "b1"), into: shelf.books)
            try phone.database.mainContext.insert(Book(id: "b2"), into: shelf.books)
            try phone.save()
            try phone.sync()
            try mac.sync()
            #expect(try mac.database.mainContext.fetch(shelf.books).map(\.id) == ["b1", "b2"])
            #expect(try mac.database.mainContext.fetch(Book(id: "b1").shelf)?.id == "history")
            phone.database.mainContext.delete(Shelf.self, id: "history")
            try phone.save()
            try phone.sync()
            try mac.sync()
            let context: Database.Context = mac.database.mainContext
            #expect(try context.fetch(Shelf.self).isEmpty)
            #expect(try context.fetch(Book.self).isEmpty)
            #expect(try context.fetch(Relationship.Reference.self).isEmpty)
            #expect(try context.fetchCount(shelf.books) == 0)
        }
    }

    /// Both devices putting the same book on the same shelf offline make the same reference, by its id, so the shelf
    /// holds the book once.
    @Test func theSameReferenceMadeOnTwoDevicesIsOneReference() throws {
        try Scenarios.play {
            let server: TestServer = TestServer()
            let phone: TestDevice = try TestDevice(server)
            let mac: TestDevice = try TestDevice(server)
            let shelf: Shelf = Shelf(id: "history")
            for device: TestDevice in [phone, mac] {
                try device.database.mainContext.insert(Book(id: "b1"), into: shelf.books)
                try device.save()
            }
            try phone.sync()
            try mac.sync()
            try phone.sync()
            for device: TestDevice in [phone, mac] {
                #expect(try device.database.mainContext.fetch(shelf.books).map(\.id) == ["b1"])
                #expect(try device.database.mainContext.fetch(Relationship.Reference.self).count == 1)
            }
        }
    }

    /// A tag let go of under `.deleteOrphans` stays while a book on another device holds it, once that device's
    /// reference has arrived, and goes when the last book lets go of it.
    @Test func anOrphanIsDeletedOnlyOnceNoDeviceHoldsIt() throws {
        try Scenarios.play {
            let server: TestServer = TestServer()
            let phone: TestDevice = try TestDevice(server)
            let mac: TestDevice = try TestDevice(server)
            let tag: Tag = Tag(id: "rock")
            try phone.database.mainContext.insert(tag, into: Book(id: "b1").tags)
            try phone.save()
            try phone.sync()
            try mac.sync()
            try mac.database.mainContext.insert(tag, into: Book(id: "b2").tags)
            try mac.save()
            try mac.sync()
            try phone.sync()
            try phone.database.mainContext.remove(tag, from: Book(id: "b1").tags)
            try phone.save()
            #expect(try phone.database.mainContext.fetch(Tag.self, id: "rock") != nil, "b2 still holds it.")
            try phone.sync()
            try mac.sync()
            #expect(try mac.database.mainContext.fetch(Book(id: "b2").tags).map(\.id) == ["rock"])
            try mac.database.mainContext.remove(tag, from: Book(id: "b2").tags)
            try mac.save()
            #expect(try mac.database.mainContext.fetch(Tag.self, id: "rock") == nil)
            try mac.sync()
            try phone.sync()
            #expect(try phone.database.mainContext.fetch(Tag.self, id: "rock") == nil)
            #expect(try phone.database.mainContext.fetch(Book(id: "b1").tags).isEmpty)
        }
    }

    /// A predicate over a relationship reads the shelf's references through the index on their holder's end: the
    /// same answer from drafts, the database, and both, before and after a save.
    @Test func aRelationshipPredicateSeesDraftsOverTheDatabase() throws {
        try Scenarios.play {
            let database: Database = try Database()
            let context: Database.Context = database.mainContext
            var dune: Book = Book(id: "b1")
            dune.title = "Dune"
            try context.insert(dune, into: Shelf(id: "s1").books)
            let holdsDune: Predicate<Shelf> = #Predicate { $0.books.contains { $0.title == "Dune" } }
            #expect(try context.fetch(Shelf.self, where: holdsDune).map(\.id) == ["s1"])
            try context.save()
            #expect(try context.fetch(Shelf.self, where: holdsDune).map(\.id) == ["s1"])
            try context.remove(dune, from: Shelf(id: "s1").books)
            #expect(try context.fetch(Shelf.self, where: holdsDune).isEmpty, "The removal is a draft over a saved reference.")
            try context.insert(dune, into: Shelf(id: "s2").books)
            #expect(try context.fetch(Shelf.self, where: holdsDune).map(\.id) == ["s2"])
            try context.save()
            #expect(try context.fetch(Shelf.self, where: holdsDune).map(\.id) == ["s2"])
            #expect(try Database.Context(database).fetch(Shelf.self, where: holdsDune).map(\.id) == ["s2"])
        }
    }
}
