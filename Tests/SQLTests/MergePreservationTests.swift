import Foundation
@testable import SQL
import Testing
import Versioning

@Suite struct MergePreservationTests {
    struct Rereader: Decodable {
        enum Key: CodingKey { case a, b }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: Key.self)
            for key in [Key.a, .b, .a] { _ = try values.decode(Int.self, forKey: key) }
        }
    }

    @Test func rereadingKeysCannotHideUnknownFields() throws {
        let decoder = JSONBDecoder()
        let exact = try JSONBEncoder().encode(parsing: #"{"a":1,"b":2}"#)
        let extra = try JSONBEncoder().encode(parsing: #"{"a":1,"b":2,"c":3}"#)
        #expect(try decoder.decode(Rereader.self, checking: exact).readsEveryKey)
        #expect(try !decoder.decode(Rereader.self, checking: extra).readsEveryKey)
    }
}
