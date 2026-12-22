import Foundation
@testable import SQL
import Testing
import Versioning

/// Memory a save needs beyond the drafts it saves.
///
/// A save streams drafts from the context into the file one row at a time inside one transaction, rather than reading
/// every draft into an array first. This guards that: 2,500 downloaded notes of 100 KiB each (about 250 MB) are
/// staged in a context, and the process's peak resident memory must grow by less than a tenth of that while
/// ``Database/Context/save()`` writes them. A save that buffers the page again grows by the whole payload and fails.
///
/// Peak resident memory never goes down within a process, so this runs in a process of its own:
///
///     BENCHMARK_MEMORY=1 swift test -c release -Xswiftc -enable-testing --filter streamingSaveMemory
@Test(.enabled(if: ProcessInfo.processInfo.environment["BENCHMARK_MEMORY"] != nil))
func streamingSaveMemory() async throws {
    let count: Int = 2_500
    let body: String = String(repeating: "x", count: 100 * 1_024)
    let payload: Double = Double(count * body.utf8.count)
    try await Scenarios.onFile { (url: URL) async throws -> Void in
        let database: Database = try Database(at: url)
        let inbox: Database.Context = Database.Context(database)
        for index in 0..<count {
            let json: String = #"{"id":"\#(index)","title":"ok","body":"\#(body)","likes":0}"#
            try inbox.insert(json: json, id: .string(String(index)), tag: Data([1]), type: "Note")
        }
        let staged: Double = try peakBytes()
        try inbox.save()
        let growth: Double = try peakBytes() - staged

        #expect(try database.mainContext.fetchCount(Note.self) == count)
        #expect(try database.mainContext.fetch(Note.self, id: "\(count - 1)")?.body == body)
        #expect(growth < payload / 10, "A save of \(Int(payload) >> 20) MiB grew the peak by \(Int(growth) >> 20) MiB.")
        // Peak memory moves in pages and allocator arenas, so a comparison only catches large changes.
        Benchmark.check("Save memory: peak growth saving 250 MB of drafts", bytes: max(growth, 1), tolerance: 2.0)
    }
}

/// The peak resident memory of this process so far, in bytes.
private func peakBytes() throws -> Double {
    var usage: rusage = rusage()
    #if os(Linux)
    try #require(getrusage(Int32(RUSAGE_SELF.rawValue), &usage) == 0)
    return Double(usage.ru_maxrss) * 1_024 // Kilobytes on Linux.
    #else
    try #require(getrusage(RUSAGE_SELF, &usage) == 0)
    return Double(usage.ru_maxrss) // Bytes on Darwin.
    #endif
}
