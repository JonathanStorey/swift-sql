import Dispatch
import Foundation
@testable import SQL
import Synchronization
import Testing
import Versioning
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// Model a first download of unregistered records into an empty table.
/// Zero models the former eager save. One streams each row directly. Larger sizes buffer chunks
/// under one writer transaction. A failed page leaves all drafts for retry.
private enum PageError: Error { case interrupted }

private func copyPage(_ db: Database, from inbox: Database.Context, batch: Int, interrupt: Bool = false) throws -> Double {
    try inbox.drafts.connection.withLock { drafts in
        let eager = batch == 0 ? try drafts.fetch(in: "Note") : []
        let start = DispatchTime.now().uptimeNanoseconds
        try db.transaction { writer in
            func persist(_ item: Database.Row) throws {
                let stored = try writer.fetch(id: item.id, in: "Note")
                try writer.persist(item, over: stored, in: "Note")
            }
            func write(_ rows: [Database.Row]) throws {
                for item in rows { try persist(item) }
                if interrupt { throw PageError.interrupted }
            }
            if batch == 0 { return try write(eager) }
            let cursor = try drafts.statement("SELECT schema, modified, failure, ours, theirs, base, tag, id FROM main.Note")
            defer { sqlite3_reset(cursor) }
            var rows: [Database.Row] = []
            var code = sqlite3_step(cursor)
            while code == SQLITE_ROW {
                let item = row(try rowID(cursor, 7), from: cursor)
                if batch == 1 {
                    try persist(item)
                    if interrupt { throw PageError.interrupted }
                } else {
                    rows.append(item)
                    if rows.count == batch {
                        try write(rows)
                        rows.removeAll(keepingCapacity: true)
                    }
                }
                code = sqlite3_step(cursor)
            }
            guard code == SQLITE_DONE else { throw DatabaseError(code: code, handle: drafts.handle!) }
            if !rows.isEmpty { try write(rows) }
        }
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
    }
}

@Test(arguments: [0, 1, 2])
func atomicPageRetry(batch: Int) throws {
    let db = try Database()
    let inbox = Database.Context(db)
    for i in 0..<5 {
        try inbox.insert(json: #"{"id":"\#(i)","title":"ok","body":"","likes":0}"#, id: .string(String(i)), tag: Data([1]), type: "Note")
    }
    #expect(throws: PageError.interrupted) { try copyPage(db, from: inbox, batch: batch, interrupt: true) }
    #expect(try db.mainContext.fetchCount(Note.self) == 0)
    _ = try copyPage(db, from: inbox, batch: batch)
    #expect(try db.mainContext.fetch(Note.self).map(\.id).sorted() == ["0", "1", "2", "3", "4"])
}

#if os(Linux) || canImport(Darwin)
private func peakMiB() throws -> Double {
    var usage = rusage()
    #if os(Linux)
    try #require(getrusage(Int32(RUSAGE_SELF.rawValue), &usage) == 0)
    return Double(usage.ru_maxrss) / 1024
    #else
    try #require(getrusage(RUSAGE_SELF, &usage) == 0)
    return Double(usage.ru_maxrss) / 1048576
    #endif
}

/// Run each configuration in its own process because peak RSS never resets.
@Test(.enabled(if: ProcessInfo.processInfo.environment["PAGE_BATCH"] != nil))
func atomicPageMemory() throws {
    let env = ProcessInfo.processInfo.environment
    let batch = try #require(Int(env["PAGE_BATCH"] ?? ""))
    let kib = try #require(Int(env["PAGE_KIB"] ?? "1"))
    try #require([0, 1, 100, 500, 2000].contains(batch) && [1, 100].contains(kib))
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let db = try Database(at: folder.appendingPathComponent("page.sqlite"))
    let inbox = Database.Context(db)
    let body = String(repeating: "x", count: kib * 1024)
    for i in 0..<2500 {
        try inbox.insert(json: #"{"id":"\#(i)","title":"ok","body":"\#(body)","likes":0}"#, id: .string(String(i)), tag: Data([1]), type: "Note")
    }
    let staged = try peakMiB()
    let start = DispatchTime.now().uptimeNanoseconds
    if env["PAGE_SAVE"] == "1" {
        try inbox.save()
        let total = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        let peak = try peakMiB()
        #expect(try db.mainContext.fetchCount(Note.self) == 2500)
        #expect(try db.mainContext.fetch(Note.self, id: "2499")?.body == body)
        print("SAVE \(kib) \(staged) \(peak) \(total)")
        return
    }
    let writer = try copyPage(db, from: inbox, batch: batch)
    let total = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
    let peak = try peakMiB()
    #expect(try db.mainContext.fetchCount(Note.self) == 2500)
    #expect(try db.mainContext.fetch(Note.self, id: "2499")?.body == body)
    print("PAGE \(kib) \(batch) \(staged) \(peak) \(writer) \(total)")
}
#endif
