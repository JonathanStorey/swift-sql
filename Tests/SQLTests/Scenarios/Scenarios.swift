import Foundation
import Testing

/// Stories of an app syncing through a ``TestServer``, each a test named for what happens: devices editing, deleting,
/// syncing, and meeting each other's changes, with the server's data injected between steps where a story needs
/// another device or app version.
///
/// The suites inside group them by subject, one file each. They run one at a time, so a benchmark of each is not
/// disturbed by the others: with `BENCHMARK=1`, every scenario runs again many times and prints how long one run
/// takes, fresh server and devices included.
///
///     BENCHMARK=1 swift test -c release -Xswiftc -enable-testing --filter Scenarios
@Suite(.serialized) struct Scenarios {
    /// Plays `story` once, as a test, and when benchmarking, times it again and prints the time for one run under
    /// the scenario's name.
    static func play(_ name: String = #function, iterations: Int = 50, _ story: () throws -> Void) throws {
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
        let components: (seconds: Int64, attoseconds: Int64) = best.components
        let microseconds: Double = (Double(components.seconds) * 1e6 + Double(components.attoseconds) / 1e12) / Double(iterations)
        let title: Substring = name.hasSuffix("()") ? name.dropLast(2) : Substring(name)
        print("Scenario \(title): \(Int(microseconds.rounded())) µs")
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
