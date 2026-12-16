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
    // Synchronization.Mutex requires these minimums.
    platforms: [.macOS(.v15), .iOS(.v18), .tvOS(.v18), .watchOS(.v11), .visionOS(.v2)],
    products: [
        .library(name: "SQL", targets: ["SQL"]),
    ],
    targets: [
        // Apple platforms ship SQLite as the `SQLite3` module. Linux links the system library through this
        // target instead (`apt-get install libsqlite3-dev`).
        .systemLibrary(
            name: "CSQLite",
            pkgConfig: "sqlite3",
            providers: [.apt(["libsqlite3-dev"])]
        ),
        .target(
            name: "SQL",
            dependencies: [.target(name: "CSQLite", condition: .when(platforms: [.linux]))],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "SQLTests",
            // The tests read back what Database wrote through their own SQLite connection.
            dependencies: ["SQL", .target(name: "CSQLite", condition: .when(platforms: [.linux]))],
            swiftSettings: swiftSettings
        ),
    ],
    swiftLanguageModes: [.v6]
)
