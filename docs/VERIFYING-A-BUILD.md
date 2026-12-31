# Verifying bitchat

This document is about a specific risk: getting a copy of bitchat that someone has modified.

It matters because the repository has been the target of takedown demands. When a repository or a releases page becomes unavailable, mirrors appear, and people who need the app during a shutdown install whatever they can find. That is exactly the moment a trojaned build reaches the people with the most to lose. A modified bitchat can log plaintext, ship keys off the device, or weaken the mesh, and it will look and behave normally while doing it.

The honest summary is short. **Source can be verified. Compiled apps cannot, unless they come from the App Store.** Everything below elaborates on that.

## Getting the app

In order of how much verification is possible:

1. **The App Store.** Apple verifies the developer signature, and the binary cannot be altered without breaking it. This is the only channel where a compiled build is verifiable end to end, and it is the right recommendation for almost everyone.
2. **Build it yourself from verified source.** See below. Requires a Mac and Xcode, and gives you the strongest guarantee if you can do it.
3. **A compiled build from anywhere else.** Not verifiable. See "Builds from other sources".

## Verifying source

When a tag matching `v*` is pushed, [the source manifest workflow](../.github/workflows/source-manifest.yml) generates `SOURCE-MANIFEST.txt`. It records the tag, commit, Git tree hash and SHA-256 for every tracked file. Look for it on the release or in the workflow run's `source-manifest` artifact.

Keep the downloaded manifest *outside* the source tree (say, `/tmp`) — a stray copy inside the checkout would itself trip the completeness checks below. Then check a copy of the source against it:

```sh
# From the root of the source you obtained, with the manifest at /tmp
grep -v '^#' /tmp/SOURCE-MANIFEST.txt > /tmp/files.sha256
shasum -a 256 -c /tmp/files.sha256
```

Any `FAILED` line means that file differs from the released source. Investigate before building.

That check alone is not enough. `shasum -c` verifies the files the manifest lists and says nothing about files it does not list — and the Xcode project compiles every source file present in the tree automatically, so a hostile mirror can pass the hash check by leaving every listed file intact and *adding* one. Confirm nothing extra is present:

```sh
# The manifest's path list must match the tree exactly — no missing files, no extras
grep -v '^#' /tmp/SOURCE-MANIFEST.txt | sed 's/^[0-9a-f]*  //' | LC_ALL=C sort > /tmp/manifest-paths
find . -type f ! -path './.git/*' | sed 's|^\./||' | LC_ALL=C sort > /tmp/actual-paths
diff /tmp/manifest-paths /tmp/actual-paths   # must print nothing
```

In a git checkout the same assurance is one command — it also catches extra files, because they show as untracked. `--ignored` matters: `.gitignore` covers paths like `build/`, plain `git status` would not report a planted file there, and Xcode compiles it all the same:

```sh
git status --porcelain --ignored      # must print nothing before you build
```

The single value that covers the whole tree is the git tree hash in the manifest header:

```sh
git rev-parse HEAD^{tree}   # must equal the "tree:" line in the manifest
```

Note the tree hash covers tracked content only; it does not see untracked files sitting in the working directory, which is why the emptiness checks above come first.

The manifest itself carries a provenance attestation tying it to the workflow run that produced it, so a manifest handed to you along with a mirror is checkable too:

```sh
gh attestation verify /tmp/SOURCE-MANIFEST.txt --repo permissionlesstech/bitchat
```

That last step is what makes this resistant to a hostile mirror. Without it, whoever gives you the source can give you a matching manifest.

### Verifying signed release tags

Starting with releases after `v2.2.3`, official release tags are signed with the maintainer OpenPGP release-signing key checked in at [docs/keys/bitchat-release-signing.asc](keys/bitchat-release-signing.asc):

- **UID:** `jack (BitChat Release Signing) <212554440+jackjackbits@users.noreply.github.com>`
- **Key type:** Ed25519 (`[SC]`, expires `2028-12-21`)
- **Key ID:** `DA12248D2C1D5C1A`
- **Fingerprint:** `6B9D FE27 FC3F 03A9 F0A5 3345 DA12 248D 2C1D 5C1A`

Import the public key, compare the fingerprint with a source outside GitHub (this document names none yet, see [Known gaps](#known-gaps)), and verify the tag before building:

```sh
gpg --import docs/keys/bitchat-release-signing.asc
gpg --fingerprint DA12248D2C1D5C1A
git verify-tag -v vX.Y.Z
git status --porcelain --ignored      # must print nothing
```

Confirm all of these:

- `git verify-tag` reports a good signature from `6B9DFE27FC3F03A9F0A53345DA12248D2C1D5C1A`.
- The `tag` line that `-v` prints says `vX.Y.Z`. Git does not compare that name with the ref name, so a mirror could offer an old signed tag as a new release.
- `git rev-parse 'refs/tags/vX.Y.Z^{commit}'` matches `git rev-parse HEAD`.

Tags through `v2.2.3` predate this key and are unsigned. Verify those with `SOURCE-MANIFEST.txt` and `gh attestation verify` above. Manifests start at `v1.7.1`, and some later releases have none attached. For a tag without a manifest, see [If the manifest is unavailable](#if-the-manifest-is-unavailable).

### If the manifest is unavailable

Obtain the expected commit ID from a trusted independent source. In a clean checkout, substitute the actual tag for `v1.2.3` below. The `^{commit}` suffix resolves both annotated and lightweight tags to their commits.

```sh
git rev-parse --verify 'refs/tags/v1.2.3^{commit}'
git rev-parse HEAD
git status --porcelain --ignored
```

Compare **both** commit IDs with the expected ID. The status command should print nothing. If the tag is signed and you know the maintainer's signing fingerprint independently, also run `git verify-tag -v v1.2.3` and confirm the signer and the version on the `tag` line.

## Builds from other sources

If you have an `.ipa`, an `.apk`, or a Mac app from a forum, a chat group, a file locker, or any mirror, you cannot verify it, and this project cannot help you verify it. There is no published signing key for compiled builds and no reproducible-build pipeline, so there is nothing to compare a binary against.

What to do instead, in order of preference: install from the App Store; build from verified source; or, if neither is possible, treat that build as untrusted — assume anything you type into it may be disclosed, do not use it for anything sensitive, and do not carry it somewhere it being on your phone is itself a risk.

Do not rely on the app looking right. A modified build has no reason to look different.

## For maintainers

1. Identify the tested commit with `git rev-parse HEAD`. Record the results of the [three-iPhone delivery check](DEVICE-DELIVERY-CHECK.md) alongside the build and simulator results.
2. Create and sign the tag locally before pushing it. For example, use `git tag -s v1.2.3 -m 'Release v1.2.3' HEAD`, substituting the release version. Check the signature with `git verify-tag v1.2.3` and compare `git rev-parse 'refs/tags/v1.2.3^{commit}'` with the tested commit.
3. Push that tag with `git push origin refs/tags/v1.2.3`. Check that `source-manifest.yml` succeeded and attached `SOURCE-MANIFEST.txt`. If the release did not exist when the workflow ran, attach the manifest from its artifact when publishing.
4. Publish the commit ID and signing fingerprint through an independent channel so readers can verify a mirror.

## Known gaps

- **No source for the signing key fingerprint outside GitHub.** A hostile mirror can replace the key, the fingerprint and this document together, and then the tag checks above pass. Publishing the fingerprint through a channel independent of GitHub, and naming that channel here, is the missing piece.
- **Historical tags through `v2.2.3` are unsigned.** The maintainer signing key (`6B9DFE27FC3F03A9F0A53345DA12248D2C1D5C1A`) was introduced after `v2.2.3`.
- **No verifiable compiled builds outside the App Store.** Closing this needs either a signed-and-notarized release pipeline or a reproducible build, and until one exists the guidance above stands.
- **No non-GitHub source mirror.** Every remote for this project is on the platform the takedown demands were served to. A mirror on independent infrastructure, published before it is needed, would mean a takedown does not remove the ability to verify.
