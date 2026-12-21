import Dispatch
import Synchronization
import Versioning
import Foundation
@testable import SQL
import Testing
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// An experiment, not a guarded benchmark: the upload backlog on file-backed queues, with the split `ready` and
/// `waiting` indexes against the single index they replaced (#49, #50). Not run in CI.
///
///     BENCHMARK_EXPERIMENTS=1 swift test -c release -Xswiftc -enable-testing --filter backlogIndexes
@Test(.enabled(if: ProcessInfo.processInfo.environment["BENCHMARK_EXPERIMENTS"] == "1"))
func backlogIndexes() throws {
    for edits in [200, 10_000, 20_000] {
        for blocked in [0, edits / 2] {
            for split in [false, true] {
                try measureBacklog(edits: edits, blocked: blocked, split: split)
            }
        }
    }
}

private func measureBacklog(edits: Int, blocked: Int, split: Bool) throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("notes.sqlite")
    let db = try Database(at: file)
    func execute(_ sql: String) throws {
        try db.connection.withLock { connection in
            let code = sqlite3_exec(connection.handle, sql, nil, nil, nil)
            guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: connection.handle!) }
        }
    }
    func bytes(_ path: String) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        return try #require(attributes[.size] as? Int)
    }

    // Create the package's real table and reuse the schema stamp on generated notes.
    let writer = db.mainContext
    writer.insert(Note(id: "seed", title: "seed"))
    try writer.save()
    if !split {
        try execute("""
            DROP INDEX "Note.ready";
            DROP INDEX "Note.waiting";
            CREATE INDEX "Note.pending" ON Note(modified) WHERE ours IS NOT NULL;
            """)
    }
    try execute("""
        CREATE TABLE unrelated(n INTEGER);
        INSERT INTO unrelated VALUES(0);
        WITH RECURSIVE seq(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM seq WHERE i<20000)
        INSERT INTO Note(id,schema,modified,failure,ours,theirs,tag)
        SELECT printf('n%05d',i), (SELECT schema FROM Note WHERE id='seed'), i,
          CASE WHEN i<=\(blocked) THEN 'schemaMismatch' END,
          CASE WHEN i<=\(edits) THEN jsonb_object('id',printf('n%05d',i),'title','Local','body',printf('%0256d',i),'likes',0) END,
          jsonb_object('id',printf('n%05d',i),'title','Remote','body',printf('%0256d',i),'likes',0), x'01'
        FROM seq;
        DELETE FROM Note WHERE id='seed';
        PRAGMA wal_checkpoint(TRUNCATE);
        """)
    let size = try bytes(file.path)
    let pages = Database.Context(db)
    let counts = Database.Context(db)
    let order = [SortDescriptor(\Note.id)]
    let ids = (1...20_000).map { String(format: "n%05d", $0) }
    let expected = ids[blocked..<edits].prefix(400).map { Database.Row.ID.string($0) }
    var page = [Double](), count = [Double](), pending = [Double](), save = [Double]()
    func timed<T>(_ samples: inout [Double], _ body: () throws -> T) rethrows -> T {
        let start = DispatchTime.now().uptimeNanoseconds
        let value = try body()
        samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        return value
    }
    for _ in 0..<34 {
        try execute("UPDATE unrelated SET n=n+1")
        let notes = try timed(&page) { try pages.fetch(Note.self, sortedBy: order, limit: 50) }
        let total = try timed(&count) { try counts.fetchCount(Note.self) }
        let uploads = try timed(&pending) { try pages.fetchPending(type: "Note", limit: 400) }
        try #require(notes.map(\.id) == Array(ids.prefix(50)))
        try #require(total == ids.count)
        try #require(uploads.map(\.row.id) == expected)
    }
    let visible = try pages.fetch(Note.self).map(\.id).sorted()
    try #require(visible == ids)

    // Isolate WAL growth for 31 commits. The same 50 ready rows change every time.
    try execute("PRAGMA wal_autocheckpoint=0")
    for batch in 0..<34 {
        if batch == 3 { try execute("PRAGMA wal_checkpoint(TRUNCATE)") }
        for id in ids[(edits - 50)..<edits] {
            writer.insert(Note(id: id, title: "Batch \(batch)", body: String(repeating: "x", count: 256)))
        }
        try timed(&save) { try writer.save() }
    }
    let wal = try bytes(file.path + "-wal")
    func p95(_ samples: [Double]) -> String {
        String(format: "%.3f", samples.dropFirst(3).sorted()[29])
    }
    let rate = Int(Double(expected.count) * 1000 / pending.dropFirst(3).sorted()[15])
    print("BACKLOG edits=\(edits) blocked=\(blocked) split=\(split) pageMS=\(p95(page)) countMS=\(p95(count)) uploadsPerSec=\(rate) saveMS=\(p95(save)) dbBytes=\(size) walBytes=\(wal)")
}
