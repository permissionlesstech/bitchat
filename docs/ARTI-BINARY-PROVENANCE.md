# Arti Binary Provenance

This repo vendors a prebuilt Arti static-library xcframework at:

`localPackages/Arti/Frameworks/arti.xcframework`

SwiftPM links it through `localPackages/Arti/Package.swift` as the binary target named `arti`. Treat changes to this artifact like dependency updates: review the Rust sources, lockfile, build script, produced headers, and artifact hashes together.

## Source Inputs

- Rust workspace: `localPackages/Arti/Cargo.toml`
- Crate: `localPackages/Arti/arti-bitchat`
- Dependency lockfile: `localPackages/Arti/Cargo.lock`
- Build script: `localPackages/Arti/build-ios.sh`
- Exported C header: `localPackages/Arti/Frameworks/include/arti.h`

The crate declares `rust-version = "1.90"` and uses `arti-client` / `tor-rtcompat` `0.38` with minimal Tokio/Rustls features. The current lockfile requires Rust 1.90 or newer. The build script currently targets:

- `aarch64-apple-ios`
- `aarch64-apple-ios-sim`
- `x86_64-apple-ios`
- `aarch64-apple-darwin`
- `x86_64-apple-darwin`

It builds release static libraries with size-oriented flags (`opt-level=z`, fat LTO, one codegen unit, `-Z build-std=std,panic_abort`, `-Z build-std-features=optimize_for_size`, `-C panic=immediate-abort`, `-Z location-detail=none`, stripped symbols, and `tracing`/`log` compile-time `release_max_level_off`), while keeping `arti-client` (`rustls` + `tokio` `rt-multi-thread`) runtime behavior unchanged. It normalizes static-archive metadata with `xcrun libtool -static -D`, then packages them with `xcodebuild -create-xcframework`.

## Regenerating The Artifact

From the repo root:

```sh
cd localPackages/Arti
rustup toolchain install nightly-2026-11-28
rustup component add --toolchain nightly-2026-11-28 rust-src
rustup target add --toolchain nightly-2026-11-28 aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios aarch64-apple-darwin x86_64-apple-darwin
rustup run nightly-2026-11-28 cargo install cbindgen --version 0.29.4 --locked
./build-ios.sh
```

`build-ios.sh` defaults to the audited `nightly-2026-11-28` toolchain and refuses a rustc
version other than `1.102.0-nightly`; it likewise requires cbindgen `0.29.4`. Set
`RUST_TOOLCHAIN`, `RUSTC_VERSION`, or `CBINDGEN_VERSION` explicitly only when
intentionally updating the binary provenance and hashes below.

After rebuilding, verify that:

- `Cargo.lock` changes are intentional and reviewed.
- `Frameworks/include/arti.h` still matches the exported FFI functions used by `TorManager`.
- `Frameworks/arti.xcframework` contains iOS device arm64, universal iOS simulator arm64+x86_64, and universal macOS arm64+x86_64 slices.
- The main app still passes iOS tests and the macOS build.

## Audited Rebuild

The December 2026 artifact below was rebuilt from source on this host (incorporating `#2163`'s SOCKS5 task cancellation and per-run Tokio runtime reaper) with:

```text
rustc 1.102.0-nightly (c82ce1563 2026-11-27)
cargo 1.102.0-nightly (ae8f06eb4 2026-11-21)
rustup 1.29.3 (2026-11-02)
cbindgen 0.29.4
Xcode 27.2
Build version 27B52
```

Rust 1.86.0 was also checked during the audit and no longer builds this lockfile because `typed-index-collections@3.4.0` requires Rust 1.90.0 or newer.

The build script normalizes static-archive metadata and writes a stable xcframework `Info.plist`.

## Current Artifact Hashes

Run this from the repo root to verify the checked-in artifact:

```sh
find localPackages/Arti/Frameworks/arti.xcframework -type f -print0 | sort -z | xargs -0 shasum -a 256
```

Current hashes:

```text
cac99db408280bbef15cae8ce64c8ccdbf2e8863c205168d59f83fe8ab680f94  localPackages/Arti/Frameworks/arti.xcframework/Info.plist
05be4e8eb4f11dc682dbd7669cb43ad936aa427dfd43a550a0f38f46552d944e  localPackages/Arti/Frameworks/arti.xcframework/ios-arm64/Headers/arti.h
c82e75b5a8770faa42919c0ae26a9aa98c3add7f38bc3c345f4549eb7a4c3296  localPackages/Arti/Frameworks/arti.xcframework/ios-arm64/libarti_bitchat.a
05be4e8eb4f11dc682dbd7669cb43ad936aa427dfd43a550a0f38f46552d944e  localPackages/Arti/Frameworks/arti.xcframework/ios-arm64_x86_64-simulator/Headers/arti.h
8281b34a4ef8121e95a840ee8b90faa0a855d47ba717639c2969c2a9cb8820ca  localPackages/Arti/Frameworks/arti.xcframework/ios-arm64_x86_64-simulator/libarti_bitchat.a
05be4e8eb4f11dc682dbd7669cb43ad936aa427dfd43a550a0f38f46552d944e  localPackages/Arti/Frameworks/arti.xcframework/macos-arm64_x86_64/Headers/arti.h
b38c977beea8ffc31b3d6ee918306fb63bf987804f13e3940d7242584c241ff8  localPackages/Arti/Frameworks/arti.xcframework/macos-arm64_x86_64/libarti_bitchat.a
```

## Review Checklist

- Fork pull requests must submit Rust changes as source-only and leave `localPackages/Arti/Frameworks/arti.xcframework` and `localPackages/Arti/Frameworks/include/arti.h` untouched; CI rejects `arti.xcframework` modifications from forks so a maintainer rebuilds the binary on an audited host.
- Record `rustc --version`, `cargo --version`, `cbindgen --version`, and `xcodebuild -version` in the PR when refreshing the binary.
- Include the hash output above after any binary change.
- CI fails a binary change unless the same PR also changes `localPackages/Arti/Cargo.toml`, `Cargo.lock`, `build-ios.sh`, or `arti-bitchat/` (a change to this doc alone does not count). Record the new hashes and app validation evidence in the PR.
- Keep `target/`, `.build/`, and `.swiftpm/` out of source control.
- Do not accept an xcframework-only update without matching source, lockfile, or build-script evidence explaining where it came from.
