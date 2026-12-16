import Foundation
import SQL
import Testing

/// Time per row for encoding and decoding, next to `JSONEncoder`/`JSONDecoder` on the same values in the same run.
/// Shared CI runners swing by 30% or more between runs, so track the ratio, not the absolute time. The suite is
/// serialized: Swift Testing otherwise runs the benchmarks in parallel, and they would compete for the CPU.
///
/// `User` is a typical flat row; `AllTypes` covers every supported value, including dates and nested JSON.
/// `insert` measures a whole `Database` write path in one transaction.
///
/// Opt in with `BENCHMARK=1`; run in release for real numbers:
///
///     BENCHMARK=1 swift test -c release --filter Benchmarks
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BENCHMARK"] != nil))
struct Benchmarks {
    let count: Int = 50_000
    let passes: Int = 5

    @Test func user() throws {
        try measure(SQLTests.user)
    }

    @Test func allTypes() throws {
        try measure(SQLTests.allTypes)
    }

    /// Inserts `count` users into a fresh in-memory database in one transaction, next to encoding them alone,
    /// so the ratio is the cost SQLite adds on top of `RowEncoder`.
    @Test func insert() throws {
        let operations: [Database.Operation] = (0..<count).map { (_: Int) -> Database.Operation in
            var value: User = SQLTests.user
            value.id = UUID()  // Distinct primary keys.
            return .insert(value)
        }
        let values: [User] = Array(repeating: SQLTests.user, count: count)
        let rowEncoder: RowEncoder = RowEncoder()
        var size: Int = 0

        let insert: Duration = try fastest { try Database().perform(operations) }
        let encode: Duration = try fastest { for value: User in values { size += try rowEncoder.encode(value).count } }

        report("User insert", insert, against: "RowEncoder", encode)
        #expect(size > 0)
    }

    /// Encodes and decodes `count` copies of `value` with the row coders and the JSON coders, then reports both.
    private func measure<T: Codable>(_ value: T) throws {
        let values: [T] = Array(repeating: value, count: count)
        // Rows of one table share their columns, as fetched rows will.
        let rows: [Row] = Array(repeating: try RowEncoder().encode(value), count: count)
        let documents: [Data] = Array(repeating: try JSONEncoder().encode(value), count: count)
        let rowEncoder: RowEncoder = RowEncoder()
        let rowDecoder: RowDecoder = RowDecoder()
        let jsonEncoder: JSONEncoder = JSONEncoder()
        let jsonDecoder: JSONDecoder = JSONDecoder()
        // Totals and the last decoded value keep the optimizer from discarding the work.
        var size: Int = 0
        var decoded: T? = nil

        let rowEncode: Duration = try fastest { for value: T in values { size += try rowEncoder.encode(value).count } }
        let jsonEncode: Duration = try fastest { for value: T in values { size += try jsonEncoder.encode(value).count } }
        let rowDecode: Duration = try fastest { for row: Row in rows { decoded = try rowDecoder.decode(T.self, from: row) } }
        let jsonDecode: Duration = try fastest { for document: Data in documents { decoded = try jsonDecoder.decode(T.self, from: document) } }

        report("\(T.self) encode", rowEncode, against: "JSONEncoder", jsonEncode)
        report("\(T.self) decode", rowDecode, against: "JSONDecoder", jsonDecode)
        #expect(size > 0 && decoded != nil)
    }

    /// The fastest of `passes` runs: the one least disturbed by other work on the machine.
    private func fastest(_ work: () throws -> Void) rethrows -> Duration {
        var best: Duration? = nil
        for _ in 0..<passes {
            let duration: Duration = try ContinuousClock().measure(work)
            best = min(best ?? duration, duration)
        }
        return best!
    }

    /// Prints nanoseconds per row for both, and their ratio, so CI logs can be compared run to run.
    private func report(_ name: String, _ duration: Duration, against referenceName: String, _ reference: Duration) {
        let perRow: (Duration) -> Int = { Int(($0 / count) / .nanoseconds(1)) }
        let ratio: Double = duration / reference
        print("Benchmark \(name): \(perRow(duration)) ns/row, \(referenceName) \(perRow(reference)) ns/row, ratio \(String(format: "%.2f", ratio))× (best of \(passes) × \(count) rows)")
    }
}
