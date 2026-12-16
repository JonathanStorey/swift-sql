import Foundation
import SQL
import Testing

/// Encoding and decoding speed against `JSONEncoder` and `JSONDecoder`. Run with `BENCHMARK=1 swift test -c release -Xswiftc -enable-testing --filter Benchmarks` (testing is enabled because some suites use `@testable import`).
///
/// Three ways to get a value into SQLite as JSON, and the same three back out:
/// - `JSONBEncoder`: JSONB, ready to bind as a BLOB.
/// - `JSONEncoder`: JSON text only, which SQLite parses whenever a `json_*` function reads it.
/// - `JSONEncoder` then SQLite's `jsonb()`: the text route to JSONB.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BENCHMARK"] != nil))
struct Benchmarks {
    @Test func person() throws {
        try compare(SQLTests.person, named: "Person", iterations: 100_000)
    }

    @Test func order() throws {
        try compare(SQLTests.order, named: "Order", iterations: 30_000)
    }

    @Test func everything() throws {
        try compare(SQLTests.everything, named: "Everything", iterations: 30_000)
    }

    private func compare<T: Codable>(_ value: T, named name: String, iterations: Int) throws {
        let jsonbEncoder: JSONBEncoder = JSONBEncoder()
        let jsonEncoder: JSONEncoder = JSONEncoder()
        let jsonbDecoder: JSONBDecoder = JSONBDecoder()
        let jsonDecoder: JSONDecoder = JSONDecoder()
        let sqlite: SQLite = SQLite()
        let blob: Data = try jsonbEncoder.encode(value)
        let text: Data = try jsonEncoder.encode(value)
        // Summed so the optimizer cannot drop the work.
        var sink: Int = 0

        let encodeJSONB: Double = try nanoseconds(iterations) { sink &+= try jsonbEncoder.encode(value).count }
        let encodeJSON: Double = try nanoseconds(iterations) { sink &+= try jsonEncoder.encode(value).count }
        let encodeJSONThenSQLite: Double = try nanoseconds(iterations) { sink &+= try sqlite.jsonb(jsonEncoder.encode(value)) }

        let decodeJSONB: Double = try nanoseconds(iterations) { _ = try jsonbDecoder.decode(T.self, from: blob); sink &+= 1 }
        let decodeJSON: Double = try nanoseconds(iterations) { _ = try jsonDecoder.decode(T.self, from: text); sink &+= 1 }
        let decodeSQLiteThenJSON: Double = try nanoseconds(iterations) { _ = try jsonDecoder.decode(T.self, from: sqlite.json(blob)); sink &+= 1 }

        print("""
            \(name): JSONB \(blob.count) bytes, JSON \(text.count) bytes
              Encode
                JSONBEncoder               \(Int(encodeJSONB.rounded())) ns
                JSONEncoder                \(Int(encodeJSON.rounded())) ns  (\(ratio(encodeJSON, encodeJSONB)) JSONBEncoder)
                JSONEncoder + SQLite jsonb \(Int(encodeJSONThenSQLite.rounded())) ns  (\(ratio(encodeJSONThenSQLite, encodeJSONB)) JSONBEncoder)
              Decode
                JSONBDecoder               \(Int(decodeJSONB.rounded())) ns
                JSONDecoder                \(Int(decodeJSON.rounded())) ns  (\(ratio(decodeJSON, decodeJSONB)) JSONBDecoder)
                SQLite json + JSONDecoder  \(Int(decodeSQLiteThenJSON.rounded())) ns  (\(ratio(decodeSQLiteThenJSON, decodeJSONB)) JSONBDecoder)
            """)
        #expect(sink > 0)
    }

    /// The best of five runs, in nanoseconds per iteration.
    private func nanoseconds(_ iterations: Int, _ body: () throws -> Void) rethrows -> Double {
        let clock: ContinuousClock = ContinuousClock()
        var best: Duration = .seconds(3_600)
        for _ in 0..<5 {
            let elapsed: Duration = try clock.measure {
                for _ in 0..<iterations { try body() }
            }
            best = min(best, elapsed)
        }
        let components: (seconds: Int64, attoseconds: Int64) = best.components
        return (Double(components.seconds) * 1e9 + Double(components.attoseconds) / 1e9) / Double(iterations)
    }

    /// How many times slower `time` is than `baseline`, such as "2.4×".
    private func ratio(_ time: Double, _ baseline: Double) -> String {
        "\((time / baseline * 10).rounded() / 10)×"
    }
}
