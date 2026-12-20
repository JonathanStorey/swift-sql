import Foundation
@testable import SQL
import Testing
import Versioning

@Suite struct DraftIsolationTests {
    enum Read: CaseIterable { case none, point, list, count, repeated }

    @Test(arguments: Read.allCases, [false, true])
    func heldEditSurvivesReads(_ read: Read, onDisk: Bool) throws {
        func exercise(_ db: Database) throws {
            let editor = Database.Context(db)
            let peer = Database.Context(db)
            var held = Note(id: "n1", title: "original", body: "old", likes: 1)
            peer.insert(held)
            try peer.save()
            held.title = "draft"
            held.likes.rawValue += 1
            editor.insert(held)
            let before = try editor.drafts.fetch(id: .string("n1"), in: "Note")
            peer.insert(Note(id: "n1", title: "original", body: "remote", likes: 2))
            try peer.save()

            let merged = Note(id: "n1", title: "draft", body: "remote", likes: 3)
            for _ in 0..<(read == .repeated ? 2 : 1) {
                if read == .point || read == .repeated {
                    #expect(try editor.fetch(Note.self, id: "n1") == held)
                }
                if read == .list || read == .repeated {
                    #expect(try editor.fetch(Note.self, limit: 1) == [held])
                }
                if read == .count || read == .repeated {
                    #expect(try editor.fetchCount(Note.self, where: #Predicate { $0.body == "remote" }) == 0)
                }
            }
            #expect(try editor.drafts.fetch(id: .string("n1"), in: "Note") == before)
            held.title = "final"
            editor.insert(held)
            var expected = merged
            expected.title = "final"
            if read == .repeated {
                #expect(try editor.fetch(Note.self) == [held])
            }
            try editor.save()
            #expect(try peer.fetch(Note.self, id: "n1") == expected)
            #expect(try editor.fetch(Note.self) == [expected])
            #expect(try peer.fetchPending().map { try $0.row.decode(Note.self) } == [expected])
        }
        if onDisk { try ReadingTests.onDisk(exercise) }
        else { try exercise(Database()) }
    }

    @Test(arguments: [false, true], [false, true])
    func peerDeletion(synced: Bool, edited: Bool) throws {
        let db = try Database()
        let editor = Database.Context(db)
        let peer = Database.Context(db)
        var note = Note(id: "n1", title: "original")
        if synced {
            try db.insert(try Database.Row(synced: note, tag: Data([1])), into: "Note")
        } else {
            peer.insert(note)
            try peer.save()
        }
        if edited { note.title = "restore" }
        editor.insert(note)
        peer.delete(Note.self, id: note.id)
        try peer.save()
        let deletion = try db.fetch(id: .string("n1"), in: "Note")
        #expect((deletion != nil) == synced)
        #expect(try editor.fetchCount(Note.self) == 1)
        #expect(try editor.fetch(Note.self) == [note])
        #expect(try editor.fetch(Note.self, id: note.id) == note)
        try editor.save()
        #expect(try peer.fetch(Note.self, id: note.id) == (edited ? note : nil))
        if !edited { #expect(try db.fetch(id: .string("n1"), in: "Note") == deletion) }
    }

    @Test func draftIgnoresPeerUntilRollback() throws {
        let db = try Database()
        let editor = Database.Context(db)
        let peer = Database.Context(db)
        peer.insert(Note(id: "n1", title: "original"))
        try peer.save()
        editor.insert(Note(id: "n1", title: "draft"))
        for body in ["one", "", "two"] {
            peer.insert(Note(id: "n1", title: "original", body: body))
            try peer.save()
            #expect(try editor.fetch(Note.self) == [Note(id: "n1", title: "draft")])
        }
        editor.rollback()
        #expect(try editor.fetch(Note.self) == [Note(id: "n1", title: "original", body: "two")])
    }

    @Test func editingAFetchedDraftCountsEachIncrementOnce() throws {
        let db = try Database()
        let editor = Database.Context(db)
        let peer = Database.Context(db)
        peer.insert(Note(id: "n1", title: "one", likes: 1))
        try peer.save()
        var note = try #require(try editor.fetch(Note.self, id: "n1"))
        note.likes.rawValue += 1
        editor.insert(note)
        peer.insert(note)
        try peer.save()
        var again = try #require(try editor.fetch(Note.self, id: "n1"))
        #expect(again.likes.rawValue == 2)
        again.likes.rawValue += 1
        editor.insert(again)
        try editor.save()
        #expect(try peer.fetch(Note.self, id: "n1")?.likes.rawValue == 4)
    }
}
