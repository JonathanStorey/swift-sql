// swift-tools-version: 6.2

import CompilerPluginSupport
import PackageDescription

/// Applied to every target so the whole package compiles under the same rules.
/// - `ExistentialAny`: existential types must be spelled `any P`.
/// - `InternalImportsByDefault`: an `import` does not leak into the public surface unless marked `public import`.
/// - `MemberImportVisibility`: members from a module are only visible where that module is imported.
let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("MemberImportVisibility"),
]

let package = Package(
    name: "swift-sql",
    // The 26 releases ship SQLite 3.51, which includes JSONB (3.45+); they also cover Synchronization.Mutex.
    platforms: [.macOS(.v26), .iOS(.v26), .tvOS(.v26), .watchOS(.v26), .visionOS(.v26)],
    products: [
        .library(name: "SQL", targets: ["SQL"]),
        // Property wrappers and modifiers for SwiftUI. Every file is inside `#if canImport(SwiftUI)`, so it builds
        // empty on Linux, and SQL never imports SwiftUI.
        .library(name: "SQLUI", targets: ["SQLUI"]),
    ],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-syntax", from: "602.0.0"),
        .package(url: "https://github.com/JonathanStorey/swift-versioning", revision: "09105d31d3649a9a1ba6ab36fa3a2c88d6ccc223"),
    ],
    targets: [
        .macro(
            name: "SQLMacros",
            dependencies: [
                .product(name: "SwiftDiagnostics", package: "swift-syntax"),
                .product(name: "SwiftSyntax", package: "swift-syntax"),
                .product(name: "SwiftSyntaxBuilder", package: "swift-syntax"),
                .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
                .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
            ],
            swiftSettings: swiftSettings
        ),
        .target(
            name: "SQL",
            dependencies: [
                "SQLMacros",
                .product(name: "Versioning", package: "swift-versioning"),
                .target(name: "CSQLite", condition: .when(platforms: [.linux])),
            ],
            swiftSettings: swiftSettings
        ),
        // The system SQLite on Linux (libsqlite3-dev). Apple platforms use the SDK's SQLite3 module, which ships
        // with the OS (the 26 releases have 3.51).
        .target(
            name: "SQLUI",
            dependencies: ["SQL"],
            swiftSettings: swiftSettings
        ),
        .systemLibrary(
            name: "CSQLite",
            pkgConfig: "sqlite3",
            providers: [.apt(["libsqlite3-dev"])]
        ),
        .testTarget(
            name: "SQLMacrosTests",
            dependencies: [
                "SQLMacros",
                .product(name: "SwiftSyntax", package: "swift-syntax"),
                .product(name: "SwiftSyntaxMacroExpansion", package: "swift-syntax"),
                .product(name: "SwiftSyntaxMacrosGenericTestSupport", package: "swift-syntax"),
            ],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "SQLUITests",
            dependencies: ["SQLUI", "SQL"],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "SQLTests",
            dependencies: [
                "SQL",
                .product(name: "Versioning", package: "swift-versioning"),
                .target(name: "CSQLite", condition: .when(platforms: [.linux])),
            ],
            swiftSettings: swiftSettings
        ),
    ],
    swiftLanguageModes: [.v6]
)
