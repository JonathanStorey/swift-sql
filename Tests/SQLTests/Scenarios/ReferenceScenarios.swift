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

        @Test func friendsSyncFromEitherDirectionAndSurviveRelaunch() async throws {
            try await Scenarios.play {
                try await Scenarios.onFile { (url: URL) async throws -> Void in
                    let server: TestServer = TestServer()
                    let phone: TestDevice = try TestDevice(server, at: url)
                    let mac: TestDevice = try TestDevice(server)
                    let ada: Person = Person("Ada")
                    let grace: Person = Person("Grace")
                    try phone.database.mainContext.insert(grace, into: ada.friends)
                    try phone.database.mainContext.save()
                    try await phone.sync()
                    try await mac.sync()
                    let context: Database.Context = mac.database.mainContext
                    #expect(try context.fetch(grace.friends) == [ada])
                    #expect(try !context.insert(ada, into: grace.friends))
                    #expect(try context.fetch(Person.self, where: #Predicate { $0.friends.contains { $0.name == "Grace" } }) == [ada])
                    try phone.relaunch()
                    #expect(try phone.database.mainContext.fetch(\Person.friends, of: ada.id) == [grace])
                    try context.remove(ada, from: grace.friends)
                    try context.save()
                    try await mac.sync()
                    try await phone.sync()
                    #expect(try phone.database.mainContext.fetchCount(Person.self, where: #Predicate { $0.friends.isEmpty }) == 2)
                }
            }
        }

        @Test func anIDCanMatchBeforeItsTargetArrives() async throws {
            try await Scenarios.play {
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
    @Test func twoContextsCannotGiveOneBookTwoShelves() async throws {
        try await Scenarios.play {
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
    @Test func aCascadeOnOneDeviceDeletesTheBooksOnTheOther() async throws {
        try await Scenarios.play {
            let server: TestServer = TestServer()
            let phone: TestDevice = try TestDevice(server)
            let mac: TestDevice = try TestDevice(server)
            let shelf: Shelf = Shelf(id: "history")
            try phone.database.mainContext.insert(Book(id: "b1"), into: shelf.books)
            try phone.database.mainContext.insert(Book(id: "b2"), into: shelf.books)
            try phone.save()
            try await phone.sync()
            try await mac.sync()
            #expect(try mac.database.mainContext.fetch(shelf.books).map(\.id) == ["b1", "b2"])
            #expect(try mac.database.mainContext.fetch(Book(id: "b1").shelf)?.id == "history")
            phone.database.mainContext.delete(Shelf.self, id: "history")
            try phone.save()
            try await phone.sync()
            try await mac.sync()
            let context: Database.Context = mac.database.mainContext
            #expect(try context.fetch(Shelf.self).isEmpty)
            #expect(try context.fetch(Book.self).isEmpty)
            #expect(try context.fetch(Relationship.Reference.self).isEmpty)
            #expect(try context.fetchCount(shelf.books) == 0)
        }
    }

    /// Both devices putting the same book on the same shelf offline make the same reference, by its id, so the shelf
    /// holds the book once.
    @Test func theSameReferenceMadeOnTwoDevicesIsOneReference() async throws {
        try await Scenarios.play {
            let server: TestServer = TestServer()
            let phone: TestDevice = try TestDevice(server)
            let mac: TestDevice = try TestDevice(server)
            let shelf: Shelf = Shelf(id: "history")
            for device: TestDevice in [phone, mac] {
                try device.database.mainContext.insert(Book(id: "b1"), into: shelf.books)
                try device.save()
            }
            try await phone.sync()
            try await mac.sync()
            try await phone.sync()
            for device: TestDevice in [phone, mac] {
                #expect(try device.database.mainContext.fetch(shelf.books).map(\.id) == ["b1"])
                #expect(try device.database.mainContext.fetch(Relationship.Reference.self).count == 1)
            }
        }
    }

    /// A tag let go of under `.deleteOrphans` stays while a book on another device holds it, once that device's
    /// reference has arrived, and goes when the last book lets go of it.
    @Test func anOrphanIsDeletedOnlyOnceNoDeviceHoldsIt() async throws {
        try await Scenarios.play {
            let server: TestServer = TestServer()
            let phone: TestDevice = try TestDevice(server)
            let mac: TestDevice = try TestDevice(server)
            let tag: Tag = Tag(id: "rock")
            try phone.database.mainContext.insert(tag, into: Book(id: "b1").tags)
            try phone.save()
            try await phone.sync()
            try await mac.sync()
            try mac.database.mainContext.insert(tag, into: Book(id: "b2").tags)
            try mac.save()
            try await mac.sync()
            try await phone.sync()
            try phone.database.mainContext.remove(tag, from: Book(id: "b1").tags)
            try phone.save()
            #expect(try phone.database.mainContext.fetch(Tag.self, id: "rock") != nil, "b2 still holds it.")
            try await phone.sync()
            try await mac.sync()
            #expect(try mac.database.mainContext.fetch(Book(id: "b2").tags).map(\.id) == ["rock"])
            try mac.database.mainContext.remove(tag, from: Book(id: "b2").tags)
            try mac.save()
            #expect(try mac.database.mainContext.fetch(Tag.self, id: "rock") == nil)
            try await mac.sync()
            try await phone.sync()
            #expect(try phone.database.mainContext.fetch(Tag.self, id: "rock") == nil)
            #expect(try phone.database.mainContext.fetch(Book(id: "b1").tags).isEmpty)
        }
    }

    /// A predicate over a relationship reads the shelf's references through the index on their holder's end: the
    /// same answer from drafts, the database, and both, before and after a save.
    @Test func aRelationshipPredicateSeesDraftsOverTheDatabase() async throws {
        try await Scenarios.play {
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

extension Scenarios.Relationships {
    /// Each device gives the same book a different shelf offline. Two references arrive, one per shelf, and every
    /// device reads the same one shelf for the book, the newer reference's, and the book on that shelf alone.
    @Test func twoDevicesGivingOneBookDifferentShelvesAgreeOnOne() async throws {
        try await Scenarios.play {
            let server: TestServer = TestServer()
            let phone: TestDevice = try TestDevice(server)
            let mac: TestDevice = try TestDevice(server)
            let book: Book = Book(id: "b1")
            phone.database.mainContext.insert(book)
            try phone.save()
            try await phone.sync()
            try await mac.sync()
            try phone.database.mainContext.insert(Shelf(id: "phone"), into: book.shelf)
            try phone.save()
            try mac.database.mainContext.insert(Shelf(id: "mac"), into: book.shelf)
            try mac.save()
            try await phone.sync()
            try await mac.sync()
            try await phone.sync()
            let shelves: [String?] = try [phone, mac].map { (device: TestDevice) -> String? in
                try device.database.mainContext.fetch(book.shelf)?.id
            }
            #expect(shelves == ["mac", "mac"], "The mac's reference is newer.")
            for device: TestDevice in [phone, mac] {
                let context: Database.Context = device.database.mainContext
                #expect(try context.fetch(Book.self, where: #Predicate { $0.shelf?.id == "mac" }).map(\.id) == ["b1"])
                #expect(try context.fetch(Book.self, where: #Predicate { $0.shelf?.id == "phone" }).isEmpty)
            }
        }
    }

    /// A book edited on one device while its shelf is deleted on the other, which cascades to it: the deletion
    /// meets the edit as any deletion does. The edit waits for the app, which restores the book, and both devices
    /// end with the edited book on no shelf.
    @Test func anEditRacingACascadeWaitsForTheAppToRestoreTheBook() async throws {
        try await Scenarios.play {
            let server: TestServer = TestServer()
            let phone: TestDevice = try TestDevice(server)
            let mac: TestDevice = try TestDevice(server)
            let shelf: Shelf = Shelf(id: "history")
            try phone.database.mainContext.insert(Book(id: "b1"), into: shelf.books)
            try phone.save()
            try await phone.sync()
            try await mac.sync()
            phone.database.mainContext.delete(Shelf.self, id: "history")
            try phone.save()
            #expect(try phone.database.mainContext.fetch(Book.self, id: "b1") == nil, "Cascaded.")
            try await phone.sync()
            var edited: Book = try #require(try mac.database.mainContext.fetch(Book.self, id: "b1"))
            edited.title = "Edited on the mac"
            mac.database.mainContext.insert(edited)
            try mac.save()
            try await mac.sync()
            let context: Database.Context = mac.database.mainContext
            #expect(try context.failure(of: Book.self, id: "b1") == .deletedOnServer)
            #expect(try context.fetch(shelf.books).isEmpty, "The shelf and its reference are gone.")

            context.insert(try #require(try context.fetch(Book.self, id: "b1")))
            try mac.save()
            try await mac.sync()
            try await phone.sync()
            for device: TestDevice in [phone, mac] {
                let context: Database.Context = device.database.mainContext
                #expect(try context.fetch(Book.self).map(\.title) == ["Edited on the mac"])
                #expect(try context.fetch(Book(id: "b1").shelf) == nil)
                #expect(try context.fetch(Shelf.self).isEmpty)
            }
        }
    }

    /// The mac links a book the phone deleted while the mac was offline. The reference syncs, as a row of its own,
    /// and every device reads it as holding nothing.
    @Test func aLinkToABookDeletedElsewhereHoldsNothing() async throws {
        try await Scenarios.play {
            let server: TestServer = TestServer()
            let phone: TestDevice = try TestDevice(server)
            let mac: TestDevice = try TestDevice(server)
            var dune: Book = Book(id: "b1")
            dune.title = "Dune"
            phone.database.mainContext.insert(dune)
            phone.database.mainContext.insert(Shelf(id: "s1"))
            try phone.save()
            try await phone.sync()
            try await mac.sync()
            phone.database.mainContext.delete(Book.self, id: "b1")
            try phone.save()
            try await phone.sync()
            try mac.database.mainContext.insert(dune, into: Shelf(id: "s1").books)
            try mac.save()
            try await mac.sync()
            try await phone.sync()
            for device: TestDevice in [phone, mac] {
                let context: Database.Context = device.database.mainContext
                #expect(try context.fetch(Shelf(id: "s1").books).isEmpty)
                #expect(try context.fetchCount(Shelf(id: "s1").books) == 0)
                #expect(try context.fetch(Shelf.self, where: #Predicate { $0.books.contains { $0.title == "Dune" } }).isEmpty)
            }
        }
    }

    /// 100 shelves of 10 books, 1,000 references, saved, uploaded and downloaded once, on files.
    @Test func aThousandReferencesReachASecondDeviceOnFiles() async throws {
        try await Scenarios.play(iterations: 3) {
            try await Scenarios.onFile { (url: URL) async throws -> Void in
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server, at: url)
                let mac: TestDevice = try TestDevice(server, at: url.deletingLastPathComponent().appending(path: "Mac.sqlite"))
                for shelf: Int in 0..<100 {
                    for book: Int in 0..<10 {
                        try phone.database.mainContext.insert(Book(id: "b\(shelf)-\(book)"), into: Shelf(id: "s\(shelf)").books)
                    }
                }
                try phone.save()
                try await phone.sync()
                try await mac.sync()
                #expect(try phone.waiting().isEmpty)
                let context: Database.Context = mac.database.mainContext
                #expect(try context.fetchCount(Relationship.Reference.self) == 1_000)
                #expect(try context.fetch(Shelf(id: "s42").books).map(\.id) == (0..<10).map { "b42-\($0)" })
                #expect(try context.fetch(Book(id: "b99-9").shelf)?.id == "s99")
                #expect(try context.fetchCount(Book.self, where: #Predicate { $0.shelf == nil }) == 0)
            }
        }
    }

    /// Random tagging and untagging on three devices under `.deleteOrphans`, with syncs in between, then syncing
    /// until quiet: every device ends with the same books, tags, references, and tags read through each book.
    @Test(arguments: [1, 2, 3, 4, 5] as [UInt64])
    func randomTaggingOnThreeDevicesConverges(seed: UInt64) async throws {
        try await Scenarios.play {
            let server: TestServer = TestServer()
            let devices: [TestDevice] = try (0..<3).map { (_: Int) -> TestDevice in try TestDevice(server) }
            var random: SeededGenerator = SeededGenerator(state: seed)
            for _: Int in 0..<60 {
                let device: TestDevice = devices[Int.random(in: 0..<3, using: &random)]
                let context: Database.Context = device.database.mainContext
                let book: Book = Book(id: "b\(Int.random(in: 0..<3, using: &random))")
                let tag: Tag = Tag(id: "t\(Int.random(in: 0..<3, using: &random))")
                switch Int.random(in: 0..<4, using: &random) {
                case 0: try context.insert(tag, into: book.tags)
                case 1: try context.remove(tag, from: book.tags)
                case 2: try await device.sync()
                default: try await device.pull()
                }
                try device.save()
            }
            for _: Int in 0..<4 {
                for device: TestDevice in devices { try await device.sync() }
            }
            func state(of device: TestDevice) throws -> [String: [String]] {
                let context: Database.Context = device.database.mainContext
                var state: [String: [String]] = ["books": try context.fetch(Book.self).map(\.id).sorted(),
                                                 "tags": try context.fetch(Tag.self).map(\.id).sorted(),
                                                 "references": try context.fetch(Relationship.Reference.self).map(\.id.uuidString).sorted()]
                for id: String in state["books", default: []] {
                    state[id] = try context.fetch(\Book.tags, of: id).map(\.id).sorted()
                }
                return state
            }
            let states: [[String: [String]]] = try devices.map(state(of:))
            #expect(states[0] == states[1] && states[1] == states[2], "\(states)")
            #expect(try devices[0].waiting().isEmpty)
        }
    }
}
