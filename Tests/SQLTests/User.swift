import Foundation
import SQL

/// The sample type shared by the coding tests and the benchmarks.
struct User: Codable, Identifiable, Equatable {
    var id: UUID
    @Indexed var ssn: String
    var firstName: String
    var lastName: String
    var nickname: String?
    var age: Int
    var isActive: Bool
    var createdAt: Date
}

var user: User {
    User(
        id: UUID(uuidString: "E621E1F8-C36C-495A-93FC-0C247A3E6E5F")!,
        ssn: "123-45-6789",
        firstName: "Ada",
        lastName: "Lovelace",
        nickname: nil,
        age: 36,
        isActive: true,
        createdAt: Date(timeIntervalSince1970: 1_700_000_000)
    )
}
