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
                // Size decides this level: 39 KB of iOS code at -Oz, 100 KB at -Os, 130 KB at -O3.
                // The app and the notification extension each link one copy. A Schnorr verify
                // takes about 5 µs longer than at -O3 (27 µs against 22 µs on an M3 Pro).
                // A compile level can also add a timing leak to secret-key code. Before you
                // change it, run "Check constant time" in docs/SECP256K1-PROVENANCE.md.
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
