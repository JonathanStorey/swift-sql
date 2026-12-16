import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

/// The implementation of `@Table(_ name: String? = nil)`.
///
/// Expands to an extension that adds `RowRepresentable` conformance and `tableName`:
///
///     @Table("users") public struct User {}
///
///     extension User: RowRepresentable {
///         public static var tableName: String {
///             "users"
///         }
///     }
struct TableMacro: ExtensionMacro {
    static func expansion(
        of node: AttributeSyntax,
        attachedTo declaration: some DeclGroupSyntax,
        providingExtensionsOf type: some TypeSyntaxProtocol,
        conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] {
        // The first argument as written, or the type's own name as a string literal.
        // The type's name (not `type`, which may be qualified like `Outer.User`) matches `String(describing:)`.
        let name: ExprSyntax
        if let argument: LabeledExprSyntax = node.arguments?.as(LabeledExprListSyntax.self)?.first {
            name = argument.expression.trimmed
        } else {
            let typeName: String = declaration.asProtocol((any NamedDeclSyntax).self)?.name.text ?? type.trimmedDescription
            name = ExprSyntax(StringLiteralExprSyntax(content: typeName))
        }

        // A public or package type needs an equally visible witness for the protocol requirement.
        var access: String = ""
        for modifier: DeclModifierSyntax in declaration.modifiers {
            switch modifier.name.tokenKind {
            case .keyword(.public), .keyword(.open): access = "public "
            case .keyword(.package): access = "package "
            default: continue
            }
        }

        // The compiler passes no protocols when the type already declares the conformance itself.
        let conformance: String = protocols.isEmpty ? "" : ": " + protocols.map(\.trimmedDescription).joined(separator: ", ")

        let extensionDecl: DeclSyntax = """
            extension \(type.trimmed)\(raw: conformance) {
                \(raw: access)static var tableName: String {
                    \(name)
                }
            }
            """
        return [extensionDecl.cast(ExtensionDeclSyntax.self)]
    }
}
