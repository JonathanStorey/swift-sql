import Foundation
@testable import SQL
import Testing
import Versioning

@Suite struct PreservationOptimizationTests {
    struct Line: Codable, Identifiable {
        var section: Int
        var number: Int
        var title: String
        var id: String { "\(section)-\(number)" }
    }

    struct Page: Codable, Identifiable {
        var id: Int
        var lines: [Line]
    }

    @Test func compositeComputedIdentityAndUnknownBytesSurviveReordering() throws {
        let extra = #"{"depth":[1,2,{"large":18446744073709551615,"text":"hello"}]}"#
        let document = #"{"id":1,"lines":[{"section":1,"number":1,"title":"A","extra":\#(extra)},{"section":2,"number":1,"title":"B","extra":false}]}"#
        let original = try JSONBEncoder().encode(parsing: document)
        let schema = try Database.schema(for: Page.self)
        let stored = Database.Row(id: .number("1"), schema: nil, modified: Date(), theirs: original)
        var page = try stored.decode(Page.self)
        page.lines.reverse()
        page.lines[1].title = "A2"
        var draft = try Database.Row(page)
        draft.base = original
        let result = try #require(try stored.merging(draft, using: schema))
        let bytes = try #require(result.ours)
        let raw = try JSONBEncoder().encode(parsing: extra)
        #expect(bytes.range(of: raw) != nil)
        let tree = try JSONBDecoder().decode(JSONRepresentation.self, from: bytes)
        #expect(tree[["lines", 0, "extra"]] == .bool(false))
        #expect(tree[["lines", 1, "title"]] == .string("A2"))
        #expect(tree[["lines", 1, "extra", "depth", 2, "large"]] == .number("18446744073709551615"))
        #expect(result.schema == nil)
    }

    @Test func reorderedNestedKeysDoNotCountAsAnEdit() throws {
        let raw = #"{"id":1,"lines":[{"title":"T","section":1,"number":2,"extra":true}]}"#
        let original = try JSONBEncoder().encode(parsing: raw)
        let stored = Database.Row(id: .number("1"), schema: nil, modified: Date(), theirs: original)
        var draft = try Database.Row(stored.decode(Page.self))
        draft.base = original
        #expect(try stored.merging(draft, using: Database.schema(for: Page.self)) == nil)
    }

    struct Book: Codable, Identifiable {
        var id: Int
        var pages: [String: Page]
    }

    @Test func dictionaryRemovalAndNestedIdentitiesStayIndependent() throws {
        let raw = #"""
        {"id":1,"pages":{
            "first":{"id":2,"lines":[{"section":1,"number":1,"title":"A","extra":"left"}]},
            "second":{"id":3,"lines":[{"section":1,"number":1,"title":"B","extra":"right"}]},
            "deleted":{"id":4,"lines":[],"extra":"deleted"}
        }}
        """#
        let original = try JSONBEncoder().encode(parsing: raw)
        let stored = Database.Row(id: .number("1"), schema: nil, modified: Date(), theirs: original)
        var book = try stored.decode(Book.self)
        book.pages.removeValue(forKey: "deleted")
        book.pages["first"]?.lines[0].title = "edited"
        var draft = try Database.Row(book)
        draft.base = original
        let result = try #require(try stored.merging(draft, using: Database.schema(for: Book.self)))
        let bytes = try #require(result.ours)
        let tree = try JSONBDecoder().decode(JSONRepresentation.self, from: bytes)
        #expect(tree[["pages", "deleted"]] == nil)
        #expect(tree[["pages", "first", "lines", 0, "extra"]] == .string("left"))
        #expect(tree[["pages", "second", "lines", 0, "extra"]] == .string("right"))
        #expect(tree[["pages", "first", "lines", 0, "title"]] == .string("edited"))
    }
}
