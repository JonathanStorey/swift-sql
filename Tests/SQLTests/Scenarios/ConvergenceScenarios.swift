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
            /// Uploads and keeps the answers in flight, to deliver at a later step.
            case holdAnswers
            /// Delivers every answer held in flight, sometimes in reverse order.
            case deliverAnswers
            /// Ends the app's process and launches it again, registering ``Note``: drafts and answers in flight are lost.
            case relaunch
            /// A newer app on another device saves a `color` field, which ``Note`` lacks, over the server's version.
            case newerField
        }

        /// What is wrong with each schema stamp on `device`'s rows, numbered `index`: a stamped row is read without
        /// decoding checks, and an edit over it writes the app's type whole, so every stamp must mean the value
        /// decodes, the app's type reads every field, and its own id is the row's key.
        static func unprovenStamps(on device: TestDevice, _ index: Int) throws -> [String] {
            var problems: [String] = []
            for row: Database.Row in try device.rows() where row.schema != nil {
                guard let bytes: Data = row.value else { continue }
                let checked: (value: Note, readsEveryKey: Bool)? = try? JSONBDecoder().decode(Note.self, checking: bytes)
                if checked.map({ (checked: (value: Note, readsEveryKey: Bool)) -> Database.Row.ID in .string(checked.value.id) }) != row.id {
                    problems.append("device \(index) stamped a schema on \(try TestDevice.describe(row)), whose value is not its own")
                } else if checked?.readsEveryKey != true {
                    problems.append("device \(index) stamped a schema on \(try TestDevice.describe(row)), whose value has a field the app lacks")
                }
            }
            return problems
        }

        /// Plays `steps` random changes and syncs on `count` devices over `ids`, then settles and checks them.
        ///
        /// With `onFile`, each device keeps its database in a file, as an app does, so contexts read through the
        /// write-ahead log and ``TestDevice/relaunch()`` closes and opens the file; otherwise each is in memory.
        ///
        /// With `watching`, each device's main context also has a list and a record watching it, as a view's
        /// `@Records` and `@Record` would, and after every step each must show what a fresh fetch shows: a change
        /// that tells nobody leaves them behind.
        static func converge(
            seed: UInt64, devices count: Int, ids: [String], steps: Int, onFile: Bool = false, watching: Bool = false, counts: inout [Operation: Int]
        ) async throws {
            var random: SeededGenerator = SeededGenerator(state: seed)
            let server: TestServer = TestServer()
            let folder: URL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            if onFile { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
            defer { if onFile { try? FileManager.default.removeItem(at: folder) } }
            var devices: [TestDevice] = []
            for index: Int in 0..<count {
                devices.append(onFile ? try TestDevice(server, at: folder.appending(path: "Device \(index).sqlite")) : try TestDevice(server))
            }
            // Each device's uploads whose answers have not arrived yet.
            var inFlight: [[TestDevice.Upload]] = Array(repeating: [], count: count)
            // Each device's list and record, as views keep them, made again for the database a relaunch opens.
            let sort: [SortDescriptor<Note>] = [SortDescriptor(\Note.title), SortDescriptor(\Note.id)]
            var watchers: [(database: ObjectIdentifier, list: Database.Records<Note>, record: Database.Record<Note>)?] = Array(repeating: nil, count: count)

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
                    do {
                        try device.delete(note: id)
                        trace.append("\(step): device \(index) deletes \(id)")
                    } catch Database.Failure.localMergeConflict {
                        // A draft held here checked the note out before a newer version arrived, and deleting it
                        // would lose that version's edit: the app gives up its drafts.
                        device.database.mainContext.rollback()
                        trace.append("\(step): device \(index) cannot delete \(id) over a newer edit and drops its drafts")
                    }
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
                    try await device.sync()
                    trace.append("\(step): device \(index) syncs, server at save \(server.saves)")
                case .holdAnswers:
                    inFlight[index] += try device.upload()
                    trace.append("\(step): device \(index) uploads and holds \(inFlight[index].count) answers, server at save \(server.saves)")
                case .deliverAnswers:
                    guard !inFlight[index].isEmpty else { continue }
                    let reversed: Bool = Bool.random(using: &random)
                    try device.confirm(reversed ? inFlight[index].reversed() : inFlight[index])
                    trace.append("\(step): device \(index) receives \(inFlight[index].count) held answers\(reversed ? " in reverse" : "")")
                    inFlight[index] = []
                case .relaunch:
                    // An app registers its types at launch, so merges that wait for the type settle.
                    try device.relaunch()
                    try device.register()
                    inFlight[index] = []
                    trace.append("\(step): device \(index) relaunches and registers, losing its drafts and held answers")
                case .newerField:
                    guard let latest: String = server.json(id), case .object(var fields) = try JSONRepresentation(parsing: latest) else { continue }
                    fields.removeAll { (field: (key: String, value: JSONRepresentation)) -> Bool in field.key == "color" }
                    fields.append((key: "color", value: .string("Colored at \(step)")))
                    server.write(JSONRepresentation.object(fields).description, id: id)
                    trace.append("\(step): a newer app colors \(id), server at save \(server.saves)")
                }
                counts[operation, default: 0] += 1
                if watching {
                    for (number, watched) in devices.enumerated() {
                        let context: Database.Context = watched.database.mainContext
                        if watchers[number]?.database != ObjectIdentifier(watched.database) {
                            watchers[number] = (ObjectIdentifier(watched.database), Database.Records(in: context, sortedBy: sort), Database.Record(wrappedValue: Note(id: ids[0], title: "Missing"), in: context))
                        }
                        guard let (_, list, record) = watchers[number] else { continue }
                        let fresh: [Note] = try context.fetch(Note.self, sortedBy: sort)
                        let shown: Note = try context.fetch(Note.self, id: ids[0]) ?? Note(id: ids[0], title: "Missing")
                        guard list.wrappedValue == fresh, record.wrappedValue == shown else {
                            Issue.record("Seed \(seed): device \(number)'s watchers fell behind at step \(step).\nList: \(list.wrappedValue.map(\.title))\nFresh: \(fresh.map(\.title))\nRecord: \(record.wrappedValue.title), fresh: \(shown.title)\nSteps:\n\(trace.joined(separator: "\n"))")
                            return
                        }
                    }
                }
                if dumpsRows {
                    trace.append(contentsOf: try device.rows().map { (row: Database.Row) throws -> String in "    \(try TestDevice.describe(row))" })
                    // Checked after every step, so a stamp a later step happens to clear is still caught.
                    let problems: [String] = try unprovenStamps(on: device, index)
                    guard problems.isEmpty else {
                        Issue.record("Seed \(seed) stamped an unproven schema at step \(step):\n\(problems.joined(separator: "\n"))\nSteps:\n\(trace.joined(separator: "\n"))")
                        return
                    }
                }
            }

            // Answers still in flight arrive before settling, in the order they were sent.
            for (index, device) in devices.enumerated() where !inFlight[index].isEmpty {
                try device.confirm(inFlight[index])
                trace.append("before settling: device \(index) receives \(inFlight[index].count) held answers")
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
                    try await device.sync()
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
            for device: TestDevice in devices { try await device.pull() }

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
            let served: [Note] = try server.noteIDs.compactMap { (id: String) throws -> Note? in try server.note(id) }.sorted(using: sort)
            for (index, device) in devices.enumerated() {
                if try device.notes() != served { problems.append("device \(index) lists \(try device.notes().map(\.id)), the server \(served.map(\.id))") }
                if try device.database.mainContext.fetchCount(Note.self) != served.count { problems.append("device \(index) counts other than \(served.count)") }
                if try !device.drafts().isEmpty { problems.append("device \(index) kept drafts") }
                if try !device.waiting().isEmpty { problems.append("device \(index) still has changes to send") }
                for row: Database.Row in try device.rows() where row.failure != nil || row.base != nil {
                    problems.append("device \(index) left \(try TestDevice.describe(row))")
                }
                problems += try unprovenStamps(on: device, index)
            }
            if !problems.isEmpty {
                Issue.record("Seed \(seed) did not converge after \(rounds) rounds:\n\(problems.joined(separator: "\n"))\nSteps:\n\(trace.joined(separator: "\n"))")
            }
        }

        /// Each field has one writer, so concurrent edits have an unambiguous outcome.
        /// Compute expectations from commands alone, never from a device or the server.
        @Test(arguments: [11, 27, 83] as [UInt64])
        func independentEditsSurviveRandomSyncs(seed: UInt64) async throws {
            var random = SeededGenerator(state: seed)
            let server = TestServer()
            let devices = try (0..<3).map { _ in try TestDevice(server) }
            var published = Note(id: "n1", title: "Initial")
            var intended = published
            try devices[0].insert(published)
            try await devices[0].sync()
            for device in devices { try await device.pull() }

            func publish(_ index: Int, step: Int) async throws {
                try await devices[index].sync()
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
                case 0: try await publish(index, step: step)
                case 1: try await device.pull()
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
            for index in devices.indices { try await publish(index, step: 90 + index) }
            for device in devices {
                try await device.pull()
                #expect(try device.note("n1") == intended)
                #expect(try device.waiting().isEmpty)
            }
        }

        @Test func threeDevicesMakingRandomChangesToFiveNotesConverge() async throws {
            try await Scenarios.play(iterations: 3) {
                var counts: [Operation: Int] = [:]
                for seed: UInt64 in 1...10 {
                    try await Converging.converge(seed: seed, devices: 3, ids: ["n0", "n1", "n2", "n3", "n4"], steps: 200, counts: &counts)
                }
                for operation in Operation.allCases {
                    #expect(counts[operation, default: 0] > 0, "Never executed \(operation) before settlement")
                }
            }
        }

        /// The same random play with a list and a record watching each device, which must always show what a fresh
        /// fetch shows.
        @Test func viewsWatchingThreeDevicesStayCurrent() async throws {
            var counts: [Operation: Int] = [:]
            for seed: UInt64 in 1...5 {
                try await Converging.converge(seed: seed, devices: 3, ids: ["n0", "n1", "n2", "n3", "n4"], steps: 200, watching: true, counts: &counts)
            }
        }

        @Test func twoDevicesFightingOverOneNoteConverge() async throws {
            try await Scenarios.play(iterations: 3) {
                var counts: [Operation: Int] = [:]
                for seed: UInt64 in 100...109 {
                    try await Converging.converge(seed: seed, devices: 2, ids: ["n0"], steps: 100, counts: &counts)
                }
                for operation in Operation.allCases {
                    #expect(counts[operation, default: 0] > 0, "Never executed \(operation) before settlement")
                }
            }
        }

        /// The same random play with each device's database in a file, as an app keeps it: contexts read through the
        /// write-ahead log, and a relaunch closes and opens the file.
        @Test func threeDevicesWithFilesConverge() async throws {
            try await Scenarios.play(iterations: 1) {
                var counts: [Operation: Int] = [:]
                for seed: UInt64 in 200...204 {
                    try await Converging.converge(seed: seed, devices: 3, ids: ["n0", "n1", "n2"], steps: 150, onFile: true, counts: &counts)
                }
                for operation in Operation.allCases {
                    #expect(counts[operation, default: 0] > 0, "Never executed \(operation) before settlement")
                }
            }
        }

        /// Every like is counted exactly once on the server, however the syncs, answers and relaunches fall: the
        /// expected total comes from the likes made, never from a device or the server.
        ///
        /// One note, made once and never deleted, so every like has a known place to land: equal likes on two devices
        /// from the same version, likes after lost or late answers, and answers repeated when an
        /// upload is sent again.
        @Test(arguments: [7, 19, 42, 77] as [UInt64])
        func likesAreNeverLostOrDoubled(seed: UInt64) async throws {
            try await Scenarios.play(variant: "seed \(seed)", iterations: 1) {
                var random: SeededGenerator = SeededGenerator(state: seed)
                let server: TestServer = TestServer()
                let devices: [TestDevice] = try (0..<3).map { (_: Int) throws -> TestDevice in try TestDevice(server) }
                try devices[0].insert(Note(id: "n1", title: "Likes"))
                try await devices[0].sync()
                for device: TestDevice in devices { try await device.pull() }
                var inFlight: [[TestDevice.Upload]] = Array(repeating: [], count: devices.count)
                var likes: Int = 0
                var lostAnswers: Int = 0
                for _ in 0..<120 {
                    let index: Int = Int.random(in: 0..<devices.count, using: &random)
                    let device: TestDevice = devices[index]
                    switch Int.random(in: 0..<8, using: &random) {
                    case 0, 1:
                        try device.edit(note: "n1") { $0.likes.rawValue += 1 }
                        likes += 1
                    case 2:
                        try device.draftEdit(note: "n1") { $0.likes.rawValue += 1 }
                        try device.save()
                        likes += 1
                    case 3: try await device.sync()
                    case 4: try await device.pull()
                    case 5: inFlight[index] += try device.upload()
                    case 6:
                        try device.confirm(inFlight[index])
                        inFlight[index] = []
                    default:
                        // A lost answer: the server saved, and this device never hears.
                        if !inFlight[index].isEmpty { lostAnswers += 1 }
                        inFlight[index] = []
                    }
                }
                for (index, device) in devices.enumerated() { try device.confirm(inFlight[index]) }
                for _ in 0..<3 { for device: TestDevice in devices { try await device.sync() } }
                let counted: Int? = try server.note("n1")?.likes.rawValue
                for device: TestDevice in devices {
                    #expect(try device.note("n1")?.likes.rawValue == counted, "Seed \(seed): a device disagrees with the server")
                    #expect(try device.waiting().isEmpty)
                }
                #expect(counted == likes, "Seed \(seed): \(likes) likes made, \(lostAnswers) answers lost")
            }
        }

        /// A field only a newer version of the app knows, written between this version's random edits and syncs, is
        /// never dropped: whatever this version writes, the server ends with the newer version's last value.
        @Test(arguments: [3, 31, 59] as [UInt64])
        func aFieldOnlyTheNewerAppKnowsSurvivesRandomSyncs(seed: UInt64) async throws {
            try await Scenarios.play(variant: "seed \(seed)", iterations: 1) {
                var random: SeededGenerator = SeededGenerator(state: seed)
                let server: TestServer = TestServer()
                let devices: [TestDevice] = try (0..<2).map { (_: Int) throws -> TestDevice in try TestDevice(server) }
                try devices[0].insert(Note(id: "n1", title: "Title"))
                try await devices[0].sync()
                var color: String? = nil
                for step: Int in 0..<120 {
                    let index: Int = Int.random(in: 0..<devices.count, using: &random)
                    let device: TestDevice = devices[index]
                    switch Int.random(in: 0..<9, using: &random) {
                    case 0:
                        // The newer app, on another device, syncs its own edit: the server's latest with a new color.
                        let latest: String = try #require(server.json("n1"))
                        var object: JSONRepresentation = try JSONRepresentation(parsing: latest)
                        guard case .object(var fields) = object else {
                            Issue.record("The server's note is not an object.")
                            return
                        }
                        fields.removeAll { (field: (key: String, value: JSONRepresentation)) -> Bool in field.key == "color" }
                        fields.append((key: "color", value: .string("Color \(step)")))
                        object = .object(fields)
                        server.write(object.description, id: "n1")
                        color = "Color \(step)"
                    case 1:
                        guard try device.note("n1") != nil else { continue }
                        try device.edit(note: "n1") { $0.title = "Title \(step)" }
                    case 2:
                        guard try device.note("n1") != nil else { continue }
                        try device.edit(note: "n1") { $0.body = "Body \(step)" }
                    case 3:
                        guard try device.note("n1") != nil else { continue }
                        try device.edit(note: "n1") { $0.likes.rawValue += 1 }
                    case 4:
                        guard try device.note("n1") != nil else { continue }
                        try device.draftEdit(note: "n1") { $0.title = "Drafted \(step)" }
                    case 5: try device.save()
                    case 6: try await device.pull()
                    case 7:
                        try device.relaunch()
                        try device.register()
                    default: try await device.sync()
                    }
                }
                for _ in 0..<2 {
                    for device: TestDevice in devices {
                        try device.save()
                        try await device.sync()
                    }
                }
                for device: TestDevice in devices { try await device.pull() }
                #expect(color != nil, "Seed \(seed) never ran the newer app")
                let document: JSONRepresentation = try JSONRepresentation(parsing: try #require(server.json("n1")))
                guard case .object(let fields) = document else {
                    Issue.record("The server's note is not an object.")
                    return
                }
                let stored: JSONRepresentation? = fields.first { (field: (key: String, value: JSONRepresentation)) -> Bool in field.key == "color" }?.value
                #expect(stored == color.map { (color: String) -> JSONRepresentation in .string(color) }, "Seed \(seed)")
                for device: TestDevice in devices {
                    #expect(try device.note("n1") == (try server.note("n1")))
                }
            }
        }

        /// One device likes while the others only read and sync, with answers held, delivered late or in reverse, and
        /// relaunches from its file between. Held answers always arrive before the liker's next pull or relaunch: the
        /// other likes test covers answers that arrive after a pull, or never. No two likes start from the same
        /// version either.
        @Test(arguments: [5, 23, 61] as [UInt64])
        func likesFromOneDeviceAreCountedExactly(seed: UInt64) async throws {
            try await Scenarios.play(variant: "seed \(seed)", iterations: 1) {
                try await Scenarios.onFile { (url: URL) async throws -> Void in
                    var random: SeededGenerator = SeededGenerator(state: seed)
                    let server: TestServer = TestServer()
                    let liker: TestDevice = try TestDevice(server, at: url)
                    let readers: [TestDevice] = try (0..<2).map { (_: Int) throws -> TestDevice in try TestDevice(server) }
                    try liker.insert(Note(id: "n1", title: "Likes"))
                    try await liker.sync()
                    var inFlight: [TestDevice.Upload] = []
                    var likes: Int = 0
                    for _ in 0..<120 {
                        switch Int.random(in: 0..<8, using: &random) {
                        case 0, 1:
                            try liker.edit(note: "n1") { $0.likes.rawValue += 1 }
                            likes += 1
                        case 2:
                            try liker.confirm(inFlight)
                            inFlight = []
                            try await liker.sync()
                        case 3: inFlight += try liker.upload()
                        case 4:
                            try liker.confirm(Bool.random(using: &random) ? inFlight.reversed() : inFlight)
                            inFlight = []
                        case 5:
                            try liker.confirm(inFlight)
                            try liker.relaunch()
                            try liker.register()
                            inFlight = []
                        default:
                            try await readers[Int.random(in: 0..<readers.count, using: &random)].sync()
                        }
                    }
                    try liker.confirm(inFlight)
                    try await liker.sync()
                    for reader: TestDevice in readers { try await reader.sync() }
                    #expect(try server.note("n1")?.likes.rawValue == likes, "Seed \(seed)")
                    #expect(try liker.note("n1")?.likes.rawValue == likes)
                    for reader: TestDevice in readers { #expect(try reader.note("n1")?.likes.rawValue == likes) }
                }
            }
        }
    }
}
