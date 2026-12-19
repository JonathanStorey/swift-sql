// swift-tools-version: 6.2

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
    ],
    dependencies: [
        .package(url: "https://github.com/JonathanStorey/swift-versioning", revision: "09105d31d3649a9a1ba6ab36fa3a2c88d6ccc223"),
    ],
    targets: [
        .target(
            name: "SQL",
            dependencies: [
                .product(name: "Versioning", package: "swift-versioning"),
                .target(name: "CSQLite", condition: .when(platforms: [.linux])),
            ],
            swiftSettings: swiftSettings
        ),
        // The system SQLite on Linux (libsqlite3-dev). Apple platforms use the SDK's SQLite3 module, which ships
        // with the OS (the 26 releases have 3.51).
        .systemLibrary(
            name: "CSQLite",
            pkgConfig: "sqlite3",
            providers: [.apt(["libsqlite3-dev"])]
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
