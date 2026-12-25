# libsecp256k1 Provenance

This repo vendors C sources of bitcoin-core/secp256k1 at:

`localPackages/BitSecp256k1/Sources/CLibSecp256k1`

`localPackages/BitSecp256k1/Package.swift` builds them as the C target `CLibSecp256k1`. The Swift target `BitSecp256k1` wraps them for the app. Treat a change to these files like a dependency update.

## Upstream

- Repository: https://github.com/bitcoin-core/secp256k1
- Tag: `v0.7.1`
- Commit: `1a53f4961f337b4d166c25fce72ef0dc88806618`

The files came in with #1923. Before that, the app used `21-DOT-DEV/swift-secp256k1` 0.24.0, which bundles the same upstream release.

## Differences from upstream

Every file under `include/` and `src/`, and `COPYING`, is byte-identical to the file at the same path in the commit above, except:

| File | Change |
|---|---|
| `src/precomputed_ecmult.c` | Cut down to the tables for `ECMULT_WINDOW_SIZE` 8: upstream lines 1–92, 8235–8312 and 16455–16456. Line 9 changes the guard from `> 15` to `> 8`. |
| `src/precomputed_ecmult_gen.c` | Cut down to the `COMB_BLOCKS == 2`, `COMB_TEETH == 5` table: upstream lines 1–44 and 1775–1779. |
| `secp256k1_wrapper.c` | Local wrapper for `src/secp256k1.c` that suppresses Clang's `-Wshorten-64-to-32` diagnostic in that translation unit. [BitChat #1927](https://github.com/permissionlesstech/bitchat/pull/1927) · [Upstream diagnostic log](https://github.com/bitcoin-core/secp256k1/pull/1801) |

Only the `ecdh`, `extrakeys` and `schnorrsig` modules are vendored and enabled. `Package.swift` sets `ECMULT_WINDOW_SIZE=8`, `COMB_BLOCKS=2` and `COMB_TEETH=5` to match the cut-down tables. A larger window or other `COMB_*` values stop the build with an `#error`.

`src/ecmult_compute_table*.h` and `src/ecmult_gen_compute_table*.h` are vendored but not compiled. Upstream uses them only in its table generators.

## How to check

CI automatically verifies every vendored file under `localPackages/BitSecp256k1/Sources/CLibSecp256k1` against the committed SHA-256 manifest `scripts/secp256k1.sha256` via:

```sh
bash scripts/verify-secp256k1-provenance.sh
```

From the repo root, you can also list the vendored blob hashes directly:

```sh
git ls-tree -r HEAD -- localPackages/BitSecp256k1/Sources/CLibSecp256k1
```

List the upstream blob hashes at the pinned commit:

```sh
gh api 'repos/bitcoin-core/secp256k1/git/trees/1a53f4961f337b4d166c25fce72ef0dc88806618?recursive=1' \
  --jq '.tree[] | select(.type == "blob") | .sha + " " + .path'
```

Each vendored file must have the same blob hash as the upstream file at the same path, except the three files in the table above.

Check the two cut-down tables. Each command prints nothing when the file matches:

```sh
curl -sL https://raw.githubusercontent.com/bitcoin-core/secp256k1/1a53f4961f337b4d166c25fce72ef0dc88806618/src/precomputed_ecmult.c \
  | sed -n "1,92p;8235,8312p;16455,16456p" | sed "9s/> 15/> 8/" \
  | diff - localPackages/BitSecp256k1/Sources/CLibSecp256k1/src/precomputed_ecmult.c

curl -sL https://raw.githubusercontent.com/bitcoin-core/secp256k1/1a53f4961f337b4d166c25fce72ef0dc88806618/src/precomputed_ecmult_gen.c \
  | sed -n "1,44p;1775,1779p" \
  | diff - localPackages/BitSecp256k1/Sources/CLibSecp256k1/src/precomputed_ecmult_gen.c
```

## Updating

1. Read the release notes of the new upstream tag, and look for security fixes.
2. Copy the same files from the new tag, and cut the two tables down again for the settings in `Package.swift`.
3. Update the tag, the commit and the line ranges in this note.
4. Compare the narrowing diagnostics from the old and new pins using the check below.
5. Run the constant-time check below.
6. Run `swift test -c release --package-path localPackages/BitSecp256k1` and the app tests. Only Release uses the compile level that ships.

### Check narrowing diagnostics

Make a temporary copy of `localPackages/BitSecp256k1` at each pin, omitting any `.build` directory. In each copy, comment out the `#pragma clang diagnostic ignored "-Wshorten-64-to-32"` line in `Sources/CLibSecp256k1/secp256k1_wrapper.c`. Run the following command from each copy with the same toolchain.

```sh
swift build -Xcc -Wshorten-64-to-32
```

Compare the reported warning sites and inspect any new ones before adopting the new pin. If the candidate build reports zero warnings in this category from the vendored entry point on the affected configuration, reassess whether the wrapper is still needed.

### Check constant time

The run time of secret-key code must not depend on the secret. A compiler can break this rule, and the compile level in `Package.swift` changes which optimizations it runs. Upstream [advises against `-Os`](https://github.com/bitcoin-core/secp256k1/discussions/1436#discussioncomment-7432406) for this reason. So run upstream's test when the pin or the level changes. It needs Linux with clang and valgrind. Run it in a temporary copy of `localPackages/BitSecp256k1/Sources/CLibSecp256k1`, with the level and the defines from `Package.swift`:

```sh
curl -fsSLo src/ctime_tests.c https://raw.githubusercontent.com/bitcoin-core/secp256k1/1a53f4961f337b4d166c25fce72ef0dc88806618/src/ctime_tests.c

clang -Oz -std=c89 -w -g -Iinclude -DVALGRIND \
  -DECMULT_WINDOW_SIZE=8 -DCOMB_BLOCKS=2 -DCOMB_TEETH=5 \
  -DENABLE_MODULE_EXTRAKEYS -DENABLE_MODULE_SCHNORRSIG -DENABLE_MODULE_ECDH \
  secp256k1_wrapper.c src/precomputed_ecmult.c src/precomputed_ecmult_gen.c src/ctime_tests.c \
  -o ctime_tests

valgrind --error-exitcode=1 ./ctime_tests
```

Valgrind must report 0 errors. At `v0.7.1`, `-Oz`, `-Os`, `-O2` and `-O3` pass with clang 19 on arm64 and clang 21 on x86_64. This check does not cover Apple's clang, which runs only on macOS.
