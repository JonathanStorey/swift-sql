import SQLMacros
import SwiftSyntax
import SwiftSyntaxMacroExpansion
import SwiftSyntaxMacrosGenericTestSupport
import Testing

/// What `@References` and `@Reference` write, and what they refuse.
struct ReferenceMacroTests {
    let macros: [String: MacroSpec] = ["References": MacroSpec(type: ReferencesMacro.self), "Reference": MacroSpec(type: ReferenceMacro.self)]

    func expect(_ source: String, expands expanded: String, diagnostics: [DiagnosticSpec] = [], applying fixIts: [String]? = nil, fixed: String? = nil, sourceLocation: Testing.SourceLocation = #_sourceLocation) {
        assertMacroExpansion(source, expandedSource: expanded, diagnostics: diagnostics, macroSpecs: macros, applyFixIts: fixIts, fixedSource: fixed, indentationWidth: .spaces(4)) { failure in
            Issue.record(Comment(rawValue: failure.message), sourceLocation: sourceLocation)
        }
    }

    @Test func aPublicPropertyThatCascades() {
        expect(
            """
            public struct Folder {
                @References(deleteRule: .cascade) public var notes: [Note]
            }
            """,
            expands: """
            public struct Folder {
                public var notes: [Note] {
                    get {
                        $notes.wrappedValue
                    }
                }

                private var _relationship_notes = _RelationshipStorage<_Relationship_notes>()

                private enum _Relationship_notes: _RelationshipDescription {
                    typealias Holder = Folder
                    typealias Target = Note
                    static var name: String {
                        "notes"
                    }
                    static var isMany: Bool {
                        true
                    }
                    static var deleteRule: Relationship.DeleteRule {
                        .cascade
                    }
                    static var source: String? {
                        nil
                    }
                }

                public var $notes: References<Note> {
                    References(holder: self, storage: _relationship_notes)
                }
            }
            """
        )
    }

    @Test func anAnsweringSideNamesItsSource() {
        expect(
            """
            struct Tag {
                @References(from: \\Note.tags) var notes: [Note]
            }
            """,
            expands: """
            struct Tag {
                var notes: [Note] {
                    get {
                        $notes.wrappedValue
                    }
                }

                private var _relationship_notes = _RelationshipStorage<_Relationship_notes>()

                private enum _Relationship_notes: _RelationshipDescription {
                    typealias Holder = Tag
                    typealias Target = Note
                    static var name: String {
                        "notes"
                    }
                    static var isMany: Bool {
                        true
                    }
                    static var deleteRule: Relationship.DeleteRule {
                        .nullify
                    }
                    static var source: String? {
                        "tags"
                    }
                }

                var $notes: References<Note> {
                    References(holder: self, storage: _relationship_notes)
                }
            }
            """
        )
    }

    @Test func anotherShapeIsRefusedWithAFixIt() {
        expect(
            """
            struct Folder {
                @References var notes: References<Note>
            }
            """,
            expands: """
            struct Folder {
                var notes: References<Note>
            }
            """,
            diagnostics: [
                DiagnosticSpec(message: "@References' property is [Note], not References<Note>.", line: 2, column: 28,
                               fixIts: [FixItSpec(message: "Use [Note]")]),
            ],
            applying: ["Use [Note]"],
            fixed: """
            struct Folder {
                @References var notes: [Note]
            }
            """
        )
    }

    @Test func aSingleValueIsRelatedAndNotMany() {
        expect(
            """
            struct Note {
                @Reference(from: \\Folder.notes) var folder: Folder?
            }
            """,
            expands: """
            struct Note {
                var folder: Folder? {
                    get {
                        $folder.wrappedValue
                    }
                }

                private var _relationship_folder = _RelationshipStorage<_Relationship_folder>()

                private enum _Relationship_folder: _RelationshipDescription {
                    typealias Holder = Note
                    typealias Target = Folder
                    static var name: String {
                        "folder"
                    }
                    static var isMany: Bool {
                        false
                    }
                    static var deleteRule: Relationship.DeleteRule {
                        .nullify
                    }
                    static var source: String? {
                        "notes"
                    }
                }

                var $folder: Reference<Folder> {
                    Reference(holder: self, storage: _relationship_folder)
                }
            }
            """
        )
    }

    @Test func aSingleValueOfAnotherShapeIsRefusedWithAFixIt() {
        expect(
            """
            struct Note {
                @Reference var folder: Reference<Folder>
            }
            """,
            expands: """
            struct Note {
                var folder: Reference<Folder>
            }
            """,
            diagnostics: [
                DiagnosticSpec(message: "@Reference's property is Folder?, not Reference<Folder>.", line: 2, column: 28,
                               fixIts: [FixItSpec(message: "Use Folder?")]),
            ],
            applying: ["Use Folder?"],
            fixed: """
            struct Note {
                @Reference var folder: Folder?
            }
            """
        )
    }

    @Test func itRefusesArgumentsThatDoNotFit() {
        for (attribute, message) in [
            ("@References(deleteRule: rule)", "@References' deleteRule is .nullify, .cascade or .deleteOrphans."),
            ("@References(from: \\Folder.notes)", "@References' from: is a key path to a property of Tag, such as \\Tag.items, or \\Tag.self for its own other side."),
            ("@References(from: \\Tag.notes.first)", "@References' from: is a key path to a property of Tag, such as \\Tag.items, or \\Tag.self for its own other side."),
            ("@References(to: Tag.self)", "@References takes no to:."),
        ] {
            expect(
                """
                struct Note {
                    \(attribute) var tags: [Tag]
                }
                """,
                expands: """
                struct Note {
                    var tags: [Tag] {
                        get {
                            $tags.wrappedValue
                        }
                    }
                }
                """,
                diagnostics: [DiagnosticSpec(message: message, line: 2, column: 5)]
            )
        }
    }

    @Test func itRefusesAnInitialValueAndAPropertyOutsideAType() {
        expect(
            """
            struct Note {
                @References var tags: [Tag] = []
            }
            """,
            expands: """
            struct Note {
                var tags: [Tag] = []
            }
            """,
            diagnostics: [DiagnosticSpec(message: "@References' property has no initial value or accessors: the database fills it.", line: 2, column: 5)]
        )
        expect(
            """
            @Reference var folder: Folder?
            """,
            expands: """
            var folder: Folder? {
                get {
                    $folder.wrappedValue
                }
            }
            """,
            diagnostics: [DiagnosticSpec(message: "@Reference must be on a property of a struct, class or actor.", line: 1, column: 1)]
        )
    }
}
