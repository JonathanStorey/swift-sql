#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation
@testable import SQL
import Testing
import Versioning

/// Bytes that merge by appending what each side added after the base.
private struct Drawing: RawRepresentable, Equatable, Mergeable {
    var rawValue: Data

    func merging(with theirs: Drawing, from base: Drawing) throws(MergeConflict) -> Drawing {
        Drawing(rawValue: rawValue + theirs.rawValue.dropFirst(base.rawValue.count))
    }
}

private struct AttachedNote: Codable, Hashable {
    @Asset var attachment: Data? = nil
    @Asset var drawing: Drawing? = nil
}

private func file(containing text: String) throws -> URL {
    let url: URL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data(text.utf8).write(to: url)
    return url
}

@Suite struct AssetTests {
    private let bytes: Data = Data("hello".utf8)

    // MARK: Reading and writing

    @Test func settingDataWritesAFile() throws {
        var note: AttachedNote = AttachedNote()
        note.attachment = bytes
        let url: URL = try #require(note.$attachment)
        #expect(url.isFileURL)
        #expect(try Data(contentsOf: url) == bytes)
        #expect(note.attachment == bytes)
    }

    @Test func memberwiseInitWritesAFile() {
        let note: AttachedNote = AttachedNote(attachment: bytes)
        #expect(note.$attachment != nil)
        #expect(note.attachment == bytes)
    }

    @Test func settingTheURLReadsThatFile() throws {
        let url: URL = try file(containing: "hello")
        var note: AttachedNote = AttachedNote()
        note.$attachment = url
        #expect(note.$attachment == url)
        #expect(note.attachment == bytes)
    }

    @Test func readsTheFileWhenAccessed() throws {
        let url: URL = try file(containing: "hello")
        var note: AttachedNote = AttachedNote()
        note.$attachment = url
        try Data("changed".utf8).write(to: url)
        #expect(note.attachment == Data("changed".utf8))
    }

    @Test func aMissingFileReadsAsNil() {
        var note: AttachedNote = AttachedNote()
        note.$attachment = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        #expect(note.attachment == nil)
    }

    @Test func settingNilClearsTheURL() {
        var note: AttachedNote = AttachedNote(attachment: bytes)
        note.attachment = nil
        #expect(note.$attachment == nil)
    }

    @Test func aValueReadsAndWritesThroughItsBytes() {
        var note: AttachedNote = AttachedNote()
        note.drawing = Drawing(rawValue: Data([4]))
        #expect(note.drawing == Drawing(rawValue: Data([4])))
        #expect(note.$drawing.map { try? Data(contentsOf: $0) } == Data([4]))
    }

    // MARK: Coding

    @Test func encodesTheURL() throws {
        let url: URL = try file(containing: "hello")
        var note: AttachedNote = AttachedNote()
        note.$attachment = url
        #expect(try JSONRepresentation(note) == ["attachment": .string(url.absoluteString)])
        let decoded: AttachedNote = try JSONDecoder().decode(AttachedNote.self, from: JSONEncoder().encode(note))
        #expect(decoded == note)
        #expect(decoded.attachment == bytes)
    }

    @Test func leavesOutNil() throws {
        #expect(try JSONRepresentation(AttachedNote()) == [:])
        for text in ["{}", #"{"attachment":null}"#] {
            #expect(try JSONDecoder().decode(AttachedNote.self, from: Data(text.utf8)).$attachment == nil)
        }
    }

    @Test func theSchemaMarksAnOptionalAsset() throws {
        let text: String = try JSONSchema(for: AttachedNote.self).description
        #expect(text.contains(#""attachment":{"type":"string","format":"uri-reference","x-asset":true}"#), "\(text)")
        #expect(!text.contains(#""required""#), "An asset is optional.")
    }

    @Test func aNestedAssetCannotBeARecordField() {
        struct Folder: Codable {
            var notes: [AttachedNote]
        }
        #expect(throws: DecodingError.self) { try Database.schema(for: Folder.self) }
    }

    @Test func anInMemoryStoreReleasesItsCopies() throws {
        struct Page: Codable, Identifiable {
            var id: Int = 1
            @Asset var scan: Data? = nil
        }
        let folder: URL
        do {
            let database: Database = try Database()
            folder = database.assetsDirectory
            database.mainContext.insert(Page(scan: bytes))
            try database.mainContext.save()
            #expect(try Data(contentsOf: folder.appending(path: bytes.assetName)) == bytes)
        }
        #expect(!FileManager.default.fileExists(atPath: folder.path()))
    }

    @Test func onlyAChecksumsNameIsAnAssetName() {
        let name: String = bytes.assetName
        #expect(name.isAssetName)
        #expect(UUID().uuidString.appending(".asset").isAssetName)
        #expect(!name.lowercased().isAssetName)
        #expect(!("." + name).isAssetName)
        #expect(!name.replacingOccurrences(of: "-", with: "0").isAssetName)
        #expect(!String(name.dropLast()).isAssetName)
        #expect(!"notes.txt".isAssetName)
    }

    // MARK: Merging

    @Test func assetsWithTheSameBytesDoNotConflict() throws {
        let base: Asset<Data> = Asset<Data>(file: try file(containing: "base"))
        let ours: Asset<Data> = Asset<Data>(file: try file(containing: "same"))
        let theirs: Asset<Data> = Asset<Data>(file: try file(containing: "same"))
        #expect(try ours.merging(with: theirs, from: base) == ours)
        #expect(try ours.merging(with: theirs) == ours)
    }

    @Test func anAssetKeepsTheSideThatChangedIt() throws {
        let base: Asset<Data> = Asset<Data>(file: try file(containing: "base"))
        let copy: Asset<Data> = Asset<Data>(file: try file(containing: "base"))
        let theirs: Asset<Data> = Asset<Data>(file: try file(containing: "theirs"))
        #expect(try copy.merging(with: theirs, from: base) == theirs, "A copy of the base's bytes is unchanged.")
        #expect(try theirs.merging(with: copy, from: base) == theirs)
    }

    @Test func differentDataConflicts() throws {
        let base: Asset<Data> = Asset<Data>(file: try file(containing: "base"))
        let ours: Asset<Data> = Asset<Data>(file: try file(containing: "ours"))
        let theirs: Asset<Data> = Asset<Data>(file: try file(containing: "theirs"))
        #expect(throws: MergeConflict()) { try ours.merging(with: theirs, from: base) }
        #expect(throws: MergeConflict()) { try ours.merging(with: Asset<Data>()) }
    }

    @Test func filesNamedForTheirBytesCompareWithoutBeingRead() throws {
        // None of these files exists: a server version whose file has not arrived yet.
        let folder: URL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        func asset(_ bytes: [UInt8]) -> Asset<Data> { Asset<Data>(file: folder.appending(path: Data(bytes).assetName)) }
        #expect(try asset([1]).merging(with: asset([2]), from: asset([1])) == asset([2]))
        #expect(try asset([2]).merging(with: asset([1]), from: asset([1])) == asset([2]))
        #expect(try asset([2]).merging(with: asset([2]), from: asset([1])) == asset([2]))
        #expect(throws: MergeConflict()) { try asset([2]).merging(with: asset([3]), from: asset([1])) }
    }

    @Test func aMergeableValueMergesTheBytesOfAllThreeFiles() throws {
        let base: Asset<Drawing> = Asset(wrappedValue: Drawing(rawValue: Data([1])))
        let ours: Asset<Drawing> = Asset(wrappedValue: Drawing(rawValue: Data([1, 2])))
        let theirs: Asset<Drawing> = Asset(wrappedValue: Drawing(rawValue: Data([1, 3])))
        let merged: Asset<Drawing> = try ours.merging(with: theirs, from: base)
        #expect(merged.wrappedValue == Drawing(rawValue: Data([1, 2, 3])))
        #expect(merged.projectedValue != ours.projectedValue)
    }

    // MARK: Counting uses

    private struct Page: Codable, Identifiable {
        var id: String = "p1"
        @Asset var scan: Data? = nil
    }

    /// How many versions name each file, as `_assets` keeps it, for the files `bytes` would name.
    private func uses(_ bytes: [Data], in database: Database) throws -> [Int] {
        try database.transaction { (connection: inout Database.Connection) throws -> [Int] in
            guard let statement: OpaquePointer = try connection.statement(ifTablesExist: #"SELECT uses FROM main."_assets" WHERE name = ?1"#) else {
                return bytes.map { (_: Data) -> Int in -1 }
            }
            return bytes.map { (data: Data) -> Int in
                defer { sqlite3_reset(statement) }
                sqlite3_bind_text(statement, 1, data.assetName, -1, Database.Connection.transient)
                return sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int64(statement, 0)) : -1
            }
        }
    }

    /// Each write counts the files a row's versions name, so a file no version names reads 0, which is all an
    /// open looks for.
    @Test func eachWriteCountsTheVersionsNamingAFile() throws {
        let url: URL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let database: Database = try Database(at: url)
        let context: Database.Context = database.mainContext
        let (one, two): (Data, Data) = (Data([1]), Data([2]))
        context.insert(Page(scan: one))
        context.insert(Page(id: "p2", scan: one))
        try context.save()
        #expect(try uses([one, two], in: database) == [2, -1], "Two rows name it.")
        context.insert(Page(scan: two))
        try context.save()
        #expect(try uses([one, two], in: database) == [1, 1])
        context.delete(Page.self, id: "p2")
        context.delete(Page.self, id: "p1")
        try context.save()
        #expect(try uses([one, two], in: database) == [0, 0])
        try database.close()
        let reopened: Database = try Database(at: url)
        #expect(try uses([one, two], in: reopened) == [-1, -1], "The open removed both, and their counts.")
        #expect(!FileManager.default.fileExists(atPath: reopened.assetsDirectory.appending(path: one.assetName).path()))
    }

    /// A row downloaded before its type registered, into a table with no triggers, is counted once the type
    /// registers, so the next open keeps the file it names.
    @Test func rowsWrittenBeforeTheTypeRegistersAreCountedWhenItDoes() throws {
        let url: URL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let database: Database = try Database(at: url)
        let inbox: Database.Context = Database.Context(database)
        let name: String = Data([3]).assetName
        try inbox.insert(json: #"{"id":"p1","scan":"\#(name)"}"#, id: .string("p1"), tag: Data([1]), type: Database.tableName(for: Page.self))
        try inbox.save()
        #expect(try uses([Data([3])], in: database) == [-1], "No table of counts yet.")
        try database.register(Page.self)
        #expect(try uses([Data([3])], in: database) == [1])
    }

    /// A file a deleted row of a registered type shared with a row of a type not registered since it was written,
    /// whose table counts nothing, is kept by the next open, which reads that table for the names it would remove.
    @Test func aFileAnUncountedRowNamesIsKept() throws {
        struct Sheet: Codable, Identifiable {
            var id: String = "s1"
            @Asset var scan: Data? = nil
        }
        let url: URL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let database: Database = try Database(at: url)
        let bytes: Data = Data([4])
        let inbox: Database.Context = Database.Context(database)
        try inbox.insert(json: #"{"id":"s1","scan":"\#(bytes.assetName)"}"#, id: .string("s1"), tag: Data([1]), type: Database.tableName(for: Sheet.self))
        try inbox.save()
        let context: Database.Context = database.mainContext
        context.insert(Page(scan: bytes))
        try context.save()
        context.delete(Page.self, id: "p1")
        try context.save()
        #expect(try uses([bytes], in: database) == [0], "Only the page counted, and it is gone.")
        try database.close()
        let reopened: Database = try Database(at: url)
        #expect(FileManager.default.fileExists(atPath: reopened.assetsDirectory.appending(path: bytes.assetName).path()), "The sheet still names it.")
        #expect(try uses([bytes], in: reopened) == [-1])
        try reopened.register(Sheet.self)
        #expect(try uses([bytes], in: reopened) == [1], "Counted once its type registers.")
    }
}
