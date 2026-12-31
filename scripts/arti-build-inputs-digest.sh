#!/usr/bin/env bash
# Prints one SHA-256 over the inputs that arti.xcframework is built from: the
# Rust workspace manifest, the lockfile, the build script and the arti-bitchat
# crate. docs/ARTI-BINARY-PROVENANCE.md records the value for the vendored
# binary, so a library that is older than the source beside it can be noticed.
#
# Only tracked files count, so build output under target/ does not change it.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

if command -v sha256sum >/dev/null 2>&1; then
  sha256=(sha256sum)
else
  sha256=(shasum -a 256)
fi

git ls-files -z -- \
  localPackages/Arti/Cargo.toml \
  localPackages/Arti/Cargo.lock \
  localPackages/Arti/build-ios.sh \
  localPackages/Arti/arti-bitchat \
  | LC_ALL=C sort -z \
  | xargs -0 "${sha256[@]}" \
  | "${sha256[@]}" \
  | cut -d' ' -f1
