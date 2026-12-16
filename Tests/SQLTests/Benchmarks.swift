import Foundation
import SQL
import Testing

/// Time per row for encoding and decoding `User`, next to `JSONEncoder`/`JSONDecoder` on the same values in the
/// same run. Shared CI runners swing by 30% or more between runs, so track the ratio, not the absolute time.
///
/// Opt in with `BENCHMARK=1`; run in release for real numbers:
///
///     BENCHMARK=1 swift test -c release --filter Benchmarks
@Suite(.enabled(if: ProcessInfo.processInfo.environment["BENCHMARK"] != nil))
struct Benchmarks {
    let count: Int = 50_000
    let passes: Int = 5

    @Test func encode() throws {
        let users: [User] = Array(repeating: user, count: count)
        let rowEncoder: RowEncoder = RowEncoder()
        let jsonEncoder: JSONEncoder = JSONEncoder()
        // Totals keep the optimizer from discarding the work.
        var columns: Int = 0
        var bytes: Int = 0

        let row: Duration = try fastest {
            for user: User in users { columns += try rowEncoder.encode(user).count }
        }
        let json: Duration = try fastest {
            for user: User in users { bytes += try jsonEncoder.encode(user).count }
        }
        report("encode", row, against: "JSONEncoder", json)
        #expect(columns > 0 && bytes > 0)
    }

    @Test func decode() throws {
        // Rows of one table share their columns, as fetched rows will.
        let rows: [Row] = Array(repeating: try RowEncoder().encode(user), count: count)
        let documents: [Data] = Array(repeating: try JSONEncoder().encode(user), count: count)
        let rowDecoder: RowDecoder = RowDecoder()
        let jsonDecoder: JSONDecoder = JSONDecoder()
        var ages: Int = 0

        let row: Duration = try fastest {
            for row: Row in rows { ages += try rowDecoder.decode(User.self, from: row).age }
        }
        let json: Duration = try fastest {
            for document: Data in documents { ages += try jsonDecoder.decode(User.self, from: document).age }
        }
        report("decode", row, against: "JSONDecoder", json)
        #expect(ages > 0)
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
