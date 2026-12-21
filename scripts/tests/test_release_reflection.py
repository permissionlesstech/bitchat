import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from check_release_reflection import check


def entry(target, level, ios="17.0", macos="14.0"):
    return {
        "target": target,
        "buildSettings": {
            "CONFIGURATION": "Release",
            "IPHONEOS_DEPLOYMENT_TARGET": ios,
            "MACOSX_DEPLOYMENT_TARGET": macos,
            "SWIFT_REFLECTION_METADATA_LEVEL": level,
        },
    }


class ReleaseReflectionTests(unittest.TestCase):
    def test_checks_only_the_requested_app(self):
        check("bitchat_iOS", [entry("extension", "none"), entry("bitchat_iOS", "all")])
        with self.assertRaisesRegex(ValueError, "requires"):
            check("bitchat_iOS", [entry("extension", "all"), entry("bitchat_iOS", "without-names")])

    def test_deployment_floors_are_independent(self):
        for target, floors in [
            ("bitchat_iOS", {"ios": "17.3.1", "macos": "14.4"}),
            ("bitchat_macOS", {"ios": "17.4", "macos": "14.3.1"}),
        ]:
            with self.subTest(target=target), self.assertRaisesRegex(ValueError, "requires"):
                check(target, [entry(target, "without-names", **floors)])
        check("bitchat_iOS", [entry("bitchat_iOS", "without-names", ios="17.4")])
        check("bitchat_macOS", [entry("bitchat_macOS", "without-names", macos="14.4")])

    def test_missing_release_settings_fail(self):
        debug = entry("bitchat_iOS", "all")
        debug["buildSettings"]["CONFIGURATION"] = "Debug"
        with self.assertRaisesRegex(ValueError, "Expected one Release"):
            check("bitchat_iOS", [debug])
