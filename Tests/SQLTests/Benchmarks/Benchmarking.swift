import Foundation
import Synchronization
import Testing

/// Measuring benchmarks, and guarding them against a committed baseline.
///
/// CI runners differ by up to 1.8× from one run to the next, so a time on its own says little. A time divided by a
/// reference measured in the same process, `JSONDecoder` decoding ``Person``, cancels most of that, and the ratio
/// is what `Tests/Benchmarks.baseline.json` keeps. A memory figure is kept as it is, in bytes, as memory does not
/// change with the runner's speed.
///
///     let encode: Double = Benchmark.nanoseconds(100_000) { sink &+= try encoder.encode(person).count }
///     Benchmark.check("Person JSONBEncoder", nanoseconds: encode)
///
/// ``check(_:nanoseconds:tolerance:)`` prints each measurement with its change from the baseline, and records an
/// issue when it is worse than the baseline by more than its tolerance: a benchmark that slows down fails the run.
/// It only compares in a release build, where the baseline was measured; a debug build prints and passes.
///
/// To accept a change, rerun with `BENCHMARK_RECORD=<path>`, which writes every measurement of the run, merged into
/// the existing baseline, to `<path>`, and commit it as `Tests/Benchmarks.baseline.json` in the same pull request.
enum Benchmark {
    /// One kept measurement: a ratio to ``reference`` or a number of bytes, and how much worse a run may be before
    /// it fails, as a fraction: 0.2 is 20% worse.
    struct Entry: Codable {
        var value: Double
        var unit: String
        var tolerance: Double
    }

    /// The tolerance for a measurement on its first record, when the caller names none: enough to absorb the noise
    /// left after dividing by the reference on a shared runner, measured over CI runs of the same commit.
    static let defaultTolerance: Double = 0.25

    /// `Tests/Benchmarks.baseline.json`, beside the test target rather than in it, so SwiftPM does not treat it as
    /// a resource.
    static let baselineURL: URL = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Benchmarks.baseline.json")

    /// The committed baseline, keyed by measurement name; empty when the file is missing or unreadable.
    static let baseline: [String: Entry] = {
        guard let data: Data = try? Data(contentsOf: baselineURL) else { return [:] }
        return (try? JSONDecoder().decode([String: Entry].self, from: data)) ?? [:]
    }()

    /// Every measurement of this run, for `BENCHMARK_RECORD`.
    static let recorded: Mutex<[String: Entry]> = Mutex([:])

    /// Nanoseconds for `JSONDecoder` to decode ``Person`` in this process: the unit every time is divided by.
    static let reference: Double = {
        let data: Data = try! JSONEncoder().encode(person)
        let decoder: JSONDecoder = JSONDecoder()
        var sink: Int = 0
        let time: Double = try! nanoseconds(20_000) { sink &+= try decoder.decode(Person.self, from: data).age }
        precondition(sink != 0)
        return time
    }()

    /// The best of five runs of `iterations` calls to `body`, in nanoseconds per call.
    static func nanoseconds(_ iterations: Int, _ body: () throws -> Void) rethrows -> Double {
        let clock: ContinuousClock = ContinuousClock()
        var best: Duration = .seconds(3_600)
        for _ in 0..<5 {
            let elapsed: Duration = try clock.measure {
                for _ in 0..<iterations { try body() }
            }
            best = min(best, elapsed)
        }
        return nanoseconds(best) / Double(iterations)
    }

    /// `duration` in nanoseconds.
    static func nanoseconds(_ duration: Duration) -> Double {
        let components: (seconds: Int64, attoseconds: Int64) = duration.components
        return Double(components.seconds) * 1e9 + Double(components.attoseconds) / 1e9
    }

    /// Checks a time, in nanoseconds, against the baseline as a ratio to ``reference``.
    static func check(_ name: String, nanoseconds: Double, tolerance: Double? = nil, sourceLocation: SourceLocation = #_sourceLocation) {
        let time: String = nanoseconds >= 10_000 ? "\(Int((nanoseconds / 1_000).rounded())) µs" : "\(Int(nanoseconds.rounded())) ns"
        check(name, value: nanoseconds / reference, unit: "ratio", shown: time, tolerance: tolerance, sourceLocation: sourceLocation)
    }

    /// Checks a memory figure, in bytes, against the baseline as it is.
    static func check(_ name: String, bytes: Double, tolerance: Double? = nil, sourceLocation: SourceLocation = #_sourceLocation) {
        check(name, value: bytes, unit: "bytes", shown: "\(Int((bytes / 1_024).rounded())) KiB", tolerance: tolerance, sourceLocation: sourceLocation)
    }

    private static func check(_ name: String, value: Double, unit: String, shown: String, tolerance: Double?, sourceLocation: SourceLocation) {
        let kept: Entry? = baseline[name]
        // A tolerance given here wins, so tightening or loosening one is a change to the benchmark's code.
        let allowed: Double = tolerance ?? kept?.tolerance ?? defaultTolerance
        let entry: Entry = Entry(value: value, unit: unit, tolerance: allowed)
        record(name, entry)

        var line: String = "BENCHMARK \(name): \(shown), \(format(value, unit))"
        guard let kept, kept.unit == unit, kept.value > 0 else {
            print(line + " (no baseline)")
            return
        }
        let change: Double = value / kept.value - 1
        line += ", baseline \(format(kept.value, unit)), \(change >= 0 ? "+" : "")\(Int((change * 100).rounded()))%"
        #if DEBUG
        print(line + " (debug build: not compared)")
        #else
        if change > allowed {
            print(line + " SLOWER than \(Int((allowed * 100).rounded()))% allows")
            if ProcessInfo.processInfo.environment["BENCHMARK_RECORD"] == nil {
                Issue.record("\(name) is \(Int((change * 100).rounded()))% worse than its baseline, beyond the \(Int((allowed * 100).rounded()))% allowed. If the cost is intended, record a new baseline: see Tests/README.md.", sourceLocation: sourceLocation)
            }
        } else if change < -allowed {
            print(line + " (faster: record a new baseline to keep the gain)")
        } else {
            print(line)
        }
        #endif
    }

    /// Keeps `entry` for this run and, with `BENCHMARK_RECORD`, writes the baseline with every entry so far.
    private static func record(_ name: String, _ entry: Entry) {
        guard let path: String = ProcessInfo.processInfo.environment["BENCHMARK_RECORD"] else { return }
        recorded.withLock { (recorded: inout [String: Entry]) -> Void in
            recorded[name] = entry
            // Merged into what the file at `path` already holds, so separate runs (benchmarks, scenarios, memory)
            // can record into one file.
            let url: URL = URL(filePath: path)
            var merged: [String: Entry] = (try? JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: url))) ?? baseline
            for (key, value) in recorded { merged[key] = value }
            let encoder: JSONEncoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try? encoder.encode(merged).write(to: url)
        }
    }

    private static func format(_ value: Double, _ unit: String) -> String {
        unit == "bytes" ? "\(Int(value.rounded())) bytes" : String(format: "%.4g× reference", value)
    }
}
