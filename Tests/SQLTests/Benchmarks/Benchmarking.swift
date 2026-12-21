import Foundation
import Synchronization
import Testing

/// Measuring benchmarks, and guarding them against the same benchmarks of the base branch, on the same machine.
///
/// CI gives each run a different machine, and two runs of one commit differed by up to 2.7× on file writes and 2× on
/// merges, so no time is comparable with one from another run. CI therefore builds the base branch's library with this
/// branch's tests, and runs the base's benchmarks and this branch's in turn, twice each, in one job: every run records
/// into its side's file with `BENCHMARK_RECORD=<path>`, which keeps each measurement's best, and this branch's last run
/// compares its best with the base's from `BENCHMARK_BASELINE=<path>`. Each time is still divided by a reference measured in
/// the same process, `JSONDecoder` decoding ``Person``, which cancels the machine slowing down between the two runs. A
/// memory figure is kept as it is, in bytes.
///
///     let encode: Double = Benchmark.nanoseconds(100_000) { sink &+= try encoder.encode(person).count }
///     Benchmark.check("Person JSONBEncoder", nanoseconds: encode)
///
/// ``check(_:nanoseconds:tolerance:)`` prints each measurement with its change from the baseline, and records an
/// issue when it is worse than the baseline by more than its tolerance: a benchmark that slows down fails the run.
/// It only compares in a release build, and not with `BENCHMARK_ACCEPT=1`, which CI sets for a pull request labeled
/// `slower` to accept an intended cost.
enum Benchmark {
    /// One measurement: a ratio to ``reference`` or a number of bytes, and how much worse a run may be before it
    /// fails, as a fraction: 0.2 is 20% worse.
    struct Entry: Codable {
        var value: Double
        var unit: String
        var tolerance: Double
    }

    /// The tolerance for a measurement when the caller names none. Unchanged code, measured twice on each side on one
    /// shared machine and compared best to best, still moved single measurements by up to 63%, so the guard catches a
    /// benchmark becoming half again as slow, not a few percent. Finer changes need a quiet machine and the numbers in
    /// the log.
    static let defaultTolerance: Double = 0.5

    /// The base branch's measurements, from the file at `BENCHMARK_BASELINE`, keyed by name; empty without one.
    static let baseline: [String: Entry] = {
        guard let path: String = ProcessInfo.processInfo.environment["BENCHMARK_BASELINE"],
              let data: Data = try? Data(contentsOf: URL(filePath: path)) else { return [:] }
        return (try? JSONDecoder().decode([String: Entry].self, from: data)) ?? [:]
    }()

    /// What the file at `BENCHMARK_RECORD` held before this run: earlier runs of the same benchmarks, whose best this
    /// run's measurements are kept with and compared as.
    static let earlier: [String: Entry] = {
        guard let path: String = ProcessInfo.processInfo.environment["BENCHMARK_RECORD"],
              let data: Data = try? Data(contentsOf: URL(filePath: path)) else { return [:] }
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
        // The best of this run and the earlier runs recorded in the same file: CI runs each side twice, alternating,
        // as one run on a shared machine still varied by up to 60% from the next.
        let measured: Double = value
        let value: Double = earlier[name].map { (entry: Entry) -> Double in min(entry.value, measured) } ?? measured
        record(name, Entry(value: value, unit: unit, tolerance: allowed))

        var line: String = "BENCHMARK \(name): \(shown), \(format(measured, unit))" + (value < measured ? ", best \(format(value, unit))" : "")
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
            if ProcessInfo.processInfo.environment["BENCHMARK_ACCEPT"] != "1" {
                Issue.record("\(name) is \(Int((change * 100).rounded()))% worse than the base branch, beyond the \(Int((allowed * 100).rounded()))% allowed. If the cost is intended, label the pull request `slower`: see Tests/README.md.", sourceLocation: sourceLocation)
            }
        } else if change < -allowed {
            print(line + " (faster)")
        } else {
            print(line)
        }
        #endif
    }

    /// Keeps `entry` for this run and, with `BENCHMARK_RECORD`, writes every entry so far to that file.
    private static func record(_ name: String, _ entry: Entry) {
        guard let path: String = ProcessInfo.processInfo.environment["BENCHMARK_RECORD"] else { return }
        recorded.withLock { (recorded: inout [String: Entry]) -> Void in
            recorded[name] = entry
            // Merged into what the file at `path` already holds, so separate runs (benchmarks, scenarios, memory)
            // can record into one file.
            var merged: [String: Entry] = earlier
            for (key, value) in recorded { merged[key] = value }
            let encoder: JSONEncoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try? encoder.encode(merged).write(to: URL(filePath: path))
        }
    }

    private static func format(_ value: Double, _ unit: String) -> String {
        unit == "bytes" ? "\(Int(value.rounded())) bytes" : String(format: "%.4g× reference", value)
    }
}
