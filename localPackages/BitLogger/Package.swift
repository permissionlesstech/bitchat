// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "BitLogger",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)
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
    ]
)
