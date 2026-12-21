import Foundation
@testable import SQL
import Testing
import Versioning

/// A random number generator that repeats for a seed, SplitMix64, so a random scenario plays the same every run.
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed: UInt64 = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}

extension TestDevice {
    /// Settles every note whose merge waits for the app, as an app that keeps edits over deletions does: an edit the
    /// server deleted is restored, and a deletion the server edited is taken back for the server's version.
    func resolve() throws {
        for row: Database.Row in try rows() where row.failure != nil {
            guard case .string(let id) = row.id else { continue }
            switch row.failure {
            case .deletedOnServer?:
                if let restored: Note = try note(id) { try insert(restored) }
            case .localMergeConflict?:
                if let theirs: Data = row.theirs { try insert(try JSONBDecoder().decode(Note.self, from: theirs)) }
            default:
                Issue.record("Note \(id) has a failure no scenario expects: \(String(describing: row.failure))")
            }
        }
    }
}

extension TestDevice {
    /// A row in one line: its id, its failure, its tag's version, and the JSON of `ours`, `theirs` and `base`.
    static func describe(_ row: Database.Row) throws -> String {
        func json(_ value: Data?) throws -> String {
            guard let value else { return "nil" }
            if value == Database.Row.tombstone { return "tombstone" }
            return try JSONBDecoder().decode(JSONRepresentation.self, from: value).description
        }
        let tag: String = row.tag.map { (tag: Data) -> String in String(TestServer.version(tag)) } ?? "nil"
        let failure: String = row.failure.map { (failure: Database.Failure) -> String in failure.rawValue } ?? "none"
        return "\(row.id) failure \(failure) tag \(tag) ours \(try json(row.ours)) theirs \(try json(row.theirs)) base \(try json(row.base))"
    }
}

extension Scenarios {
    /// Many devices making random changes, then syncing until nothing changes: every device must end with what the
    /// server holds, with nothing waiting.
    @Suite struct Converging {
        enum Operation: CaseIterable {
            case create, retitle, rewrite, like, delete, resolve, draft, save, loseReply, forgetToken, sync
        }

        /// Plays `steps` random changes and syncs on `count` devices over `ids`, then settles and checks them.
        static func converge(seed: UInt64, devices count: Int, ids: [String], steps: Int, counts: inout [Operation: Int]) throws {
            var random: SeededGenerator = SeededGenerator(state: seed)
            let server: TestServer = TestServer()
            var devices: [TestDevice] = []
            for _ in 0..<count { devices.append(try TestDevice(server)) }

            // What happened, step by step, to print when the devices do not converge. Rows are dumped only outside
            // benchmarks, which would otherwise time the dumps.
            var trace: [String] = []
            let dumpsRows: Bool = ProcessInfo.processInfo.environment["BENCHMARK"] == nil
            for step: Int in 0..<steps {
                let index: Int = Int.random(in: 0..<count, using: &random)
                let device: TestDevice = devices[index]
                let id: String = ids[Int.random(in: 0..<ids.count, using: &random)]
                // Equal weight for every operation. Count only executed actions, before settlement.
                let operation = Operation.allCases.randomElement(using: &random)!
                switch operation {
                case .create:
                    try device.insert(Note(id: id, title: "Created at \(step)"))
                    trace.append("\(step): device \(index) creates \(id)")
                case .retitle:
                    guard try device.note(id) != nil else { continue }
                    try device.edit(note: id) { $0.title = "Titled at \(step)" }
                    trace.append("\(step): device \(index) retitles \(id)")
                case .rewrite:
                    guard try device.note(id) != nil else { continue }
                    try device.edit(note: id) { $0.body = "Written at \(step)" }
                    trace.append("\(step): device \(index) rewrites \(id)")
                case .like:
                    guard try device.note(id) != nil else { continue }
                    try device.edit(note: id) { $0.likes.rawValue += 1 }
                    trace.append("\(step): device \(index) likes \(id)")
                case .delete:
                    try device.delete(note: id)
                    trace.append("\(step): device \(index) deletes \(id)")
                case .resolve:
                    try device.resolve()
                    trace.append("\(step): device \(index) resolves")
                case .draft:
                    // Held in the main context until a later save, while syncs land under it.
                    guard try device.note(id) != nil else { continue }
                    try device.draftEdit(note: id) { $0.title = "Drafted at \(step)" }
                    trace.append("\(step): device \(index) drafts \(id)")
                case .save:
                    try device.save()
                    trace.append("\(step): device \(index) saves its drafts")
                case .loseReply:
                    // The server saves, but its answers are lost: the next pull brings them back.
                    _ = try device.upload()
                    trace.append("\(step): device \(index) uploads and loses the answers, server at save \(server.saves)")
                case .forgetToken:
                    try device.forgetToken()
                    trace.append("\(step): device \(index) forgets its token")
                case .sync:
                    try device.sync()
                    trace.append("\(step): device \(index) syncs, server at save \(server.saves)")
                }
                counts[operation, default: 0] += 1
                if dumpsRows {
                    trace.append(contentsOf: try device.rows().map { (row: Database.Row) throws -> String in "    \(try TestDevice.describe(row))" })
                }
            }

            // Settle: every device resolves what waits for it and syncs, until a whole round sends nothing.
            var rounds: Int = 0
            var quiet: Bool = false
            while !quiet {
                rounds += 1
                guard rounds <= 10 else {
                    Issue.record("Seed \(seed) did not settle in 10 rounds.")
                    return
                }
                let before: Int = server.saves
                for (index, device) in devices.enumerated() {
                    try device.save()
                    try device.resolve()
                    try device.sync()
                    trace.append("settle \(rounds): device \(index) saves, resolves and syncs, server at save \(server.saves)")
                    if dumpsRows {
                        trace.append(contentsOf: try device.rows().map { (row: Database.Row) throws -> String in "    \(try TestDevice.describe(row))" })
                    }
                }
                // A round's last pull can bring a merge that waits for the app, so a round is quiet only when it
                // sent nothing and left nothing to resolve.
                var waiting: Bool = false
                for device: TestDevice in devices where !waiting {
                    waiting = try device.rows().contains { (row: Database.Row) -> Bool in row.failure != nil }
                }
                quiet = server.saves == before && !waiting
            }
            for device: TestDevice in devices { try device.pull() }

            var problems: [String] = []
            for id: String in ids {
                let expected: Note? = try server.note(id)
                for (index, device) in devices.enumerated() {
                    if try device.note(id) != expected {
                        problems.append("device \(index) disagrees with the server on \(id), which holds \(server.json(id) ?? "nothing")")
                    }
                }
            }
            // Every device lists what the server holds, in the same order, and counts it.
            let sort: [SortDescriptor<Note>] = [SortDescriptor(\Note.title), SortDescriptor(\Note.id)]
            let served: [Note] = try server.noteIDs.compactMap { (id: String) throws -> Note? in try server.note(id) }.sorted(using: sort)
            for (index, device) in devices.enumerated() {
                if try device.notes() != served { problems.append("device \(index) lists \(try device.notes().map(\.id)), the server \(served.map(\.id))") }
                if try device.database.mainContext.fetchCount(Note.self) != served.count { problems.append("device \(index) counts other than \(served.count)") }
                if try !device.drafts().isEmpty { problems.append("device \(index) kept drafts") }
                if try !device.pending().isEmpty { problems.append("device \(index) still has changes to send") }
                for row: Database.Row in try device.rows() where row.failure != nil || row.base != nil {
                    problems.append("device \(index) left \(try TestDevice.describe(row))")
                }
            }
            if !problems.isEmpty {
                Issue.record("Seed \(seed) did not converge after \(rounds) rounds:\n\(problems.joined(separator: "\n"))\nSteps:\n\(trace.joined(separator: "\n"))")
            }
        }

        /// Each field has one writer, so concurrent edits have an unambiguous outcome.
        /// Compute expectations from commands alone, never from a device or the server.
        @Test(arguments: [11, 27, 83] as [UInt64])
        func independentEditsSurviveRandomSyncs(seed: UInt64) throws {
            var random = SeededGenerator(state: seed)
            let server = TestServer()
            let devices = try (0..<3).map { _ in try TestDevice(server) }
            var published = Note(id: "n1", title: "Initial")
            var intended = published
            try devices[0].insert(published)
            try devices[0].sync()
            for device in devices { try device.pull() }

            func publish(_ index: Int, step: Int) throws {
                try devices[index].sync()
                switch index {
                case 0: published.title = intended.title
                case 1: published.body = intended.body
                default: published.likes = intended.likes
                }
                let actual = try server.note("n1")
                #expect(actual == published, "Seed \(seed), step \(step), writer \(index)")
                #expect(try devices[index].note("n1") == published)
            }

            for step in 0..<90 {
                let index = Int.random(in: 0..<3, using: &random)
                let device = devices[index]
                switch Int.random(in: 0..<4, using: &random) {
                case 0: try publish(index, step: step)
                case 1: try device.pull()
                default:
                    switch index {
                    case 0:
                        try device.edit(note: "n1") { $0.title = "Title \(step)" }
                        intended.title = "Title \(step)"
                    case 1:
                        try device.edit(note: "n1") { $0.body = "Body \(step)" }
                        intended.body = "Body \(step)"
                    default:
                        try device.edit(note: "n1") { $0.likes.rawValue += 1 }
                        intended.likes.rawValue += 1
                    }
                }
            }
            for index in devices.indices { try publish(index, step: 90 + index) }
            for device in devices {
                try device.pull()
                #expect(try device.note("n1") == intended)
                #expect(try device.pending().isEmpty)
            }
        }

        @Test func threeDevicesMakingRandomChangesToFiveNotesConverge() throws {
            try Scenarios.play(iterations: 3) {
                var counts: [Operation: Int] = [:]
                for seed: UInt64 in 1...10 {
                    try Converging.converge(seed: seed, devices: 3, ids: ["n0", "n1", "n2", "n3", "n4"], steps: 200, counts: &counts)
                }
                for operation in Operation.allCases {
                    #expect(counts[operation, default: 0] > 0, "Never executed \(operation) before settlement")
                }
            }
        }

        @Test func twoDevicesFightingOverOneNoteConverge() throws {
            try Scenarios.play(iterations: 3) {
                var counts: [Operation: Int] = [:]
                for seed: UInt64 in 100...109 {
                    try Converging.converge(seed: seed, devices: 2, ids: ["n0"], steps: 100, counts: &counts)
                }
                for operation in Operation.allCases {
                    #expect(counts[operation, default: 0] > 0, "Never executed \(operation) before settlement")
                }
            }
        }
    }
}
