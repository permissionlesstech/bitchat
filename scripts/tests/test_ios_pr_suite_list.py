"""Check the iOS suites that pull requests run in swift-tests.yml.

On a pull request the iOS simulator job runs only the listed suites; pushes to
main run every suite. A test under `#if os(iOS)` or `#if canImport(UIKit)` does
not compile in the SwiftPM job on macOS, so it runs on no pull request unless
its suite is on the list. The names of the macOS host-bundle suites are checked
here too.
"""

import re
from pathlib import Path
import textwrap
import unittest


REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
SWIFT_TESTS_WORKFLOW = REPOSITORY_ROOT / ".github/workflows/swift-tests.yml"
TESTS_DIR = REPOSITORY_ROOT / "bitchatTests"

SUITE_LOOP = re.compile(r"for suite in \\\n(.*?); do", re.DOTALL)
MACOS_SUITE = re.compile(r"-only-testing:bitchatTests_macOS/(\w+)")
TOP_LEVEL_TYPE = re.compile(
    r"^(?:@\w+\s+)*(?:(?:final|public|internal|private|fileprivate)\s+)*"
    r"(?:class|struct|enum|actor|extension)\s+(\w+)"
)
DIRECTIVE = re.compile(r"^\s*#(if|elseif|else|endif)\b(.*)$")
TEST_ATTRIBUTE = re.compile(r"^\s*@Test\b")
FUNCTION = re.compile(r"\bfunc\s+(\w+)\s*\(")
IOS_ONLY_TERMS = {"os(iOS)", "canImport(UIKit)"}
# Terms that are false in the SwiftPM job on macOS.
NOT_MACOS_TERMS = IOS_ONLY_TERMS | {"os(tvOS)", "os(visionOS)", "os(watchOS)"}


def listed_suites(workflow: str) -> list[str]:
    match = SUITE_LOOP.search(workflow)
    if match is None:
        return []
    return [name for name in match.group(1).split() if name != "\\"]


def is_ios_only(condition: str) -> bool:
    options = [
        {term.strip() for term in option.split("&&")}
        for option in condition.split("||")
    ]
    # Every `||` option must be false on macOS, and one of them must name iOS.
    return all(terms & NOT_MACOS_TERMS for terms in options) and any(
        terms & IOS_ONLY_TERMS for terms in options
    )


def ios_only_tests(source: str) -> list[tuple[int, str, str]]:
    """Return (line, suite, test) for each test that compiles only for iOS."""
    found = []
    branches: list[bool] = []  # one entry per open #if: is this branch iOS-only?
    suite = ""
    after_test_attribute = False
    for number, line in enumerate(source.splitlines(), start=1):
        directive = DIRECTIVE.match(line)
        if directive:
            keyword, condition = directive.group(1), directive.group(2).strip()
            if keyword == "if":
                branches.append(is_ios_only(condition))
            elif branches and keyword == "elseif":
                branches[-1] = is_ios_only(condition)
            elif branches and keyword == "else":
                branches[-1] = False
            elif branches and keyword == "endif":
                branches.pop()
            continue
        declaration = TOP_LEVEL_TYPE.match(line)
        if declaration:
            suite = declaration.group(1)
        if TEST_ATTRIBUTE.match(line):
            after_test_attribute = True
        function = FUNCTION.search(line)
        if function:
            name = function.group(1)
            is_test = after_test_attribute or name.startswith("test")
            if is_test and any(branches):
                found.append((number, suite, name))
            after_test_attribute = False
    return found


class IosPullRequestSuiteListTests(unittest.TestCase):
    maxDiff = None

    @classmethod
    def setUpClass(cls) -> None:
        workflow = SWIFT_TESTS_WORKFLOW.read_text(encoding="utf-8")
        cls.listed = listed_suites(workflow)
        cls.macos_listed = MACOS_SUITE.findall(workflow)
        cls.sources = {
            path: path.read_text(encoding="utf-8")
            for path in sorted(TESTS_DIR.rglob("*.swift"))
        }

    def test_suite_list_is_found_without_duplicates(self) -> None:
        self.assertGreaterEqual(len(self.listed), 10, "no `for suite in` list found")
        self.assertEqual(len(self.listed), len(set(self.listed)))

    def test_every_listed_suite_is_declared(self) -> None:
        # A renamed suite would leave a name here that selects no test.
        declared = {
            match.group(1)
            for source in self.sources.values()
            for line in source.splitlines()
            if (match := TOP_LEVEL_TYPE.match(line))
        }
        self.assertTrue(self.macos_listed, "no macOS suite list found")
        unknown = [
            name for name in self.listed + self.macos_listed if name not in declared
        ]
        self.assertEqual([], unknown, "no type with these names in bitchatTests")

    def test_every_ios_only_test_is_in_a_listed_suite(self) -> None:
        missing = [
            f"{path.relative_to(REPOSITORY_ROOT)}:{number} {suite}.{test}"
            for path, source in self.sources.items()
            for number, suite, test in ios_only_tests(source)
            if suite not in self.listed
        ]
        self.assertEqual(
            [], missing, "add these suites to the pull request list in swift-tests.yml"
        )

    def test_scanner_reports_only_ios_only_tests(self) -> None:
        source = textwrap.dedent(
            """\
            #if os(iOS)
            import UIKit
            #else
            import AppKit
            #endif

            struct MixedTests {
                #if os(iOS)
                @Test("iOS only")
                @MainActor
                func iosOnly() {}

                private func helper() {}
                #else
                @Test func macOnly() {}
                #endif

                @Test func everywhere() {}
            }

            #if os(iOS) || os(macOS)
            final class BothPlatformsTests: XCTestCase {
                func testBoth() {}
            }
            #endif

            #if canImport(UIKit)
            final class UIKitTests: XCTestCase {
                func testUIKit() {}
            }
            #endif
            """
        )
        self.assertEqual(
            [(11, "MixedTests", "iosOnly"), (29, "UIKitTests", "testUIKit")],
            ios_only_tests(source),
        )

    def test_condition_is_ios_only_unless_macos_can_compile_it(self) -> None:
        expected = {
            "os(iOS)": True,
            "canImport(UIKit)": True,
            "os(iOS) && DEBUG": True,
            "os(iOS) || os(tvOS)": True,
            "canImport(UIKit) && DEBUG || os(visionOS)": True,
            "os(iOS) || os(macOS)": False,
            "os(iOS) || DEBUG": False,
            "os(tvOS) || os(watchOS)": False,
            "os(macOS)": False,
        }
        self.assertEqual(expected, {text: is_ios_only(text) for text in expected})


if __name__ == "__main__":
    unittest.main()
