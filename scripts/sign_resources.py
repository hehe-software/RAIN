#!/usr/bin/env python3
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.
"""Sign a validated Mac v2 library for /rain/adblock/v2/resources.signed.json.

Requires OpenSSL with Ed25519 pkeyutl -rawin support and the owner's existing
Ed25519 PEM private key. Never publish this library to the shared iOS v1 path.
The signature covers the exact payload bytes; version remains outside it.
"""

import argparse
import base64
import json
import subprocess
import tempfile
import time
from pathlib import Path

from build_resources import RESOURCES, validate_resources


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--resources", type=Path, default=RESOURCES)
    parser.add_argument("--key", type=Path, required=True, help="owner's Ed25519 PEM key (outside the repo)")
    parser.add_argument("--openssl", default="openssl")
    parser.add_argument("--version", type=int, default=int(time.time()), help="Unix seconds; must meet the client's version floor")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    payload = args.resources.read_bytes()
    library = json.loads(payload)
    if not isinstance(library, dict) or type(library.get("format")) is not int or library["format"] != 2:
        parser.error("only Mac v2 resource objects can be signed")
    validate_resources(library["resources"])
    # Keep temporary signing artifacts beside the requested output.
    with tempfile.TemporaryDirectory(prefix=".sign-resources-", dir=args.output.resolve().parent) as directory:
        source = Path(directory) / "payload.json"
        signature = Path(directory) / "signature.bin"
        source.write_bytes(payload)
        subprocess.run([
            args.openssl, "pkeyutl", "-sign", "-rawin", "-inkey", str(args.key),
            "-in", str(source), "-out", str(signature),
        ], check=True)
        signed = signature.read_bytes()
    if len(signed) != 64:
        parser.error("expected a 64-byte Ed25519 signature")
    document = {
        "version": args.version,
        "payload": base64.b64encode(payload).decode("ascii"),
        "signature": base64.b64encode(signed).decode("ascii"),
    }
    args.output.write_text(json.dumps(document, indent=2) + "\n", encoding="utf-8")
    print(f"wrote {args.output}; publish only to /rain/adblock/v2/resources.signed.json")


if __name__ == "__main__":
    main()
