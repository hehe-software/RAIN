#!/usr/bin/env python3
"""Require the direct plist to match the shared plist plus only Sparkle keys."""

import base64
import binascii
import plistlib
from pathlib import Path
import sys


SPARKLE_KEYS = {
    "SUFeedURL": "https://www.hehe.software/rain/mac/appcast.xml",
    "SUEnableInstallerLauncherService": True,
    "SUEnableAutomaticChecks": True,
}


def main():
    root = Path(__file__).resolve().parents[1]
    with (root / "RainMac/Info.plist").open("rb") as source:
        shared = plistlib.load(source)
    with (root / "RainMac/Info-Direct.plist").open("rb") as source:
        direct = plistlib.load(source)
    if any(key.startswith("SU") for key in shared):
        sys.exit("Shared Info.plist must not contain Sparkle keys")
    public_key = direct.get("SUPublicEDKey")
    if not isinstance(public_key, str) or not public_key.strip():
        sys.exit("Info-Direct.plist must provide a nonempty SUPublicEDKey")
    if public_key != "RAIN_SPARKLE_PUBLIC_KEY_PENDING":
        try:
            decoded = base64.b64decode(public_key, validate=True)
        except (ValueError, binascii.Error):
            sys.exit("SUPublicEDKey must be valid base64 encoding exactly 32 bytes")
        if len(decoded) != 32:
            sys.exit("SUPublicEDKey must decode to exactly 32 bytes")
    expected = {**shared, **SPARKLE_KEYS, "SUPublicEDKey": public_key}
    # Compare canonical plist bytes so booleans and integer values stay distinct.
    if plistlib.dumps(direct) != plistlib.dumps(expected):
        sys.exit("Info-Direct.plist must equal Info.plist plus exactly the four Sparkle keys")
    print("Direct plist matches shared plist plus exactly the four Sparkle keys")


if __name__ == "__main__":
    main()
