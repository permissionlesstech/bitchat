"""Static CI contracts for repo workflows, Docker packaging, Justfile, and build configs.

Encodes recurring historical infrastructure breakages so they fail fast in CI:
- Every GitHub Actions job declares timeout-minutes (prevents 360-minute hung runners)
- source-manifest.yml release upload is strictly gated to tag pushes (#1636)
- push-gateway tests run serially (--no-parallel) on both macOS and Linux (#3091)
- SwiftLint job enforces both root .swiftlint.yml and .swiftlint-production.yml
- push-gateway Dockerfile & entrypoint.sh chown /data and drop to non-root via setpriv
- .dockerignore excludes localPackages/BitSecp256k1/.build and push-gateway/.build
- Justfile parses cleanly without unescaped $$ bugs or stale xcodegen commands (#1525)
- Release.xcconfig pins Swift 6 language mode and complete strict concurrency (#3000)
"""

from pathlib import Path
import re
import shutil
import subprocess
import unittest


REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
WORKFLOWS_DIR = REPOSITORY_ROOT / ".github/workflows"
SWIFT_TESTS_WORKFLOW = WORKFLOWS_DIR / "swift-tests.yml"
SOURCE_MANIFEST_WORKFLOW = WORKFLOWS_DIR / "source-manifest.yml"
DOCKERFILE = REPOSITORY_ROOT / "push-gateway/Dockerfile"
ENTRYPOINT = REPOSITORY_ROOT / "push-gateway/entrypoint.sh"
DOCKERIGNORE = REPOSITORY_ROOT / ".dockerignore"
JUSTFILE = REPOSITORY_ROOT / "Justfile"
RELEASE_XCCONFIG = REPOSITORY_ROOT / "Configs/Release.xcconfig"
SWIFTLINT_CONFIG = REPOSITORY_ROOT / ".swiftlint.yml"
SWIFTLINT_GUARDRAILS_CONFIG = REPOSITORY_ROOT / ".swiftlint-guardrails.yml"
SWIFTLINT_PROD_CONFIG = REPOSITORY_ROOT / ".swiftlint-production.yml"


def extract_workflow_job_timeouts(text: str) -> dict[str, bool]:
    """Return {job_id: has_timeout_minutes} for each non-reusable job in a workflow.

    GitHub Actions forbids `timeout-minutes` on reusable workflow caller jobs
    (those with a job-level `uses:` key), so those jobs are exempt.
    """
    jobs: dict[str, bool] = {}
    reusable_jobs: set[str] = set()
    in_jobs = False
    current_job: str | None = None
    for line in text.splitlines():
        if re.match(r"^jobs:\s*$", line):
            in_jobs = True
            continue
        if in_jobs and re.match(r"^\S", line) and not line.startswith("#"):
            in_jobs = False
            current_job = None
        if not in_jobs:
            continue
        job_match = re.match(r"^  ([A-Za-z0-9_-]+):\s*$", line)
        if job_match:
            current_job = job_match.group(1)
            jobs[current_job] = False
        elif current_job is not None and re.match(r"^    uses:\s*\S+", line):
            reusable_jobs.add(current_job)
        elif current_job is not None and re.match(r"^    timeout-minutes:\s*\d+", line):
            jobs[current_job] = True
    return {job_id: has_timeout for job_id, has_timeout in jobs.items() if job_id not in reusable_jobs}


class WorkflowReliabilityContractTests(unittest.TestCase):
    def test_every_workflow_job_declares_timeout_minutes(self) -> None:
        workflows = sorted(
            [*WORKFLOWS_DIR.glob("*.yml"), *WORKFLOWS_DIR.glob("*.yaml")]
        )
        self.assertTrue(workflows)
        missing: list[str] = []
        for wf in workflows:
            job_timeouts = extract_workflow_job_timeouts(wf.read_text(encoding="utf-8"))
            self.assertTrue(job_timeouts, f"Expected at least one job in {wf.name}")
            for job_id, has_timeout in job_timeouts.items():
                if not has_timeout:
                    missing.append(f"{wf.name}:{job_id}")
        self.assertEqual(
            [],
            missing,
            "Every GitHub Actions job must declare timeout-minutes so hung jobs fail fast",
        )

    def test_timeout_extractor_catches_missing_timeout(self) -> None:
        sample = (
            "jobs:\n"
            "  good:\n"
            "    runs-on: ubuntu-latest\n"
            "    timeout-minutes: 10\n"
            "  reusable:\n"
            "    uses: ./.github/workflows/other.yml\n"
            "  bad:\n"
            "    runs-on: ubuntu-latest\n"
        )
        self.assertEqual({"good": True, "bad": False}, extract_workflow_job_timeouts(sample))

    def test_source_manifest_release_attach_is_gated_to_tag_pushes(self) -> None:
        text = SOURCE_MANIFEST_WORKFLOW.read_text(encoding="utf-8")
        self.assertIn(
            "if: github.event_name == 'push' && startsWith(github.ref, 'refs/tags/')",
            text,
            "Manual workflow_dispatch runs must never attach/overwrite release manifests (#1636)",
        )

    def test_push_gateway_tests_run_serially_in_ci(self) -> None:
        text = SWIFT_TESTS_WORKFLOW.read_text(encoding="utf-8")
        matches = re.findall(r"swift test[^\n]*--package-path push-gateway[^\n]*", text)
        self.assertGreaterEqual(
            len(matches),
            2,
            "Expected both macOS and Linux push-gateway swift test commands in swift-tests.yml",
        )
        for cmd in matches:
            with self.subTest(cmd=cmd):
                self.assertIn(
                    "--no-parallel",
                    cmd,
                    "push-gateway tests must run with --no-parallel in CI to avoid cooperative-pool starvation (#3091)",
                )

    def test_swiftlint_job_runs_root_guardrails_and_production_configs_strictly(self) -> None:
        text = SWIFT_TESTS_WORKFLOW.read_text(encoding="utf-8")
        self.assertTrue(SWIFTLINT_CONFIG.exists())
        self.assertTrue(SWIFTLINT_GUARDRAILS_CONFIG.exists())
        self.assertTrue(SWIFTLINT_PROD_CONFIG.exists())
        self.assertIn("swiftlint lint --strict --reporter github-actions-logging", text)
        self.assertIn(
            "swiftlint lint --strict --config .swiftlint-guardrails.yml --reporter github-actions-logging",
            text,
        )
        self.assertIn(
            "swiftlint lint --strict --config .swiftlint-production.yml --reporter github-actions-logging",
            text,
        )


class DockerAndPushGatewayPackagingTests(unittest.TestCase):
    def test_dockerfile_and_entrypoint_fix_data_permissions_and_drop_to_non_root(self) -> None:
        dockerfile = DOCKERFILE.read_text(encoding="utf-8")
        entrypoint = ENTRYPOINT.read_text(encoding="utf-8")

        self.assertIn("useradd", dockerfile)
        self.assertIn("bitchat", dockerfile)
        self.assertIn('ENTRYPOINT ["/app/entrypoint.sh"]', dockerfile)

        self.assertIn("chown bitchat:bitchat", entrypoint)
        self.assertIn("chmod 0700", entrypoint)
        self.assertIn("chmod 0600", entrypoint)
        self.assertIn("exec setpriv", entrypoint)

    def test_dockerignore_excludes_swiftpm_build_artifacts_and_signing_keys(self) -> None:
        dockerignore = DOCKERIGNORE.read_text(encoding="utf-8")
        for required in (
            "localPackages/BitSecp256k1/.build/",
            "push-gateway/.build/",
            "**/*.p8",
        ):
            self.assertIn(
                required,
                dockerignore,
                f".dockerignore must exclude {required} from Docker build context",
            )


class JustfileAndBuildConfigContractTests(unittest.TestCase):
    def test_justfile_has_no_double_dollar_bug_or_stale_xcodegen(self) -> None:
        content = JUSTFILE.read_text(encoding="utf-8")
        self.assertNotIn("xcodegen", content.lower())
        self.assertNotRegex(
            content,
            r"\$\$[A-Za-z_]",
            "Unintended $$ variable escaping breaks Justfile shell recipes (#1525)",
        )
        just_bin = shutil.which("just")
        if just_bin:
            proc = subprocess.run(
                [just_bin, "--justfile", str(JUSTFILE), "--list"],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(
                proc.returncode,
                0,
                f"Justfile failed `just --list` parse check:\n{proc.stderr}",
            )

    def test_release_xcconfig_pins_swift6_and_complete_strict_concurrency(self) -> None:
        xcconfig = RELEASE_XCCONFIG.read_text(encoding="utf-8")
        self.assertRegex(xcconfig, r"(?m)^SWIFT_VERSION\s*=\s*6\.0\s*$")
        self.assertRegex(xcconfig, r"(?m)^SWIFT_STRICT_CONCURRENCY\s*=\s*complete\s*$")

    def test_xcode_pbxproj_is_valid_and_free_of_machine_local_paths(self) -> None:
        pbxproj = REPOSITORY_ROOT / "bitchat.xcodeproj/project.pbxproj"
        text = pbxproj.read_text(encoding="utf-8")
        self.assertNotIn("/Users/", text, "project.pbxproj must not contain machine-local /Users/ paths")
        self.assertNotIn("<<<<<<<", text, "project.pbxproj contains merge conflict markers")
        self.assertIn("PBXFileSystemSynchronizedRootGroup", text)
        self.assertIn('SWIFT_VERSION = "$(SWIFT_VERSION)";', text)
        plutil = shutil.which("plutil")
        if plutil:
            proc = subprocess.run(
                [plutil, "-lint", str(pbxproj)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(
                proc.returncode,
                0,
                f"project.pbxproj failed plutil -lint:\n{proc.stdout}{proc.stderr}",
            )


if __name__ == "__main__":
    unittest.main()
