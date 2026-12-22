import Foundation
@testable import SQL
import Synchronization
import Testing
import Versioning

extension Scenarios {
    /// `@Asset` files: copied into the database's folder only when a draft saves, sent to the server by name, merged,
    /// and removed at a launch once no version names them.
    @Suite struct Assets {
        private struct Page: Codable, Identifiable {
            var id: String = "p1"
            var title: String = ""
            @Asset var scan: Data? = nil
            @Asset var drawing: Drawing? = nil
        }

        private struct Drawing: RawRepresentable, Mergeable {
            var rawValue: Data

            func merging(with theirs: Drawing, from base: Drawing) throws(MergeConflict) -> Drawing {
                Drawing(rawValue: rawValue + theirs.rawValue.dropFirst(base.rawValue.count))
            }
        }

        @Test func theFileIsCopiedOnlyWhenTheDraftSaves() async throws {
            try await Scenarios.play {
                try await Scenarios.onFile { (url: URL) async throws -> Void in
                    // Release the context's attached reader before moving the SQLite file.
                    do {
                        let database: Database = try Database(at: url)
                        let context: Database.Context = database.mainContext
                        let source: URL = url.appendingPathExtension("scan")
                        try Data([1]).write(to: source)
                        var page: Page = Page()
                        page.$scan = source
                        context.insert(page)
                        #expect(try context.fetch(Page.self, id: "p1")?.$scan == source)
                        context.rollback()
                        #expect(!FileManager.default.fileExists(atPath: database.assetsDirectory.path()))
                        context.insert(page)
                        try Data([2]).write(to: source)
                        try context.save()
                        #expect(try Data(contentsOf: source) == Data([2]))
                        try FileManager.default.removeItem(at: source)
                        let stored: Page = try #require(try context.fetch(Page.self, id: "p1"))
                        #expect(stored.scan == Data([2]))
                        #expect(stored.$scan?.lastPathComponent == Data([2]).assetName)
                        context.insert(stored)
                        context.insert(Page(id: "p2", scan: Data([2])))
                        try context.save()
                        #expect(try FileManager.default.contentsOfDirectory(atPath: database.assetsDirectory.path()).filter { !$0.hasPrefix(".") } == [Data([2]).assetName])
                        try database.close()
                    }
                    try Database(at: url).close()
                    let moved: URL = url.appendingPathExtension("moved")
                    try FileManager.default.moveItem(at: url, to: moved)
                    try FileManager.default.moveItem(at: url.appendingPathExtension("assets"), to: moved.appendingPathExtension("assets"))
                    let reopened: Database = try Database(at: moved)
                    #expect(try reopened.mainContext.fetch(Page.self).map(\.scan) == [Data([2]), Data([2])])
                }
            }
        }

        @Test func aFailedCopyLeavesTheDraftReadyToRetry() async throws {
            try await Scenarios.play {
                try await Scenarios.onFile { (url: URL) async throws -> Void in
                    let database: Database = try Database(at: url)
                    let context: Database.Context = database.mainContext
                    let other: Database.Context = Database.Context(database)
                    context.insert(Page(scan: Data([7])))
                    // A file in place of the directory prevents the copy.
                    let obstacle: URL = url.appendingPathExtension("assets")
                    try Data().write(to: obstacle)
                    #expect(throws: (any Error).self) { try context.save() }
                    #expect(try other.fetch(Page.self, id: "p1") == nil)
                    #expect(try context.fetch(Page.self, id: "p1")?.scan == Data([7]))
                    try FileManager.default.removeItem(at: obstacle)
                    try context.save()
                    #expect(try other.fetch(Page.self, id: "p1")?.scan == Data([7]))
                }
            }
        }

        @Test func reopeningKeepsAnUploadUntilItsAnswerArrives() async throws {
            try await Scenarios.play {
                try await Scenarios.onFile { (url: URL) async throws -> Void in
                    let database: Database = try Database(at: url)
                    let context: Database.Context = database.mainContext
                    context.insert(Page(scan: Data([1])))
                    try context.save()
                    let pending: (type: String, row: Database.Row) = try #require(try context.fetchPending().first)
                    let json: String = try #require(try pending.row.upload?.json)
                    #expect(json.contains(Data([1]).assetName))
                    #expect(!json.contains("file:"))
                    context.insert(Page(scan: Data([2])))
                    try context.save()
                    try database.close()
                    let reopened: Database = try Database(at: url)
                    let first: URL = reopened.assetsDirectory.appending(path: Data([1]).assetName)
                    #expect(try Data(contentsOf: first) == Data([1]))
                    try reopened.mainContext.insert(conflicted: pending.row, type: pending.type)
                    try reopened.mainContext.save()
                    try reopened.close()
                    let final: Database = try Database(at: url)
                    #expect(!FileManager.default.fileExists(atPath: first.path()))
                    #expect(try final.mainContext.fetch(Page.self, id: "p1")?.scan == Data([2]))
                }
            }
        }

        @Test func concurrentDrawingsMergeIntoANewManagedFile() async throws {
            try await Scenarios.play {
                let database: Database = try Database()
                let first: Database.Context = database.mainContext
                let second: Database.Context = Database.Context(database)
                first.insert(Page(drawing: Drawing(rawValue: Data([1]))))
                try first.save()
                first.insert(Page(drawing: Drawing(rawValue: Data([1, 2]))))
                second.insert(Page(drawing: Drawing(rawValue: Data([1, 3]))))
                try second.save()
                try first.save()
                let page: Page = try #require(try first.fetch(Page.self, id: "p1"))
                #expect(page.drawing?.rawValue == Data([1, 2, 3]))
                #expect(page.$drawing == database.assetsDirectory.appending(path: Data([1, 2, 3]).assetName))
            }
        }

        /// The server stores only the file's name. Another device reads `nil` until its adapter places the file in
        /// the database's folder, as it would download a CloudKit `CKAsset`, and then reads the bytes.
        @Test func anAssetReachesAnotherDeviceByNameAndReadsOnceItsFileArrives() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server)
                let tablet: TestDevice = try TestDevice(server)
                let scan: Data = Data([1, 2, 3])
                phone.database.mainContext.insert(Page(scan: scan))
                try phone.save()
                try await phone.sync()
                let json: String = try #require(server.json("p1", type: Self.table))
                #expect(json.contains(scan.assetName))
                #expect(!json.contains("file:"))
                try await tablet.pull()
                let arrived: Page = try #require(try tablet.database.mainContext.fetch(Page.self, id: "p1"))
                let file: URL = tablet.database.assetsDirectory.appending(path: scan.assetName)
                #expect(arrived.$scan == file)
                #expect(arrived.scan == nil)
                try FileManager.default.createDirectory(at: tablet.database.assetsDirectory, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: phone.database.assetsDirectory.appending(path: scan.assetName), to: file)
                #expect(try tablet.database.mainContext.fetch(Page.self, id: "p1")?.scan == scan)
            }
        }

        /// A server that carries files takes an asset's file from the session as it uploads the record, and hands it
        /// back with the record to another device, whose save copies it into its folder: that device reads the bytes,
        /// and keeps the file across a launch.
        @Test func anAssetsFileTravelsWithItsRecordThroughTheServer() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer(carriesFiles: true)
                let phone: TestDevice = try TestDevice(server)
                let scan: Data = Data([4, 5, 6])
                phone.database.mainContext.insert(Page(title: "Scanned", scan: scan))
                try phone.save()
                try await phone.sync()
                #expect(server.state.withLock { (state: inout TestServer.State) -> Data? in state.files[scan.assetName] } == scan)
                try await Scenarios.onFile { (url: URL) async throws -> Void in
                    let tablet: TestDevice = try TestDevice(server, at: url)
                    try await tablet.sync()
                    #expect(try tablet.database.mainContext.fetch(Page.self, id: "p1")?.scan == scan)
                    try tablet.relaunch()
                    #expect(try tablet.database.mainContext.fetch(Page.self, id: "p1")?.scan == scan, "The launch kept the downloaded file.")
                    try tablet.database.register(Page.self)
                    try tablet.relaunch()
                    #expect(try tablet.database.mainContext.fetch(Page.self, id: "p1")?.scan == scan, "Counted once registered, and kept.")
                }
            }
        }

        /// A file replaced on one device merges with a title edited on another that never received the new file:
        /// names compare without their files, so the merge keeps both changes and uploads the new file's name.
        @Test func aFileReplacedElsewhereMergesWithAnEditHereBeforeItArrives() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server)
                let tablet: TestDevice = try TestDevice(server)
                phone.database.mainContext.insert(Page(title: "A", scan: Data([1])))
                try phone.save()
                try await phone.sync()
                try await tablet.pull()
                var replaced: Page = try #require(try tablet.database.mainContext.fetch(Page.self, id: "p1"))
                replaced.scan = Data([2])
                tablet.database.mainContext.insert(replaced)
                try tablet.save()
                try await tablet.sync()
                var edited: Page = try #require(try phone.database.mainContext.fetch(Page.self, id: "p1"))
                edited.title = "B"
                phone.database.mainContext.insert(edited)
                try phone.save()
                try await phone.sync()
                let merged: Page = try #require(try phone.database.mainContext.fetch(Page.self, id: "p1"))
                #expect(merged.title == "B")
                #expect(merged.$scan?.lastPathComponent == Data([2]).assetName)
                #expect(merged.scan == nil, "The new file has not reached this device.")
                try await tablet.pull()
                let settled: Page = try #require(try tablet.database.mainContext.fetch(Page.self, id: "p1"))
                #expect(settled.title == "B")
                #expect(settled.scan == Data([2]))
            }
        }

        /// A launch removes the file no version names anymore, a copy a rolled-back save left, and a partial copy, and keeps
        /// the current file and any other file in the folder, without reading any row.
        @Test func aLaunchRemovesFilesNoVersionNames() async throws {
            try await Scenarios.play {
                try await Scenarios.onFile { (url: URL) async throws -> Void in
                    let server: TestServer = TestServer()
                    let phone: TestDevice = try TestDevice(server, at: url)
                    phone.database.mainContext.insert(Page(scan: Data([1])))
                    try phone.save()
                    try await phone.sync()
                    var page: Page = try #require(try phone.database.mainContext.fetch(Page.self, id: "p1"))
                    page.scan = Data([2])
                    phone.database.mainContext.insert(page)
                    try phone.save()
                    try await phone.sync()
                    let folder: URL = phone.database.assetsDirectory
                    let partial: URL = folder.appending(path: ".copies/." + UUID().uuidString)
                    let other: URL = folder.appending(path: "notes.txt")
                    try Data([3]).write(to: partial)
                    try Data([4]).write(to: other)
                    // A copy whose save rolled back: its file and the name the save left in `.copies`.
                    let rolledBack: String = Data([5]).assetName
                    try Data([5]).write(to: folder.appending(path: rolledBack))
                    try Data().write(to: folder.appending(path: ".copies/" + rolledBack))
                    #expect(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path())) == [Data([1]).assetName, Data([2]).assetName, rolledBack, "notes.txt", ".copies"])
                    try phone.relaunch()
                    let kept: Set<String> = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path()))
                    #expect(kept == [Data([2]).assetName, "notes.txt", ".copies"])
                    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: ".copies").path()).isEmpty)
                    #expect(try phone.database.mainContext.fetch(Page.self, id: "p1")?.scan == Data([2]))
                }
            }
        }

        /// A launch while another process holds the write lock, such as the app's extension saving, opens at once
        /// and removes nothing; the next launch removes the unused file.
        @Test func aLaunchDuringAnotherProcesssSaveOpensWithoutWaiting() async throws {
            try await Scenarios.play {
                try await Scenarios.onFile { (url: URL) async throws -> Void in
                    let app: Database = try Database(at: url)
                    app.mainContext.insert(Page(scan: Data([9])))
                    try app.mainContext.save()
                    let unused: URL = app.assetsDirectory.appending(path: Data([9]).assetName)
                    var page: Page = try #require(try app.mainContext.fetch(Page.self, id: "p1"))
                    page.scan = Data([1])
                    app.mainContext.insert(page)
                    try app.mainContext.save()
                    try app.transaction(immediate: true) { (_: inout Database.Connection) throws -> Void in
                        let clock: ContinuousClock = ContinuousClock()
                        let opening: Duration = try clock.measure { try Database(at: url).close() }
                        #expect(opening < .seconds(1))
                        #expect(FileManager.default.fileExists(atPath: unused.path()))
                    }
                    try Database(at: url).close()
                    #expect(!FileManager.default.fileExists(atPath: unused.path()))
                    #expect(try app.mainContext.fetch(Page.self, id: "p1")?.scan == Data([1]))
                }
            }
        }

        private static let table: String = Database.tableName(for: Page.self)
    }
}
