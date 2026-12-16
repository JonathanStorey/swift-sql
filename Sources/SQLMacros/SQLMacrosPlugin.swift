import SwiftCompilerPlugin
import SwiftSyntaxMacros

@main
struct SQLMacrosPlugin: CompilerPlugin {
    let providingMacros: [any Macro.Type] = [TableMacro.self]
}
