import os
import re
import shutil
import subprocess
import tempfile
import textwrap
from pathlib import Path
import unittest


REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
WORKFLOWS_DIR = REPOSITORY_ROOT / ".github/workflows"
SOURCE_MANIFEST_WORKFLOW = REPOSITORY_ROOT / ".github/workflows/source-manifest.yml"
ARTI_PROVENANCE_WORKFLOW = REPOSITORY_ROOT / ".github/workflows/arti-provenance.yml"
SWIFT_TESTS_WORKFLOW = REPOSITORY_ROOT / ".github/workflows/swift-tests.yml"
PUSH_GATEWAY_DOCKERFILE = REPOSITORY_ROOT / "push-gateway/Dockerfile"
BUILD_IOS_SCRIPT = REPOSITORY_ROOT / "localPackages/Arti/build-ios.sh"
ARTI_PROVENANCE_DOC = REPOSITORY_ROOT / "docs/ARTI-BINARY-PROVENANCE.md"
ARTI_BUILD_INPUTS_DIGEST_SCRIPT = REPOSITORY_ROOT / "scripts/arti-build-inputs-digest.sh"
ROOT_PACKAGE_RESOLVED = REPOSITORY_ROOT / "Package.resolved"
XCODE_PACKAGE_RESOLVED = (
    REPOSITORY_ROOT
    / "bitchat.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
)

SHA_PINNED_USES = re.compile(r"uses:\s*[\w.-]+/[\w.-]+(?:/[\w.-]+)*@[0-9a-f]{40}\b")
ANY_USES = re.compile(r"uses:\s*([^\s#]+)")
# The whole `uses:` value: owner/repo[/path]@<40-hex commit>, nothing after it.
FULL_SHA_PIN = re.compile(r"\A[\w.-]+/[\w.-]+(?:/[\w.-]+)*@[0-9a-f]{40}\Z")
# Container / Dockerfile base image pinned by immutable SHA-256 digest.
DIGEST_PINNED_IMAGE = re.compile(r"\A[^\s@]+@sha256:[0-9a-f]{64}\Z")
# YAML block scalar header: | or >, optional chomping and indent indicators,
# optional comment.
BLOCK_SCALAR_HEADER = re.compile(r"[|>](?:[1-9][+-]?|[+-][1-9]?)?(?:\s+#.*)?")


def strip_comments(text: str) -> str:
    return "\n".join(
        line for line in text.splitlines() if not line.lstrip().startswith("#")
    )


def _strip_yaml_scalar(value: str) -> str:
    cleaned = re.split(r"\s+#", value.strip(), maxsplit=1)[0].strip()
    if len(cleaned) >= 2 and cleaned[0] == cleaned[-1] and cleaned[0] in {"'", '"'}:
        return cleaned[1:-1]
    return cleaned


def extract_container_images(text: str) -> list[str]:
    """Return every image declared under a workflow job's `container:` key."""
    images: list[str] = []
    lines = strip_comments(text).splitlines()
    i = 0
    while i < len(lines):
        match = re.match(r"^(\s*)container:\s*(.*)$", lines[i])
        if not match:
            i += 1
            continue
        indent = len(match.group(1))
        rest = _strip_yaml_scalar(match.group(2))
        if rest:
            images.append(rest)
            i += 1
            continue
        i += 1
        while i < len(lines):
            current = lines[i]
            if current.strip() == "":
                i += 1
                continue
            current_indent = len(current) - len(current.lstrip(" "))
            if current_indent <= indent:
                break
            image_match = re.match(r"^\s*image:\s*(.+)$", current)
            if image_match:
                images.append(_strip_yaml_scalar(image_match.group(1)))
            i += 1
    return images


def extract_dockerfile_from_images(text: str) -> list[str]:
    """Return external base images referenced by `FROM` instructions."""
    images: list[str] = []
    stage_aliases: set[str] = set()
    for line in strip_comments(text).splitlines():
        match = re.match(r"^\s*FROM\s+(.+)$", line, re.IGNORECASE)
        if not match:
            continue
        tokens = match.group(1).split()
        idx = 0
        while idx < len(tokens) and tokens[idx].startswith("--"):
            idx += 1
        if idx >= len(tokens):
            continue
        image = tokens[idx]
        if image.lower() != "scratch" and image.lower() not in stage_aliases:
            images.append(image)
        if idx + 2 < len(tokens) and tokens[idx + 1].upper() == "AS":
            stage_aliases.add(tokens[idx + 2].lower())
    return images


def extract_run_blocks(text: str) -> list[str]:
    blocks: list[str] = []
    lines = text.splitlines()
    i = 0
    while i < len(lines):
        line = lines[i]
        match = re.match(r"^(\s*)(-\s+)?run:\s*(.*)$", line)
        if not match:
            i += 1
            continue
        # Block lines sit deeper than the `run` key. In the list form
        # `- run: |` that key starts after the dash.
        indent = len(match.group(1)) + len(match.group(2) or "")
        rest = match.group(3).strip()
        if BLOCK_SCALAR_HEADER.fullmatch(rest):
            block_lines: list[str] = []
            i += 1
            while i < len(lines):
                current = lines[i]
                if current.strip() == "":
                    block_lines.append("")
                    i += 1
                    continue
                current_indent = len(current) - len(current.lstrip(" "))
                if current_indent <= indent:
                    break
                block_lines.append(current)
                i += 1
            blocks.append("\n".join(block_lines))
        else:
            blocks.append(rest)
            i += 1
    return blocks


class SourceManifestWorkflowTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.workflow = SOURCE_MANIFEST_WORKFLOW.read_text(encoding="utf-8")
        cls.directives = strip_comments(cls.workflow)

    def test_no_expression_interpolation_in_run_blocks(self) -> None:
        for block in extract_run_blocks(self.directives):
            self.assertNotIn(
                "${{",
                block,
                "source-manifest.yml must pass untrusted inputs via env vars, never inline ${{ }} in run:",
            )

    def test_all_actions_are_pinned_by_commit_sha(self) -> None:
        uses_matches = ANY_USES.findall(self.directives)
        self.assertGreaterEqual(len(uses_matches), 3)
        for line in self.directives.splitlines():
            if "uses:" in line:
                self.assertRegex(line, SHA_PINNED_USES)

    def test_checkout_disables_persisted_credentials(self) -> None:
        self.assertIn("persist-credentials: false", self.directives)


class ArtiProvenanceWorkflowTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.workflow = ARTI_PROVENANCE_WORKFLOW.read_text(encoding="utf-8")
        cls.directives = strip_comments(cls.workflow)

    def test_workflow_declares_read_only_permissions(self) -> None:
        self.assertIn("permissions:\n  contents: read", self.directives)

    def test_workflow_triggers_on_self_modification(self) -> None:
        self.assertEqual(
            2,
            self.directives.count(".github/workflows/arti-provenance.yml"),
            "Both push and pull_request path filters must include arti-provenance.yml",
        )

    def test_workflow_triggers_on_every_script_it_runs(self) -> None:
        scripts = sorted(set(re.findall(r"\bbash (scripts/[\w./-]+)", self.directives)))
        self.assertTrue(scripts, "The workflow is expected to call a helper script")
        for trigger in ("push", "pull_request"):
            block = re.search(
                rf"^  {trigger}:\n(.*?)(?=^  \S|^\S)",
                self.directives,
                re.MULTILINE | re.DOTALL,
            )
            self.assertIsNotNone(block)
            for script in scripts:
                self.assertIn(
                    f'- "{script}"',
                    block.group(1),
                    f"The {trigger} path filter must include {script}",
                )

    def test_hashes_entire_xcframework_tree_without_maxdepth(self) -> None:
        self.assertNotIn("-maxdepth", self.directives)
        self.assertIn(
            "find localPackages/Arti/Frameworks/arti.xcframework -type f -print0",
            self.directives,
        )

    def test_binary_change_requires_build_input_not_doc_only(self) -> None:
        self.assertIn(
            "grep -Eq '^localPackages/Arti/(Cargo\\.(toml|lock)|build-ios\\.sh|arti-bitchat/)'",
            self.directives,
        )
        self.assertNotIn(
            "|docs/ARTI-BINARY-PROVENANCE\\.md)",
            self.directives,
        )

    def test_no_expression_interpolation_in_run_blocks(self) -> None:
        for block in extract_run_blocks(self.directives):
            self.assertNotIn("${{", block)

    def test_all_actions_are_pinned_by_commit_sha(self) -> None:
        for line in self.directives.splitlines():
            if "uses:" in line:
                self.assertRegex(line, SHA_PINNED_USES)

    def test_change_detection_does_not_shallow_fetch_the_base(self) -> None:
        # Checkout already has full history. A second --depth fetch cuts the
        # history of a newer base tip, and "base...HEAD" has no merge base.
        self.assertNotIn("--depth", self.directives)


class ArtiBuildInputsDigestTests(unittest.TestCase):
    """The provenance doc records the digest of the inputs the vendored library
    was built from. These tests run the workflow's own shell against a small
    repository, so they hold for what CI executes, not for its text.
    """

    DIGEST_LINE = re.compile(r"^[0-9a-f]{64}  arti build inputs$", re.MULTILINE)
    BINARY = "localPackages/Arti/Frameworks/arti.xcframework/ios-arm64/libarti_bitchat.a"
    PLIST = "localPackages/Arti/Frameworks/arti.xcframework/Info.plist"
    BUILD_SCRIPT = "localPackages/Arti/build-ios.sh"
    SOURCE = "localPackages/Arti/arti-bitchat/src/lib.rs"
    DOC = "docs/ARTI-BINARY-PROVENANCE.md"

    def setUp(self) -> None:
        self.repo = Path(tempfile.mkdtemp(prefix="arti-provenance-"))
        self.addCleanup(shutil.rmtree, self.repo, ignore_errors=True)
        for path, text in {
            "localPackages/Arti/Cargo.toml": "[workspace]\n",
            "localPackages/Arti/Cargo.lock": "version = 4\n",
            self.BUILD_SCRIPT: "#!/bin/sh\n",
            "localPackages/Arti/arti-bitchat/Cargo.toml": "[package]\n",
            self.SOURCE: "// first\n",
            self.BINARY: "first build\n",
            self.PLIST: "first plist\n",
        }.items():
            self.write(path, text)
        script = self.repo / "scripts/arti-build-inputs-digest.sh"
        script.parent.mkdir(parents=True)
        shutil.copy(ARTI_BUILD_INPUTS_DIGEST_SCRIPT, script)
        self.git("init", "--quiet", "--initial-branch=main")
        self.git("add", "--all")
        self.write(self.DOC, f"{self.digest()}  arti build inputs\n")
        self.base = self.commit("first build")

    def write(self, path: str, text: str) -> None:
        target = self.repo / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text, encoding="utf-8")

    def git(self, *arguments: str) -> str:
        result = subprocess.run(
            ["git", "-c", "user.name=test", "-c", "user.email=test@example.invalid", *arguments],
            cwd=self.repo, check=True, capture_output=True, text=True,
        )
        return result.stdout.strip()

    def commit(self, message: str) -> str:
        self.git("add", "--all")
        self.git("commit", "--quiet", "--message", message)
        return self.git("rev-parse", "HEAD")

    def digest(self) -> str:
        result = subprocess.run(
            ["bash", "scripts/arti-build-inputs-digest.sh"],
            cwd=self.repo, check=True, capture_output=True, text=True,
        )
        return result.stdout.strip()

    def run_block(self, marker: str, **environment: str) -> subprocess.CompletedProcess:
        workflow = strip_comments(ARTI_PROVENANCE_WORKFLOW.read_text(encoding="utf-8"))
        blocks = [block for block in extract_run_blocks(workflow) if marker in block]
        self.assertEqual(1, len(blocks), f"expected one run block containing {marker!r}")
        return subprocess.run(
            ["bash", "-c", textwrap.dedent(blocks[0])],
            cwd=self.repo, capture_output=True, text=True,
            env={**os.environ, **environment},
        )

    def compare_inputs(self, ref_type: str) -> subprocess.CompletedProcess:
        return self.run_block("$GITHUB_REF_TYPE", GITHUB_REF_TYPE=ref_type)

    def check_changed_files(self) -> subprocess.CompletedProcess:
        return self.run_block(
            'git diff --name-only "$base"...HEAD',
            MERGE_GROUP_BASE_SHA=self.base, BASE_REF="",
        )

    def test_digest_follows_tracked_build_inputs_only(self) -> None:
        first = self.digest()
        self.assertRegex(first, r"\A[0-9a-f]{64}\Z")

        self.write("localPackages/Arti/arti-bitchat/target/release/build.o", "output\n")
        self.write(self.BINARY, "second build\n")
        self.assertEqual(first, self.digest())

        self.write(self.SOURCE, "// second\n")
        self.assertNotEqual(first, self.digest())

    def test_inputs_that_match_the_recorded_digest_pass_on_a_release_tag(self) -> None:
        result = self.compare_inputs("tag")
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)

    def test_library_older_than_its_source_fails_a_release_tag(self) -> None:
        self.write(self.SOURCE, "// changed without a rebuild\n")
        self.commit("source only")

        result = self.compare_inputs("tag")
        self.assertEqual(1, result.returncode, result.stdout + result.stderr)
        self.assertIn("::error::", result.stdout)

    def test_library_older_than_its_source_warns_off_release_tags(self) -> None:
        self.write(self.SOURCE, "// changed without a rebuild\n")
        self.commit("source only")

        result = self.compare_inputs("branch")
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertIn("::warning::", result.stdout)

    def test_missing_or_repeated_digest_fails(self) -> None:
        recorded = (self.repo / self.DOC).read_text(encoding="utf-8")
        for text in ("no digest here\n", recorded + recorded):
            with self.subTest(text=text):
                self.write(self.DOC, text)
                result = self.compare_inputs("branch")
                self.assertEqual(1, result.returncode, result.stdout + result.stderr)

    def test_digest_cannot_change_without_the_binary(self) -> None:
        self.write(self.SOURCE, "// changed without a rebuild\n")
        self.write(self.DOC, f"{self.digest()}  arti build inputs\n")
        self.commit("source and digest, no rebuild")

        result = self.check_changed_files()
        self.assertEqual(1, result.returncode, result.stdout + result.stderr)
        self.assertIn("digest changed but no libarti_bitchat.a did", result.stdout)

    def test_digest_cannot_change_with_another_framework_file_only(self) -> None:
        self.write(self.SOURCE, "// changed without a rebuild\n")
        self.write(self.PLIST, "second plist\n")
        self.write(self.DOC, f"{self.digest()}  arti build inputs\n")
        self.commit("source, plist and digest, no rebuild")

        result = self.check_changed_files()
        self.assertEqual(1, result.returncode, result.stdout + result.stderr)
        self.assertIn("digest changed but no libarti_bitchat.a did", result.stdout)

    def test_rebuild_with_the_same_bytes_needs_a_line_for_the_new_digest(self) -> None:
        first = self.digest()
        self.write(self.BUILD_SCRIPT, "#!/bin/sh\n# a comment\n")
        recorded = f"{self.digest()}  arti build inputs\n"
        for line, expected in (
            ("", 1),
            (f"{first}  rebuilt byte-identical\n", 1),
            (f"{self.digest()}  rebuilt byte-identical\n", 0),
        ):
            with self.subTest(line=line):
                self.write(self.DOC, recorded + line)
                self.commit("build script and digest, same library")
                result = self.check_changed_files()
                self.assertEqual(expected, result.returncode, result.stdout + result.stderr)

        result = self.compare_inputs("tag")
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)

    def test_library_can_follow_source_that_landed_earlier(self) -> None:
        self.write(self.SOURCE, "// landed first\n")
        self.base = self.commit("source only")
        self.write(self.BINARY, "second build\n")
        for digest, expected in (("0" * 64, 1), (self.digest(), 0)):
            with self.subTest(digest=digest):
                self.write(self.DOC, f"{digest}  arti build inputs\n")
                self.commit("library and digest")
                result = self.check_changed_files()
                self.assertEqual(expected, result.returncode, result.stdout + result.stderr)

    def test_library_cannot_change_alone(self) -> None:
        self.write(self.BINARY, "unexplained build\n")
        self.commit("library only")

        result = self.check_changed_files()
        self.assertEqual(1, result.returncode, result.stdout + result.stderr)

    def test_moving_the_digest_line_is_no_evidence_for_a_new_library(self) -> None:
        recorded = f"{self.digest()}  arti build inputs\n"
        self.write(self.DOC, recorded + "first line\nsecond line\n")
        self.base = self.commit("longer document")
        self.write(self.DOC, "first line\nsecond line\n" + recorded)
        self.write(self.BINARY, "unexplained build\n")
        self.commit("library and a moved digest")
        self.assertIn(f"-{recorded}", self.git("diff", self.base, "HEAD", "--", self.DOC))

        result = self.check_changed_files()
        self.assertEqual(1, result.returncode, result.stdout + result.stderr)

    def test_digest_changes_together_with_a_rebuilt_binary(self) -> None:
        self.write(self.SOURCE, "// changed and rebuilt\n")
        self.write(self.BINARY, "second build\n")
        self.write(self.DOC, f"{self.digest()}  arti build inputs\n")
        self.commit("source, binary and digest")

        result = self.check_changed_files()
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)

    def test_first_recorded_digest_needs_no_rebuild(self) -> None:
        self.write(self.DOC, "no digest yet\n")
        self.base = self.commit("before the digest was recorded")
        self.write(self.DOC, f"{self.digest()}  arti build inputs\n")
        self.commit("record the digest")

        result = self.check_changed_files()
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)

    def test_document_records_exactly_one_digest(self) -> None:
        document = ARTI_PROVENANCE_DOC.read_text(encoding="utf-8")
        self.assertEqual(1, len(self.DIGEST_LINE.findall(document)))

    def test_release_tags_run_the_workflow(self) -> None:
        workflow = strip_comments(ARTI_PROVENANCE_WORKFLOW.read_text(encoding="utf-8"))
        push = re.search(r"^  push:\n(.*?)(?=^  \S)", workflow, re.MULTILINE | re.DOTALL)
        self.assertIsNotNone(push)
        self.assertIn('tags:\n      - "v*"', push.group(1))


class AllWorkflowFilesTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.workflows = sorted(
            [*WORKFLOWS_DIR.glob("*.yml"), *WORKFLOWS_DIR.glob("*.yaml")]
        )

    def test_workflow_files_are_found(self) -> None:
        self.assertTrue(self.workflows, f"no workflow files in {WORKFLOWS_DIR}")

    def test_all_actions_are_pinned_by_commit_sha(self) -> None:
        for path in self.workflows:
            directives = strip_comments(path.read_text(encoding="utf-8"))
            for line in directives.splitlines():
                match = ANY_USES.search(line)
                if match:
                    with self.subTest(workflow=path.name, line=line.strip()):
                        self.assertRegex(match.group(1), FULL_SHA_PIN)

    def test_no_expression_interpolation_in_run_blocks(self) -> None:
        # Raw text: GitHub expands ${{ }} in every line of a run: block,
        # shell comment lines included.
        for path in self.workflows:
            for block in extract_run_blocks(path.read_text(encoding="utf-8")):
                with self.subTest(workflow=path.name):
                    self.assertNotIn("${{", block)

    def test_all_container_images_are_pinned_by_sha256_digest(self) -> None:
        discovered: list[tuple[str, str]] = []
        for path in self.workflows:
            images = extract_container_images(path.read_text(encoding="utf-8"))
            for image in images:
                discovered.append((path.name, image))
                with self.subTest(workflow=path.name, image=image):
                    self.assertRegex(
                        image,
                        DIGEST_PINNED_IMAGE,
                        f"Floating container image '{image}' in {path.name} must be pinned with @sha256:<64 hex>",
                    )
        self.assertGreaterEqual(
            len(discovered),
            2,
            "Expected at least two pinned container images across workflow files",
        )

    def test_push_gateway_dockerfile_from_images_are_pinned_by_sha256_digest(self) -> None:
        images = extract_dockerfile_from_images(
            PUSH_GATEWAY_DOCKERFILE.read_text(encoding="utf-8")
        )
        self.assertGreaterEqual(
            len(images),
            2,
            "Expected builder and runtime FROM images in push-gateway/Dockerfile",
        )
        for image in images:
            with self.subTest(image=image):
                self.assertRegex(
                    image,
                    DIGEST_PINNED_IMAGE,
                    f"Floating Dockerfile base image '{image}' must be pinned with @sha256:<64 hex>",
                )

    def test_image_pinning_extractors_and_regex_reject_floating_tags(self) -> None:
        digest = "a" * 64
        sample_workflow = (
            "jobs:\n"
            "  a:\n"
            f"    container: swift:6.0-noble@sha256:{digest}\n"
            "  b:\n"
            "    container:\n"
            "      image: 'swift:6.0-noble' # floating\n"
        )
        self.assertEqual(
            [f"swift:6.0-noble@sha256:{digest}", "swift:6.0-noble"],
            extract_container_images(sample_workflow),
        )
        sample_dockerfile = (
            f"FROM --platform=$BUILDPLATFORM swift:6.0-noble@sha256:{digest} AS build\n"
            "FROM build AS derived\n"
            "FROM scratch\n"
            "FROM swift:6.0-noble-slim\n"
        )
        self.assertEqual(
            [f"swift:6.0-noble@sha256:{digest}", "swift:6.0-noble-slim"],
            extract_dockerfile_from_images(sample_dockerfile),
        )
        self.assertRegex(f"swift:6.0-noble@sha256:{digest}", DIGEST_PINNED_IMAGE)
        self.assertNotRegex("swift:6.0-noble", DIGEST_PINNED_IMAGE)
        self.assertNotRegex("swift:6.0-noble@sha256:deadbeef", DIGEST_PINNED_IMAGE)


class BuildIosAndSwiftTestsHardeningTests(unittest.TestCase):
    def test_build_ios_uses_locked_exact_target_match_and_no_eval(self) -> None:
        script = strip_comments(BUILD_IOS_SCRIPT.read_text(encoding="utf-8"))
        self.assertIn("grep -qx \"$target\"", script)
        self.assertIn("cargo build --release --locked", script)
        self.assertNotRegex(script, r"\beval\b")

    def test_xcode_package_resolved_matches_root_package_resolved(self) -> None:
        pbxproj = (REPOSITORY_ROOT / "bitchat.xcodeproj/project.pbxproj").read_text(
            encoding="utf-8"
        )
        package_swift = (REPOSITORY_ROOT / "Package.swift").read_text(encoding="utf-8")
        has_remote_packages = (
            "XCRemoteSwiftPackageReference" in pbxproj
            or ".package(url:" in package_swift
        )
        if not has_remote_packages:
            self.assertFalse(
                ROOT_PACKAGE_RESOLVED.exists(),
                "Stale root Package.resolved should not remain when all packages are local",
            )
            self.assertFalse(
                XCODE_PACKAGE_RESOLVED.exists(),
                "Stale Xcode Package.resolved should not remain when all packages are local",
            )
            return

        self.assertTrue(
            XCODE_PACKAGE_RESOLVED.exists(),
            "Xcode SwiftPM Package.resolved must be committed to pin remote package revisions",
        )
        self.assertEqual(
            ROOT_PACKAGE_RESOLVED.read_text(encoding="utf-8"),
            XCODE_PACKAGE_RESOLVED.read_text(encoding="utf-8"),
        )

    def test_swift_tests_workflow_checks_ios_device_and_pins_actions(self) -> None:
        directives = strip_comments(SWIFT_TESTS_WORKFLOW.read_text(encoding="utf-8"))
        self.assertIn("permissions:\n  contents: read", directives)
        self.assertIn("-sdk iphoneos", directives)
        self.assertIn("-onlyUsePackageVersionsFromResolvedFile", directives)
        self.assertIn("verify-secp256k1-provenance.sh", directives)
        self.assertIn("swift test --package-path push-gateway", directives)
        for line in directives.splitlines():
            if "uses:" in line:
                self.assertRegex(line, SHA_PINNED_USES)

    def test_swift_tests_push_filter_reincludes_docs_test_vectors(self) -> None:
        directives = strip_comments(SWIFT_TESTS_WORKFLOW.read_text(encoding="utf-8"))
        push_match = re.search(
            r"^on:\n  push:\n(.*?)(?=^  \w+:)", directives, re.MULTILINE | re.DOTALL
        )
        self.assertIsNotNone(push_match, "missing on.push block in swift-tests.yml")
        push_block = push_match.group(1)
        self.assertNotIn("paths-ignore:", push_block)
        patterns = [
            m.group(1)
            for line in push_block.splitlines()
            if (m := re.match(r'^\s*-\s*"([^"]+)"\s*$', line))
        ]
        # Exclude-docs must come before re-including docs/*-test-vectors.json
        # because GitHub Actions evaluates `paths` sequentially (last match wins).
        self.assertIn("**", patterns)
        self.assertIn("!docs/**", patterns)
        self.assertIn("docs/*-test-vectors.json", patterns)
        self.assertLess(
            patterns.index("!docs/**"),
            patterns.index("docs/*-test-vectors.json"),
            "docs/*-test-vectors.json must appear after !docs/** so last-match-wins re-includes it",
        )

    def test_all_workflows_use_consistent_checkout_sha(self) -> None:
        shas = set()
        for path in sorted(WORKFLOWS_DIR.glob("*.yml")):
            directives = strip_comments(path.read_text(encoding="utf-8"))
            for match in re.finditer(r"uses:\s+actions/checkout@([0-9a-f]{40})", directives):
                shas.add(match.group(1))
        self.assertEqual(len(shas), 1, f"Inconsistent actions/checkout SHAs across workflows: {shas}")

    def test_merge_group_runs_full_universal_builds_and_full_ios_suite(self) -> None:
        directives = strip_comments(SWIFT_TESTS_WORKFLOW.read_text(encoding="utf-8"))
        self.assertIn("merge_group:", directives)

        universal_lines = [
            line.strip()
            for line in directives.splitlines()
            if "BUILD_UNIVERSAL:" in line
        ]
        self.assertEqual(
            len(universal_lines),
            2,
            "Expected BUILD_UNIVERSAL env expressions for both iOS simulator and macOS Release builds",
        )
        for line in universal_lines:
            with self.subTest(expr=line):
                self.assertIn("github.event_name == 'push'", line)
                self.assertIn("github.event_name == 'merge_group'", line)

        full_ios_lines = [
            line.strip()
            for line in directives.splitlines()
            if "RUN_FULL_IOS_SUITE:" in line
        ]
        self.assertEqual(
            len(full_ios_lines),
            1,
            "Expected RUN_FULL_IOS_SUITE env expression in ios-tests job",
        )
        for line in full_ios_lines:
            with self.subTest(expr=line):
                self.assertIn("github.event_name == 'push'", line)
                self.assertIn("github.event_name == 'merge_group'", line)

    def test_macos_host_bundle_tests_actually_execute_in_ci(self) -> None:
        directives = strip_comments(SWIFT_TESTS_WORKFLOW.read_text(encoding="utf-8"))
        run_blocks = extract_run_blocks(directives)

        macos_build_blocks = [
            block
            for block in run_blocks
            if '-scheme "bitchat (macOS)"' in block and "build-for-testing" in block
        ]
        self.assertEqual(
            len(macos_build_blocks),
            1,
            "Expected a build-for-testing step for bitchat (macOS)",
        )

        macos_exec_blocks = [
            block
            for block in run_blocks
            if '-scheme "bitchat (macOS)"' in block and "test-without-building" in block
        ]
        self.assertEqual(
            len(macos_exec_blocks),
            1,
            "bitchatTests_macOS must actually execute via test-without-building, not only build-for-testing",
        )

        exec_block = macos_exec_blocks[0]
        self.assertIn("platform=macOS", exec_block)
        self.assertNotIn("generic/platform=macOS", exec_block)
        self.assertIn("-onlyUsePackageVersionsFromResolvedFile", exec_block)
        for suite in (
            "LocalizationCoverageTests",
            "AppInfoPlistContractTests",
            "GeoRelayDirectoryTests",
            "ViewSmokeTests",
        ):
            self.assertIn(
                f"-only-testing:bitchatTests_macOS/{suite}",
                exec_block,
                f"Expected macOS host-bundle test execution to include {suite}",
            )

        # Ensure build-for-testing and test-without-building share a derivedDataPath.
        build_dd = re.search(r"-derivedDataPath\s+(\S+)", macos_build_blocks[0])
        exec_dd = re.search(r"-derivedDataPath\s+(\S+)", exec_block)
        self.assertIsNotNone(build_dd, "macOS build-for-testing must set -derivedDataPath")
        self.assertIsNotNone(exec_dd, "macOS test-without-building must set -derivedDataPath")
        self.assertEqual(build_dd.group(1), exec_dd.group(1))


if __name__ == "__main__":
    unittest.main()
