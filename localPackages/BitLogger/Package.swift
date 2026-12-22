// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "BitLogger",
    platforms: [
        .iOS(.v18),
        .macOS(.v15)
    ],
    products: [
        .library(
            name: "BitLogger",
            targets: ["BitLogger"]
        )
    ],
    targets: [
        .target(
            name: "BitLogger",
            path: "Sources",
            swiftSettings: [
                .enableExperimentalFeature("StrictConcurrency"),
                .unsafeFlags(["-Osize"], .when(configuration: .release))
            ]
        ),
        .testTarget(
            name: "BitLoggerTests",
            dependencies: ["BitLogger"]
        )
    ],
    swiftLanguageModes: [.v5]
)
