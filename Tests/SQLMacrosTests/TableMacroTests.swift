import SwiftSyntaxBuilder
import SwiftSyntaxMacroExpansion
import SwiftSyntaxMacrosTestSupport
import Testing
@testable import SQLMacros

private let macroSpecs: [String: MacroSpec] = [
    "Table": MacroSpec(type: TableMacro.self, conformances: ["RowRepresentable"]),
]

@Test func defaultName() {
    assertMacroExpansion(
        """
        @Table
        struct User {}
        """,
        expandedSource: """
        struct User {}

        extension User: RowRepresentable {
            static var tableName: String {
                "User"
            }
        }
        """,
        macroSpecs: macroSpecs
    )
}

@Test func explicitName() {
    assertMacroExpansion(
        """
        @Table("users")
        struct User {}
        """,
        expandedSource: """
        struct User {}

        extension User: RowRepresentable {
            static var tableName: String {
                "users"
            }
        }
        """,
        macroSpecs: macroSpecs
    )
}

@Test func publicTypeGetsPublicTableName() {
    assertMacroExpansion(
        """
        @Table
        public struct User {}
        """,
        expandedSource: """
        public struct User {}

        extension User: RowRepresentable {
            public static var tableName: String {
                "User"
            }
        }
        """,
        macroSpecs: macroSpecs
    )
}
