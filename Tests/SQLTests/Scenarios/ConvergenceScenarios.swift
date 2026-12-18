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

extension Scenarios {
    /// Many devices making random changes, then syncing until nothing changes: every device must end with what the
    /// server holds, with nothing waiting.
    @Suite struct Converging {
        /// Plays `steps` random changes and syncs on `count` devices over `ids`, then settles and checks them.
        static func converge(seed: UInt64, devices count: Int, ids: [String], steps: Int) throws {
            var random: SeededGenerator = SeededGenerator(state: seed)
            let server: TestServer = TestServer()
            var devices: [TestDevice] = []
            for _ in 0..<count { devices.append(try TestDevice(server)) }

            for step: Int in 0..<steps {
                let device: TestDevice = devices[Int.random(in: 0..<count, using: &random)]
                let id: String = ids[Int.random(in: 0..<ids.count, using: &random)]
                switch Int.random(in: 0..<7, using: &random) {
                case 0:
                    try device.insert(Note(id: id, title: "Created at \(step)"))
                case 1:
                    if try device.note(id) != nil { try device.edit(note: id) { $0.title = "Titled at \(step)" } }
                case 2:
                    if try device.note(id) != nil { try device.edit(note: id) { $0.body = "Written at \(step)" } }
                case 3:
                    if try device.note(id) != nil { try device.edit(note: id) { $0.likes.rawValue += 1 } }
                case 4:
                    try device.delete(note: id)
                case 5:
                    try device.resolve()
                default:
                    try device.sync()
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
                for device: TestDevice in devices {
                    try device.resolve()
                    try device.sync()
                }
                quiet = server.saves == before
            }
            for device: TestDevice in devices { try device.pull() }

            for id: String in ids {
                let expected: Note? = try server.note(id)
                for (index, device) in devices.enumerated() {
                    #expect(try device.note(id) == expected, "Seed \(seed): device \(index) disagrees with the server on \(id).")
                }
            }
            for (index, device) in devices.enumerated() {
                #expect(try device.pending().isEmpty, "Seed \(seed): device \(index) still has changes to send.")
                for row: Database.Row in try device.rows() {
                    #expect(row.failure == nil && row.base == nil, "Seed \(seed): device \(index) left \(row.id) unsettled.")
                }
            }
        }

        @Test func threeDevicesMakingRandomChangesToFiveNotesConverge() throws {
            try Scenarios.play(iterations: 3) {
                for seed: UInt64 in 1...10 {
                    try Converging.converge(seed: seed, devices: 3, ids: ["n0", "n1", "n2", "n3", "n4"], steps: 200)
                }
            }
        }

        @Test func twoDevicesFightingOverOneNoteConverge() throws {
            try Scenarios.play(iterations: 3) {
                for seed: UInt64 in 100...109 {
                    try Converging.converge(seed: seed, devices: 2, ids: ["n0"], steps: 100)
                }
            }
        }
    }
}
