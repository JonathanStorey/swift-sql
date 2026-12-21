import Foundation
@testable import SQL
import Testing
import Versioning

extension Scenarios {
    @Suite struct Assets {
        private struct Page: Codable, Identifiable {
            var id: Int = 1
            @Asset var scan: Data? = nil
            @Asset var drawing: Drawing? = nil
        }

        private struct Drawing: RawRepresentable, Mergeable {
            var rawValue: Data

            func merging(with theirs: Drawing, from base: Drawing) throws(MergeConflict) -> Drawing {
                Drawing(rawValue: rawValue + theirs.rawValue.dropFirst(base.rawValue.count))
            }
        }

        @Test func theFileIsCopiedOnlyWhenTheDraftSaves() throws {
            try Scenarios.play {
                try Scenarios.onFile { (url: URL) throws -> Void in
                    // Release the context's attached reader before moving the SQLite file.
                    do {
                        let database: Database = try Database(at: url)
                        let context: Database.Context = database.mainContext
                        let source: URL = url.appendingPathExtension("scan")
                        try Data([1]).write(to: source)
                        var page: Page = Page()
                        page.$scan = source
                        context.insert(page)
                        #expect(try context.fetch(Page.self, id: 1)?.$scan == source)
                        context.rollback()
                        #expect(!FileManager.default.fileExists(atPath: database.assets.path()))
                        context.insert(page)
                        try Data([2]).write(to: source)
                        try context.save()
                        #expect(try Data(contentsOf: source) == Data([2]))
                        try FileManager.default.removeItem(at: source)
                        let stored: Page = try #require(try context.fetch(Page.self, id: 1))
                        #expect(stored.scan == Data([2]))
                        #expect(stored.$scan?.lastPathComponent == Data([2]).assetName)
                        context.insert(stored)
                        context.insert(Page(id: 2, scan: Data([2])))
                        try context.save()
                        #expect(try FileManager.default.contentsOfDirectory(atPath: database.assets.path()) == [Data([2]).assetName])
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

        @Test func aFailedCopyLeavesTheDraftReadyToRetry() throws {
            try Scenarios.play {
                try Scenarios.onFile { (url: URL) throws -> Void in
                    let database: Database = try Database(at: url)
                    let context: Database.Context = database.mainContext
                    let other: Database.Context = Database.Context(database)
                    context.insert(Page(scan: Data([7])))
                    // A file in place of the directory prevents the copy.
                    let obstacle: URL = url.appendingPathExtension("assets")
                    try Data().write(to: obstacle)
                    #expect(throws: (any Error).self) { try context.save() }
                    #expect(try other.fetch(Page.self, id: 1) == nil)
                    #expect(try context.fetch(Page.self, id: 1)?.scan == Data([7]))
                    try FileManager.default.removeItem(at: obstacle)
                    try context.save()
                    #expect(try other.fetch(Page.self, id: 1)?.scan == Data([7]))
                }
            }
        }

        @Test func reopeningKeepsAnUploadUntilItsAnswerArrives() throws {
            try Scenarios.play {
                try Scenarios.onFile { (url: URL) throws -> Void in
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
                    let first: URL = reopened.assets.appending(path: Data([1]).assetName)
                    #expect(try Data(contentsOf: first) == Data([1]))
                    try reopened.mainContext.insert(conflicted: pending.row, type: pending.type)
                    try reopened.mainContext.save()
                    try reopened.close()
                    let final: Database = try Database(at: url)
                    #expect(!FileManager.default.fileExists(atPath: first.path()))
                    #expect(try final.mainContext.fetch(Page.self, id: 1)?.scan == Data([2]))
                }
            }
        }

        @Test func concurrentDrawingsMergeIntoANewManagedFile() throws {
            try Scenarios.play {
                let database: Database = try Database()
                let first: Database.Context = database.mainContext
                let second: Database.Context = Database.Context(database)
                first.insert(Page(drawing: Drawing(rawValue: Data([1]))))
                try first.save()
                first.insert(Page(drawing: Drawing(rawValue: Data([1, 2]))))
                second.insert(Page(drawing: Drawing(rawValue: Data([1, 3]))))
                try second.save()
                try first.save()
                let page: Page = try #require(try first.fetch(Page.self, id: 1))
                #expect(page.drawing?.rawValue == Data([1, 2, 3]))
                #expect(page.$drawing == database.assets.appending(path: Data([1, 2, 3]).assetName))
            }
        }
    }
}
