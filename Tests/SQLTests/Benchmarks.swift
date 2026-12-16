import Foundation
import SQL
import Testing

/// Time per row for encoding and decoding `User`. Opt in with `BENCHMARK=1`; run in release for real numbers:
///
///     BENCHMARK=1 swift test -c release --filter Benchmarks
@Suite(.enabled(if: ProcessInfo.processInfo.environment["BENCHMARK"] != nil))
struct Benchmarks {
    let count: Int = 100_000

    @Test func encode() throws {
        let users: [User] = Array(repeating: user, count: count)
        let encoder: RowEncoder = RowEncoder()
        var rows: [Row] = []
        rows.reserveCapacity(count)

        let duration: Duration = try ContinuousClock().measure {
            for user: User in users {
                rows.append(try encoder.encode(user))
            }
        }
        report("encode", duration)
        #expect(rows.count == count)
    }

    @Test func decode() throws {
        // Rows of one table share their columns, as fetched rows will.
        let rows: [Row] = Array(repeating: try RowEncoder().encode(user), count: count)
        let decoder: RowDecoder = RowDecoder()
        var users: [User] = []
        users.reserveCapacity(count)

        let duration: Duration = try ContinuousClock().measure {
            for row: Row in rows {
                users.append(try decoder.decode(User.self, from: row))
            }
        }
        report("decode", duration)
        #expect(users.count == count)
    }

    /// Prints nanoseconds per row so CI logs can be compared run to run.
    private func report(_ name: String, _ duration: Duration) {
        let nanoseconds: Double = Double(duration.components.seconds) * 1e9 + Double(duration.components.attoseconds) / 1e9
        print("Benchmark \(name): \(Int(nanoseconds / Double(count))) ns/row (\(count) rows, \(duration))")
    }
}
