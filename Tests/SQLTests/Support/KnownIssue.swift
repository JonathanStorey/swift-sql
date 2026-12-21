import Foundation
import Testing

/// Wraps one assertion that fails today because of an open bug, named by its ID in `Tests/README.md`, so the suite
/// stays green while the bug is open and fails the moment the assertion starts passing: then the bug is fixed, and
/// the wrapper goes, keeping the assertion.
///
///     reviewIssue("SYNC-003") { #expect(server.json("n1") == nil) }
///
/// Only failed expectations count as the known issue. A thrown error, such as a database error during setup, still
/// fails the test. With `SQL_REVIEW_STRICT=1` the wrapper does nothing, so every open bug fails as an ordinary
/// failure, for working on a fix.
///
/// `intermittent` is for a random scenario, whose seeds may or may not reach the bug.
func reviewIssue(
    _ id: Comment, intermittent: Bool = false, sourceLocation: SourceLocation = #_sourceLocation,
    _ check: () throws -> Void
) rethrows {
    try withKnownIssue(id, isIntermittent: intermittent, sourceLocation: sourceLocation, check, when: {
        ProcessInfo.processInfo.environment["SQL_REVIEW_STRICT"] != "1"
    }, matching: { (issue: Issue) -> Bool in
        if case .expectationFailed = issue.kind { return true }
        return false
    })
}
