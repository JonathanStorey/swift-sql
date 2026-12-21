import Foundation
@testable import SQL
import Testing
import Versioning

/// Run alone with BENCHMARK=1 swift test -c release -Xswiftc -enable-testing --filter MergeBenchmarks
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BENCHMARK"] != nil))
struct MergeBenchmarks {
    struct Item: Codable, Identifiable {
        var id: Int
        var name: String
    }

    struct List: Codable, Identifiable {
        var id: Int
        var items: [Item]
    }

    @Test func mergeCosts() throws {
        try measure(Item(id: 1, name: "new"), original: #"{"id":1,"name":"old"}"#, label: "edit")
        try measure(Item(id: 1, name: "old"), original: #"{"name":"old","id":1}"#, label: "reinsert")
        try measure(Item(id: 1, name: "new"), original: #"{"id":1,"name":"old","extra":true}"#, label: "unknown", unknown: true)
        for size in [10, 100, 1000] {
            let items = (0..<size).map { Item(id: $0, name: "new") }
            let json = items.map { #"{"id":\#($0.id),"name":"old","extra":true}"# }.joined(separator: ",")
            try measure(List(id: 1, items: items.reversed()), original: #"{"id":1,"items":[\#(json)]}"#,
                        label: "array-\(size)", unknown: true, count: 10_000 / size)
        }
    }

    struct Box<Value: Codable>: Codable { var child: Value }
    struct Deep: Codable, Identifiable {
        var id: Int
        var value: Box<Box<Box<Item>>>
    }

    @Test func nestedAndReconciliation() throws {
        let deep = Deep(id: 1, value: Box(child: Box(child: Box(child: Item(id: 2, name: "new")))))
        try measure(deep, original: #"{"id":1,"value":{"child":{"child":{"child":{"id":2,"name":"old","extra":true}}}}}"#,
                    label: "nested", unknown: true)
        let entry = try Database.schema(for: Item.self)
        var row = try Database.Row(Item(id: 1, name: "new"))
        row.base = try JSONBEncoder().encode(parsing: #"{"id":1,"name":"old"}"#)
        row.theirs = try JSONBEncoder().encode(parsing: #"{"id":1,"name":"old","extra":true}"#)
        var settled = 0
        let time = ContinuousClock().measure {
            for _ in 0..<10_000 {
                if !row.resolved(using: entry).needsMerge { settled += 1 }
            }
        }
        print("Merge reconcile x10000: \(time), \(settled) settled")
        Benchmark.check("Merge: resolve a mixed-schema server merge", nanoseconds: Benchmark.nanoseconds(time) / 10_000)
    }

    private func measure<T: Codable & Identifiable & SendableMetatype>(
        _ edited: T, original: String, label: String, unknown: Bool = false, count: Int = 10_000
    ) throws where T.ID: Codable {
        let entry = try Database.schema(for: T.self)
        var draft = try Database.Row(edited)
        draft.schema = unknown ? nil : entry.id
        draft.base = try JSONBEncoder().encode(parsing: original)
        let stored = Database.Row(id: draft.id, schema: unknown ? nil : entry.id, modified: Date(), theirs: draft.base)
        var written = 0
        let time = try ContinuousClock().measure {
            for _ in 0..<count {
                if try stored.merging(draft, using: entry) != nil { written += 1 }
            }
        }
        print("Merge \(label) x\(count): \(time), \(written) writes")
        Benchmark.check("Merge: \(label), per document", nanoseconds: Benchmark.nanoseconds(time) / Double(count))
    }
}
