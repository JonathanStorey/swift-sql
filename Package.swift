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
    // Synchronization.Mutex requires these minimums.
    platforms: [.macOS(.v15), .iOS(.v18), .tvOS(.v18), .watchOS(.v11), .visionOS(.v2)],
    products: [
        .library(name: "SQL", targets: ["SQL"]),
    ],
    dependencies: [
        // 604 lets assertMacroExpansion report failures directly to Swift Testing.
        .package(url: "https://github.com/swiftlang/swift-syntax.git", from: "604.0.0"),
    ],
    targets: [
        .macro(
            name: "SQLMacros",
            dependencies: [
                .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
                .product(name: "SwiftSyntax", package: "swift-syntax"),
                .product(name: "SwiftSyntaxBuilder", package: "swift-syntax"),
                .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
            ],
            swiftSettings: swiftSettings
        ),
        .target(
            name: "SQL",
            dependencies: ["SQLMacros"],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "SQLTests",
            dependencies: ["SQL"],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "SQLMacrosTests",
            dependencies: [
                "SQLMacros",
                .product(name: "SwiftSyntaxBuilder", package: "swift-syntax"),
                .product(name: "SwiftSyntaxMacroExpansion", package: "swift-syntax"),
                .product(name: "SwiftSyntaxMacrosTestSupport", package: "swift-syntax"),
            ],
            swiftSettings: swiftSettings
        ),
    ],
    swiftLanguageModes: [.v6]
)
