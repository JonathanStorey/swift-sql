import Foundation
import SQL
import Testing

struct DatabaseTests {
    @Test func opensInMemory() throws {
        _ = try Database()
    }

    @Test func createsFile() throws {
        let path: String = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: path) }

        _ = try Database(path: path)
        #expect(FileManager.default.fileExists(atPath: path))
    }

    @Test func missingDirectoryThrows() throws {
        let path: String = "/\(UUID())/missing.sqlite"
        let error: SQLError = try #require(throws: SQLError.self) { try Database(path: path) }
        #expect(error.code & 0xFF == 14)  // SQLITE_CANTOPEN, with any extended code in the upper bits.
    }
}
