import Foundation
@testable import SQL
import Testing
import Versioning

/// A reference's identity, direction and encoding, without a database.
@Suite struct RelationshipReferenceTests {
    let note = Relationship.Reference.Path(type: "Note", path: "tags", id: .string("n1"))
    let tag = Relationship.Reference.Path(type: "Tag", path: "notes", id: .string("t1"))

    func json(_ reference: Relationship.Reference) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try encoder.encode(reference), as: UTF8.self)
    }

    /// A stored reference's text, with `source` and `target` as written.
    func text(source: String, target: String) throws -> String {
        let timestamp = String(decoding: try JSONEncoder().encode(Timestamp()), as: UTF8.self)
        return #"{"id":"00000000-0000-0000-0000-000000000000","source":"# + source + #","target":"# + target + #","timestamp":"# + timestamp + "}"
    }

    @Test func theIDIsTheChecksumOfTheSourceThenTheTarget() {
        let reference = Relationship.Reference(source: note, target: tag)
        #expect(reference.id == [note, tag].checksum().uuid)
        #expect(Relationship.Reference(source: tag, target: note).id != reference.id, "A reference has a direction.")
    }

    @Test func differentReferencesHaveDifferentIDs() {
        let id = Relationship.Reference(source: note, target: tag).id
        #expect(Relationship.Reference(source: note, target: Relationship.Reference.Path(type: "Tag", path: "notes", id: .string("t2"))).id != id)
        #expect(Relationship.Reference(source: note, target: Relationship.Reference.Path(type: "Tag", path: "pinned", id: .string("t1"))).id != id)
    }

    @Test func aOneSidedReferenceAndARelationshipBetweenTheSameValuesDiffer() {
        let oneSided = Relationship.Reference(source: note, target: Relationship.Reference.Path(type: "Tag", path: nil, id: .string("t1")))
        #expect(oneSided.id != Relationship.Reference(source: note, target: tag).id)
    }

    @Test func theTimestampIsNotPartOfTheIdentity() throws {
        let first = Relationship.Reference(source: note, target: tag, timestamp: try Timestamp(Date(timeIntervalSince1970: 1)))
        let second = Relationship.Reference(source: note, target: tag, timestamp: try Timestamp(Date(timeIntervalSince1970: 2)))
        #expect(first.id == second.id)
    }

    @Test func itIsWrittenAsASourceAndATarget() throws {
        let folder = Relationship.Reference.Path(type: "Folder", path: "notes", id: .string("f1"))
        let child = Relationship.Reference.Path(type: "Note", path: "folder", id: .string("n1"))
        let text = try json(Relationship.Reference(source: folder, target: child))
        #expect(text.contains(#""source":{"id":"\"f1\"","path":"notes","type":"Folder"},"target":{"id":"\"n1\"","path":"folder","type":"Note"}"#), "\(text)")
        #expect(!text.contains("relationship"), "\(text)")
    }

    @Test func aOneSidedReferencesTargetHasNoProperty() throws {
        let far = Relationship.Reference.Path(type: "Tag", path: nil, id: .string("t1"))
        #expect(far.name == "Tag")
        #expect(note.name == "Note.tags")
        let text = try json(Relationship.Reference(source: note, target: far))
        #expect(text.contains(#""target":{"id":"\"t1\"","type":"Tag"}"#), "\(text)")
    }

    @Test func aReferenceRoundTrips() throws {
        let reference = Relationship.Reference(source: tag, target: note)
        let decoded = try JSONDecoder().decode(Relationship.Reference.self, from: JSONEncoder().encode(reference))
        #expect(decoded.id == reference.id)
        #expect(decoded.source == tag)
        #expect(decoded.target == note)
        #expect(decoded.timestamp == reference.timestamp)
    }

    @Test func decodingDerivesTheID() throws {
        let text = try text(source: #"{"type":"Note","path":"tags","id":"\"n1\""}"#, target: #"{"type":"Tag","path":"notes","id":"\"t1\""}"#)
        let decoded = try JSONDecoder().decode(Relationship.Reference.self, from: Data(text.utf8))
        #expect(decoded.id == Relationship.Reference(source: note, target: tag).id)
    }

    @Test func decodingRefusesATimestampThatIsNotVersion7() {
        let text = #"{"id":"00000000-0000-0000-0000-000000000000","source":{"type":"Note","path":"tags","id":"\"n1\""},"target":{"type":"Tag","path":"notes","id":"\"t1\""},"timestamp":"00000000-0000-4000-8000-000000000000"}"#
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(Relationship.Reference.self, from: Data(text.utf8)) }
    }

    @Test func itsSchemaCanBeRecorded() throws {
        let text = try JSONSchema(for: Relationship.Reference.self).description
        #expect(text.contains(#""id":{"type":"string","format":"uuid"}"#), "\(text)")
        #expect(text.contains(#""timestamp":{"type":"string","format":"uuid","x-uuid-version":"7"}"#), "\(text)")
        #expect(text.contains(#""source":{"#), "\(text)")
        #expect(text.contains(#""target":{"#), "\(text)")
    }

    @Test func aPropertyThatIsItsOwnOtherSideMakesOneRowFromEitherEnd() throws {
        let a = Relationship.Reference.Path(type: "Person", path: "friends", id: .string("a"))
        let b = Relationship.Reference.Path(type: "Person", path: "friends", id: .string("b"))
        let reference = Relationship.Reference(source: b, target: a)
        #expect(reference.id == Relationship.Reference(source: a, target: b).id)
        #expect(reference.source == a, "The lesser id comes first.")
        let text = try text(source: #"{"type":"Person","path":"friends","id":"\"b\""}"#, target: #"{"type":"Person","path":"friends","id":"\"a\""}"#)
        #expect(try JSONDecoder().decode(Relationship.Reference.self, from: Data(text.utf8)).id == reference.id, "Decoding orders them too.")
    }

    @Test func aCompositeIDDigestsTheSameInAnyKeyOrder() throws {
        let ab = try JSONDecoder().decode(JSONRepresentation.self, from: Data(#"{"a":1,"b":2}"#.utf8))
        let ba = try JSONDecoder().decode(JSONRepresentation.self, from: Data(#"{"b":2,"a":1}"#.utf8))
        let first = Relationship.Reference(source: Relationship.Reference.Path(type: "Pair", path: "tags", id: ab), target: tag)
        let second = Relationship.Reference(source: Relationship.Reference.Path(type: "Pair", path: "tags", id: ba), target: tag)
        #expect(first.id == second.id)
        #expect(first.source == second.source, "The id is stored as canonical text.")
    }

    @Test func aPathStoresItsIDAsJSONText() {
        #expect(note.id == #""n1""#)
        #expect(Relationship.Reference.Path(type: "Pair", path: "tags", id: .number("7")).id == "7")
    }
}
