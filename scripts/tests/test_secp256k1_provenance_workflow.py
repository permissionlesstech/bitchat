from pathlib import Path
import os
import subprocess
import unittest

from test_ci_supply_chain_workflows import extract_run_blocks, strip_comments


REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
WORKFLOW_PATH = REPOSITORY_ROOT / ".github/workflows/secp256k1-provenance.yml"

VENDORED_C_FILE = "localPackages/BitSecp256k1/Sources/CLibSecp256k1/src/secp256k1.c"
MANIFEST = "scripts/secp256k1.sha256"
# Paths near the vendored files that the rule must not cover.
OTHER_FILES = [
    "localPackages/BitSecp256k1/Package.swift",
    "localPackages/BitSecp256k1/Sources/BitSecp256k1/BitSecp256k1.swift",
    "scripts/verify-secp256k1-provenance.sh",
    "docs/SECP256K1-PROVENANCE.md",
]
MAIN_REPO = "permissionlesstech/bitchat"
FORK_REPO = "contributor/bitchat"


class Secp256k1ProvenanceWorkflowTests(unittest.TestCase):
    """A pull request from another repository must not change the vendored
    libsecp256k1 files or their hash manifest. Most tests run the shell gate
    of the workflow on a given list of changed files.
    """

    @classmethod
    def setUpClass(cls) -> None:
        cls.directives = strip_comments(WORKFLOW_PATH.read_text(encoding="utf-8"))
        lines = next(
            block
            for block in extract_run_blocks(cls.directives)
            if "changed=$(" in block
        ).splitlines()
        changed_idx = next(
            idx for idx, line in enumerate(lines) if "changed=$(" in line
        )
        # The gate is the part after the `changed=` line. The tests give the
        # list of changed files on stdin, so they need no git repository.
        cls.gate = "set -euo pipefail\nchanged=$(cat)\n" + "\n".join(
            lines[changed_idx + 1 :]
        )

    def run_gate(
        self, changed_files: list[str], **env_overrides: str
    ) -> subprocess.CompletedProcess[str]:
        env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "EVENT_NAME": "pull_request",
            "HEAD_REPO": MAIN_REPO,
            "BASE_REPO": MAIN_REPO,
            **env_overrides,
        }
        return subprocess.run(
            ["/bin/bash", "-c", self.gate],
            input="\n".join(changed_files),
            env=env,
            text=True,
            capture_output=True,
            check=False,
        )

    def test_fork_pull_request_cannot_change_a_vendored_file(self) -> None:
        result = self.run_gate([*OTHER_FILES, VENDORED_C_FILE], HEAD_REPO=FORK_REPO)
        self.assertNotEqual(0, result.returncode)
        output = result.stdout + result.stderr
        self.assertIn("::error::Fork pull requests must not modify", output)
        # The message tells the contributor what to do.
        self.assertIn("upstream tag", output)
        self.assertIn("docs/SECP256K1-PROVENANCE.md", output)

    def test_fork_pull_request_cannot_change_only_the_manifest(self) -> None:
        result = self.run_gate([MANIFEST], HEAD_REPO=FORK_REPO)
        self.assertNotEqual(0, result.returncode)

    def test_deleted_fork_pull_request_fails_closed(self) -> None:
        # GitHub gives an empty head repository name when the fork is gone.
        result = self.run_gate([VENDORED_C_FILE, MANIFEST], HEAD_REPO="")
        self.assertNotEqual(0, result.returncode)

    def test_long_list_of_changed_files_does_not_hide_a_vendored_file(self) -> None:
        # The list is larger than a pipe buffer. `echo "$changed" | grep -q`
        # with pipefail reports "no match" for such a list.
        many_files = [f"bitchat/Generated/File{i}.swift" for i in range(10000)]
        result = self.run_gate([VENDORED_C_FILE, *many_files], HEAD_REPO=FORK_REPO)
        self.assertNotEqual(0, result.returncode)

    def test_fork_pull_request_can_change_other_files(self) -> None:
        result = self.run_gate(OTHER_FILES, HEAD_REPO=FORK_REPO)
        self.assertEqual(0, result.returncode, result.stderr)

    def test_same_repository_pull_request_can_change_vendored_files(self) -> None:
        result = self.run_gate([VENDORED_C_FILE, MANIFEST])
        self.assertEqual(0, result.returncode, result.stderr)

    def test_fork_can_change_vendored_files_inside_itself(self) -> None:
        # A pull request inside a fork: head and base are the same repository.
        result = self.run_gate(
            [VENDORED_C_FILE, MANIFEST], HEAD_REPO=FORK_REPO, BASE_REPO=FORK_REPO
        )
        self.assertEqual(0, result.returncode, result.stderr)

    def test_merge_group_passes(self) -> None:
        # A merge group has no pull request, so the head repository is empty.
        result = self.run_gate(
            [VENDORED_C_FILE, MANIFEST], EVENT_NAME="merge_group", HEAD_REPO=""
        )
        self.assertEqual(0, result.returncode, result.stderr)

    def test_gate_reads_the_repository_names_from_the_event(self) -> None:
        self.assertIn(
            "HEAD_REPO: ${{ github.event.pull_request.head.repo.full_name }}",
            self.directives,
        )
        self.assertIn("BASE_REPO: ${{ github.repository }}", self.directives)
        self.assertIn("EVENT_NAME: ${{ github.event_name }}", self.directives)

    def test_workflow_runs_when_the_vendored_files_or_the_manifest_change(self) -> None:
        for path in (
            "localPackages/BitSecp256k1/Sources/CLibSecp256k1/**",
            MANIFEST,
            ".github/workflows/secp256k1-provenance.yml",
        ):
            self.assertIn(f'      - "{path}"', self.directives)

    def test_change_detection_lists_the_old_path_of_a_moved_file(self) -> None:
        # Without --no-renames, git lists only the new path of a moved file.
        self.assertIn("git diff --name-only --no-renames", self.directives)

    def test_change_detection_does_not_shallow_fetch_the_base(self) -> None:
        # "base...HEAD" needs the merge base, so checkout gets the full history.
        self.assertIn("fetch-depth: 0", self.directives)
        self.assertNotIn("--depth", self.directives)

    def test_workflow_has_read_only_permissions(self) -> None:
        self.assertIn("permissions:\n  contents: read", self.directives)
        self.assertIn("persist-credentials: false", self.directives)


if __name__ == "__main__":
    unittest.main()
