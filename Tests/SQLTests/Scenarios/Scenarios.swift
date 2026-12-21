import Foundation
import Testing

/// Stories of an app syncing through a ``TestServer``, each a test named for what happens: devices editing, deleting,
/// syncing, and meeting each other's changes, with the server's data injected between steps where a story needs
/// another device or app version.
///
/// The suites inside group them by subject, one file each. They run one at a time, so a benchmark of each is not
/// disturbed by the others: with `BENCHMARK=1`, every scenario runs again many times and is checked against the
/// committed baseline as `Scenario <name>`, fresh server and devices included. See `Tests/README.md`.
///
///     BENCHMARK=1 swift test -c release -Xswiftc -enable-testing --filter Scenarios
@Suite(.serialized) struct Scenarios {
    /// How much slower than its baseline a scenario may run before it fails. A scenario does more kinds of work than
    /// a benchmark, file writes and server bookkeeping included, so it is noisier.
    static let tolerance: Double = 0.35

    /// Plays `story` once, as a test, and when benchmarking, times it again and checks the time for one run under
    /// the scenario's name. A test with arguments names its `variant`, such as its seed, so each keeps its own
    /// baseline.
    static func play(_ name: String = #function, variant: String? = nil, iterations: Int = 50, _ story: () throws -> Void) throws {
        try story()
        guard ProcessInfo.processInfo.environment["BENCHMARK"] != nil else { return }
        let clock: ContinuousClock = ContinuousClock()
        var best: Duration = .seconds(3_600)
        for _ in 0..<5 {
            let elapsed: Duration = try clock.measure {
                for _ in 0..<iterations { try story() }
            }
            best = min(best, elapsed)
        }
        // "aDeletionIsSent()" or "likesAreNeverLostOrDoubled(seed:)" lose their parentheses.
        let title: Substring = name.prefix { (character: Character) -> Bool in character != "(" }
        let key: String = variant.map { (variant: String) -> String in "Scenario \(title) [\(variant)]" } ?? "Scenario \(title)"
        Benchmark.check(key, nanoseconds: Benchmark.nanoseconds(best) / Double(iterations), tolerance: tolerance)
    }

    /// Runs `body` with the URL of a database file in a new folder, then removes the folder and everything in it,
    /// write-ahead log included.
    static func onFile(_ body: (URL) throws -> Void) throws {
        let folder: URL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try body(folder.appending(path: "Notes.sqlite"))
    }
}
