// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Tor",  // Keep name "Tor" for drop-in compatibility
    platforms: [
        .iOS(.v18),
        .macOS(.v15)
    ],
    products: [
        .library(
            name: "Tor",
            targets: ["Tor"]
        )
    ],
    dependencies: [
        .package(path: "../BitLogger")
    ],
    targets: [
        // Main Swift target
        .target(
            name: "Tor",
            dependencies: [
                "arti",
                .product(name: "BitLogger", package: "BitLogger")
            ],
            path: "Sources",
            exclude: ["C"],
            sources: [
                "TorManager.swift",
                "TorURLSession.swift",
                "TorNotifications.swift"
            ],
            swiftSettings: [
                .enableExperimentalFeature("StrictConcurrency"),
                .unsafeFlags(["-Osize"], .when(configuration: .release))
            ],
            linkerSettings: [
                .linkedLibrary("resolv"),
                .linkedLibrary("z"),
                .linkedLibrary("sqlite3")
            ]
        ),
        // Binary framework containing the Rust static library.
        // Provenance and rebuild steps: repo-root docs/ARTI-BINARY-PROVENANCE.md
        .binaryTarget(
            name: "arti",
            path: "Frameworks/arti.xcframework"
        ),
        .testTarget(
            name: "TorTests",
            dependencies: ["Tor"],
            path: "Tests/TorTests"
        )
    ],
    swiftLanguageModes: [.v5]
)
