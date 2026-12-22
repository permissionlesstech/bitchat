// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "BitNostrCore",
    platforms: [
        .iOS(.v18),
        .macOS(.v15)
    ],
    products: [
        .library(
            name: "BitNostrCore",
            targets: ["BitNostrCore"]
        )
    ],
    dependencies: [
        .package(path: "../BitSecp256k1")
    ],
    targets: [
        .target(
            name: "BitNostrCore",
            dependencies: [
                .product(name: "BitSecp256k1", package: "BitSecp256k1")
            ],
            swiftSettings: [
                .unsafeFlags(["-Osize"], .when(configuration: .release))
            ]
        ),
        .testTarget(
            name: "BitNostrCoreTests",
            dependencies: [
                "BitNostrCore",
                .product(name: "BitSecp256k1", package: "BitSecp256k1")
            ]
        )
    ],
    swiftLanguageModes: [.v6]
)
