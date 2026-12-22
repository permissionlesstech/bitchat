// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BitSecp256k1",
    platforms: [
        .iOS(.v18),
        .macOS(.v15)
    ],
    products: [
        .library(
            name: "BitSecp256k1",
            targets: ["BitSecp256k1"]
        )
    ],
    targets: [
        // Vendored bitcoin-core/secp256k1 v0.7.1. See docs/SECP256K1-PROVENANCE.md.
        .target(
            name: "CLibSecp256k1",
            exclude: [
                "COPYING"
            ],
            sources: [
                "secp256k1_wrapper.c",
                "src/precomputed_ecmult.c",
                "src/precomputed_ecmult_gen.c"
            ],
            publicHeadersPath: "include",
            cSettings: [
                .define("ECMULT_WINDOW_SIZE", to: "8"),
                .define("COMB_BLOCKS", to: "2"),
                .define("COMB_TEETH", to: "5"),
                .define("ENABLE_MODULE_EXTRAKEYS"),
                .define("ENABLE_MODULE_SCHNORRSIG"),
                .define("ENABLE_MODULE_ECDH"),
                .unsafeFlags(["-Oz"], .when(configuration: .release))
            ]
        ),
        .target(
            name: "BitSecp256k1",
            dependencies: ["CLibSecp256k1"],
            swiftSettings: [
                .enableExperimentalFeature("StrictConcurrency"),
                .unsafeFlags(["-Osize"], .when(configuration: .release))
            ]
        ),
        .testTarget(
            name: "BitSecp256k1Tests",
            dependencies: ["BitSecp256k1"]
        )
    ],
    swiftLanguageModes: [.v5],
    cLanguageStandard: .c89
)
