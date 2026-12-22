// swift-tools-version: 6.0

import PackageDescription

var packageDependencies: [Package.Dependency] = [
    .package(path: "../localPackages/BitSecp256k1")
]

var coreDependencies: [Target.Dependency] = [
    .product(name: "BitSecp256k1", package: "BitSecp256k1")
]

var testDependencies: [Target.Dependency] = [
    "PushGatewayCore"
]

#if os(Linux)
packageDependencies += [
    .package(url: "https://github.com/apple/swift-nio.git", from: "2.65.0"),
    .package(url: "https://github.com/apple/swift-crypto.git", from: "3.9.0"),
    .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.23.0"),
    .package(url: "https://github.com/vapor/websocket-kit.git", from: "2.16.0")
]
coreDependencies += [
    "CSQLite3",
    .product(name: "Crypto", package: "swift-crypto"),
    .product(name: "NIOCore", package: "swift-nio"),
    .product(name: "NIOPosix", package: "swift-nio"),
    .product(name: "NIOHTTP1", package: "swift-nio"),
    .product(name: "AsyncHTTPClient", package: "async-http-client"),
    .product(name: "WebSocketKit", package: "websocket-kit")
]
testDependencies += [
    .product(name: "Crypto", package: "swift-crypto"),
    .product(name: "NIOCore", package: "swift-nio"),
    .product(name: "NIOPosix", package: "swift-nio"),
    .product(name: "NIOHTTP1", package: "swift-nio")
]
#endif

var packageTargets: [Target] = [
    .target(
        name: "PushGatewayCore",
        dependencies: coreDependencies,
        swiftSettings: [
            .enableExperimentalFeature("StrictConcurrency")
        ]
    ),
    .executableTarget(
        name: "bitchat-push-gateway",
        dependencies: ["PushGatewayCore"],
        swiftSettings: [
            .enableExperimentalFeature("StrictConcurrency")
        ]
    ),
    .testTarget(
        name: "PushGatewayTests",
        dependencies: testDependencies,
        swiftSettings: [
            .enableExperimentalFeature("StrictConcurrency")
        ]
    )
]

#if os(Linux)
packageTargets.insert(
    .systemLibrary(
        name: "CSQLite3",
        pkgConfig: "sqlite3"
    ),
    at: 0
)
#endif

let package = Package(
    name: "bitchat-push-gateway",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "PushGatewayCore", targets: ["PushGatewayCore"]),
        .executable(name: "bitchat-push-gateway", targets: ["bitchat-push-gateway"])
    ],
    dependencies: packageDependencies,
    targets: packageTargets,
    swiftLanguageModes: [.v5]
)
