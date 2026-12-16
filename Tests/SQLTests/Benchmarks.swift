import Foundation
import SQL
import Testing

/// Encoding speed against `JSONEncoder`. Run with `BENCHMARK=1 swift test -c release --filter Benchmarks`.
///
/// Three ways to get a value into SQLite as JSON:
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

    private func compare<T: Encodable>(_ value: T, named name: String, iterations: Int) throws {
        let jsonbEncoder: JSONBEncoder = JSONBEncoder()
        let jsonEncoder: JSONEncoder = JSONEncoder()
        let sqlite: SQLite = SQLite()
        // Summed so the optimizer cannot drop the work.
        var sink: Int = 0

        let jsonb: Double = try nanoseconds(iterations) { sink &+= try jsonbEncoder.encode(value).count }
        let json: Double = try nanoseconds(iterations) { sink &+= try jsonEncoder.encode(value).count }
        let jsonThenSQLite: Double = try nanoseconds(iterations) { sink &+= try sqlite.jsonb(jsonEncoder.encode(value)) }

        let jsonbSize: Int = try jsonbEncoder.encode(value).count
        let jsonSize: Int = try jsonEncoder.encode(value).count
        print("""
            \(name): JSONB \(jsonbSize) bytes, JSON \(jsonSize) bytes
              JSONBEncoder               \(Int(jsonb.rounded())) ns
              JSONEncoder                \(Int(json.rounded())) ns  (\(ratio(json, jsonb)) JSONBEncoder)
              JSONEncoder + SQLite jsonb \(Int(jsonThenSQLite.rounded())) ns  (\(ratio(jsonThenSQLite, jsonb)) JSONBEncoder)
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
