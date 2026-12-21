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
