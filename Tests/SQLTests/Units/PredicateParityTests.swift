import Foundation
@testable import SQL
import Testing

@Suite struct PredicateParityTests {
    struct Pair: Codable, Identifiable {
        var id: Int
        var a: Decimal?
        var b: Decimal?
        var words: [[String]]
        var other: [[String]]
    }

    @Test func compareAgainstSwift() throws {
        let db = try Database()
        var seed: UInt64 = 45
        func next() -> Int {
            seed = seed &* 6364136223846793005 &+ 1
            return Int(seed >> 56)
        }
        let text = [["café", "A"], ["quoted\"", ""]]
        let variants = [text, [["cafe\u{301}", "A"], ["quoted\"", ""]], [["A", "café"]], [], [[]]]
        let rows = (0..<128).map { id in
            let a = PredicateTests.big + Decimal(next())
            let b = id.isMultiple(of: 3) ? a : a + Decimal(next() % 3 - 1)
            return Pair(id: id, a: id.isMultiple(of: 5) ? nil : a, b: id.isMultiple(of: 7) ? nil : b,
                        words: variants[next() % variants.count], other: text)
        }
        for row in rows { db.mainContext.insert(row) }
        try db.mainContext.save()
        func check(_ predicate: Predicate<Pair>) throws {
            try PredicateTests.check(predicate, among: rows, in: db)
        }
        try check(#Predicate { $0.a == $0.b })
        try check(#Predicate { $0.a != $0.b })
        try check(#Predicate { !($0.a == $0.b) })
        try check(#Predicate { $0.a! == $0.b! })
        try check(#Predicate { $0.a! < $0.b! })
        try check(#Predicate { $0.a! >= $0.b! })
        try check(#Predicate { $0.words == $0.other })
        try check(#Predicate { $0.words != text })
        try check(#Predicate { !(text == $0.words) })
    }

    @Test func missingAndUnwrapped() throws {
        let db = try PredicateTests.database()
        try PredicateTests.check(#Predicate<Item> { $0.due == $0.due }, in: db)
        try PredicateTests.check(#Predicate<Item> { $0.due == nil }, in: db)
        try PredicateTests.check(#Predicate<Item> { $0.subtitle! == $0.subtitle! }, in: db)
        PredicateTests.refuses(#Predicate<Item> { !($0.due! == $0.due!) })
    }
}

extension Benchmarks {
    @Test func textArraySearch() throws {
        let db = try Database()
        let context = db.mainContext
        for id in 0..<10_000 {
            var item = PredicateTests.items[0]
            item.id = id
            item.title = id.isMultiple(of: 100) ? "match" : "other"
            item.tags = [id.isMultiple(of: 100) ? "cafe\u{301}" : "other"]
            context.insert(item)
        }
        try context.save()
        let tags = ["café"]
        let title = "match"
        let scan = #Predicate<Item> { $0.tags == tags }
        let indexed = #Predicate<Item> { $0.title == title && $0.tags == tags }
        for (name, predicate) in [("scan", scan), ("indexed", indexed)] {
            for _ in 0..<2 { _ = try context.fetch(Item.self, where: predicate) }
            var total = 0
            let elapsed = try ContinuousClock().measure {
                for _ in 0..<10 { total += try context.fetch(Item.self, where: predicate).count }
            }
            #expect(total == 1_000)
            print("Text array \(name), 10 fetches: \(elapsed)")
        }
    }
}

// MARK: Equality regressions (SQL-004, SQL-005, SQL-006)

extension PredicateParityTests {
    struct PricePair: Identifiable, Codable {
        var id: Int
        var a: Decimal
        var b: Decimal
    }

    /// SQL-004: two Decimal fields compare exactly, not as rounded REALs.
    @Test func decimalColumnsCompareExactly() throws {
        let database: Database = try Database()
        let pair: PricePair = PricePair(id: 1, a: PredicateTests.big, b: PredicateTests.bigger)
        database.mainContext.insert(pair)
        try database.mainContext.save()
        try PredicateTests.check(#Predicate<PricePair> { $0.a == $0.b }, among: [pair], in: database)
    }

    /// SQL-005: two failed force unwraps never select a row by comparing equal.
    @Test func twoMissingUnwrapsDoNotCompareEqual() throws {
        let database: Database = try PredicateTests.database()
        try PredicateTests.check(#Predicate<Item> { $0.due! == $0.due! }, in: database)
    }

    /// SQL-006: arrays of text compare as Swift strings, so canonically equivalent spellings match.
    @Test func arrayEqualityUsesSwiftStringSemantics() throws {
        let database: Database = try Database()
        var item: Item = PredicateTests.items[0]
        item.tags = ["cafe\u{301}"]
        database.mainContext.insert(item)
        try database.mainContext.save()
        let search: [String] = ["café"]
        try PredicateTests.check(#Predicate<Item> { $0.tags == search }, among: [item], in: database)
    }
}
