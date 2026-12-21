"""Check the app's resolved Release settings from xcodebuild -showBuildSettings -json."""

import json
import sys


# Older Swift runtimes force-unwrap field names during Combine reflection (#2798).
# Swift 5.10 first shipped with iOS 17.4 and macOS 14.4.
TARGETS = {
    "bitchat_iOS": ("IPHONEOS_DEPLOYMENT_TARGET", (17, 4)),
    "bitchat_macOS": ("MACOSX_DEPLOYMENT_TARGET", (14, 4)),
}


def check(target, entries):
    key, fixed = TARGETS[target]
    matches = [
        entry["buildSettings"] for entry in entries
        if entry["target"] == target and entry["buildSettings"]["CONFIGURATION"] == "Release"
    ]
    if len(matches) != 1:
        raise ValueError(f"Expected one Release configuration for {target}, found {len(matches)}")

    settings = matches[0]
    minimum = settings[key]
    version = tuple(map(int, minimum.split(".")))
    level = settings.get("SWIFT_REFLECTION_METADATA_LEVEL")
    if version < fixed and level != "all":
        raise ValueError(
            f"{target} Release with {key}={minimum} requires "
            f"SWIFT_REFLECTION_METADATA_LEVEL=all, got {level!r}"
        )


if __name__ == "__main__":
    try:
        check(sys.argv[1], json.load(sys.stdin))
    except (ValueError, KeyError) as error:
        sys.exit(f"Reflection metadata check failed: {error}")
