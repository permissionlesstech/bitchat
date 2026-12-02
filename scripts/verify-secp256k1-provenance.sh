#!/usr/bin/env bash
# Verifies every vendored file under localPackages/BitSecp256k1/Sources/CLibSecp256k1
# against the committed SHA-256 provenance manifest (scripts/secp256k1.sha256).
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
secp_dir="$repo_root/localPackages/BitSecp256k1/Sources/CLibSecp256k1"
manifest="$repo_root/scripts/secp256k1.sha256"

if [ ! -f "$manifest" ]; then
    echo "error: missing libsecp256k1 provenance manifest at $manifest" >&2
    exit 1
fi

actual="$(cd "$secp_dir" && LC_ALL=C find . -type f ! -name '.DS_Store' -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256 | sed 's|  \./|  |')"
expected="$(cat "$manifest")"

if [ "$actual" != "$expected" ]; then
    echo "error: vendored CLibSecp256k1 files do not match scripts/secp256k1.sha256" >&2
    diff -u <(printf '%s\n' "$expected") <(printf '%s\n' "$actual") >&2 || true
    exit 1
fi

echo "Verified $(wc -l < "$manifest" | tr -d ' ') vendored libsecp256k1 files against scripts/secp256k1.sha256"
