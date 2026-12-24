#!/usr/bin/env python3
"""Download EasyList and EasyPrivacy and convert them with rain-adblock-cli.

Official list text is cached under the output root. A cached file is reused
only when its bytes match the SHA256 recorded at download time. --refresh
always downloads a new generation. The published Resources tree is replaced
only after both lists convert.
"""

from __future__ import annotations

import argparse
import ctypes
import ctypes.util
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_CLI = ROOT / "native/adblock-ffi/target/debug/rain-adblock-cli"
DEFAULT_OUT = ROOT / "build/filter-assets"
TIMEOUT_S = 45
CONVERT_TIMEOUT_S = 120
MAX_BYTES = 10 * 1024 * 1024
# macOS renamex_np flag. SDK sys/stdio.h: #define RENAME_SWAP 0x00000002
RENAME_SWAP = 0x00000002
# Pinned native/adblock-ffi source this binary was built from, and the
# adblock crate version in that tree's Cargo.lock.
CONVERTER_REVISION = "ac0f7516abb5fef2cc6bd8464795c3f257c82777"
ADBLOCK_CRATE = "0.13.3"
LICENSE_ATTRIBUTION = "https://easylist.to/"
LICENSE_TERMS = "https://easylist.to/pages/licence.html"

LISTS = (
    {
        "id": "easylist",
        "title": "EasyList",
        "url": "https://easylist.to/easylist/easylist.txt",
    },
    {
        "id": "easyprivacy",
        "title": "EasyPrivacy",
        "url": "https://easylist.to/easylist/easyprivacy.txt",
    },
)


class FilterAssetError(Exception):
    pass


class _HttpsRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if urllib.parse.urlparse(newurl).scheme != "https":
            raise FilterAssetError(f"refusing non-HTTPS redirect to {newurl}")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def _utc_now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def validate_list_text(text: str) -> None:
    if not text.strip():
        raise FilterAssetError("empty filter list")
    head = text[:4096].lstrip("\ufeff")
    lowered = head.lower()
    if "<html" in lowered or "<!doctype" in lowered or head.lstrip().startswith("<"):
        raise FilterAssetError("payload looks like HTML, not a filter list")
    first = next((line.strip() for line in text.lstrip("\ufeff").splitlines() if line.strip()), "")
    if not first.startswith("[Adblock Plus"):
        raise FilterAssetError("missing [Adblock Plus list header")
    for line in text.splitlines():
        stripped = line.strip()
        if stripped and not stripped.startswith("!") and not stripped.startswith("["):
            return
    raise FilterAssetError("filter list has no nontrivial rules")


def validate_converted(data: object) -> tuple[int, int]:
    if not isinstance(data, list) or not data:
        raise FilterAssetError("converted JSON is empty")
    blocks = 0
    for item in data:
        if not isinstance(item, dict):
            raise FilterAssetError("converted JSON entry is not an object")
        action = item.get("action")
        if isinstance(action, dict) and action.get("type") == "block":
            blocks += 1
    if blocks < 1:
        raise FilterAssetError("converted JSON has no block actions")
    return len(data), blocks


def _read_capped(response) -> bytes:
    length = response.headers.get("Content-Length")
    if length:
        try:
            declared = int(length)
        except ValueError:
            declared = None
        if declared is not None and declared > MAX_BYTES:
            raise FilterAssetError(f"response is larger than {MAX_BYTES} bytes")
    content_type = (response.headers.get("Content-Type") or "").lower()
    if "html" in content_type:
        raise FilterAssetError(f"refusing HTML content type {content_type}")
    chunks = []
    total = 0
    while True:
        block = response.read(64 * 1024)
        if not block:
            break
        total += len(block)
        if total > MAX_BYTES:
            raise FilterAssetError(f"response exceeded {MAX_BYTES} bytes")
        chunks.append(block)
    return b"".join(chunks)


def download(url: str) -> bytes:
    parsed = urllib.parse.urlparse(url)
    if parsed.scheme != "https":
        raise FilterAssetError(f"source URL is not HTTPS: {url}")
    opener = urllib.request.build_opener(_HttpsRedirect)
    request = urllib.request.Request(url, headers={"User-Agent": "rain-mac-filter-prepare"})
    try:
        with opener.open(request, timeout=TIMEOUT_S) as response:
            final = response.geturl()
            if urllib.parse.urlparse(final).scheme != "https":
                raise FilterAssetError(f"final URL is not HTTPS: {final}")
            return _read_capped(response)
    except urllib.error.URLError as exc:
        raise FilterAssetError(f"download failed for {url}: {exc}") from exc


def cache_paths(cache_dir: Path, list_id: str) -> tuple[Path, Path]:
    return cache_dir / f"{list_id}.txt", cache_dir / f"{list_id}.meta.json"


def load_cached(cache_dir: Path, spec: dict) -> tuple[bytes, str, str] | None:
    raw_path, meta_path = cache_paths(cache_dir, spec["id"])
    if not raw_path.is_file() or not meta_path.is_file():
        return None
    try:
        meta = json.loads(meta_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return None
    if meta.get("url") != spec["url"] or not isinstance(meta.get("sha256"), str):
        return None
    data = raw_path.read_bytes()
    digest = sha256_bytes(data)
    if digest != meta["sha256"]:
        raise FilterAssetError(
            f"cached {spec['id']} sha256 {digest} does not match recorded {meta['sha256']}"
        )
    fetched_at = meta.get("fetchedAt")
    if not isinstance(fetched_at, str) or not fetched_at:
        return None
    return data, digest, fetched_at


def store_cache(cache_dir: Path, spec: dict, data: bytes, digest: str, fetched_at: str) -> None:
    cache_dir.mkdir(parents=True, exist_ok=True)
    raw_path, meta_path = cache_paths(cache_dir, spec["id"])
    tmp_raw = raw_path.with_suffix(".txt.partial")
    tmp_meta = meta_path.with_suffix(".json.partial")
    tmp_raw.write_bytes(data)
    tmp_meta.write_text(
        json.dumps(
            {"url": spec["url"], "sha256": digest, "fetchedAt": fetched_at},
            indent=2,
        )
        + "\n",
        encoding="utf-8",
    )
    os.replace(tmp_raw, raw_path)
    os.replace(tmp_meta, meta_path)


def obtain(cache_dir: Path, spec: dict, refresh: bool) -> tuple[bytes, str, str, str]:
    if not refresh:
        cached = load_cached(cache_dir, spec)
        if cached is not None:
            data, digest, fetched_at = cached
            text = data.decode("utf-8")
            validate_list_text(text)
            return data, digest, fetched_at, "cache"
    fetched_at = _utc_now()
    data = download(spec["url"])
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise FilterAssetError(f"{spec['id']} is not UTF-8") from exc
    validate_list_text(text)
    digest = sha256_bytes(data)
    store_cache(cache_dir, spec, data, digest, fetched_at)
    return data, digest, fetched_at, "network"


def convert_list(
    cli: Path, source: Path, dest: Path, timeout: int = CONVERT_TIMEOUT_S
) -> tuple[int, int, str]:
    dest.parent.mkdir(parents=True, exist_ok=True)
    try:
        proc = subprocess.run(
            [str(cli), "convert", str(source), str(dest)],
            check=False,
            capture_output=True,
            text=True,
            timeout=timeout,
        )
    except subprocess.TimeoutExpired as exc:
        raise FilterAssetError(
            f"convert timed out after {timeout}s for {source.name}"
        ) from exc
    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout or "").strip()
        raise FilterAssetError(f"convert failed for {source.name}: {detail}")
    try:
        raw = dest.read_bytes()
        parsed = json.loads(raw)
    except (OSError, json.JSONDecodeError) as exc:
        raise FilterAssetError(f"convert output for {source.name} is not JSON") from exc
    rules, blocks = validate_converted(parsed)
    return rules, blocks, sha256_bytes(raw)


def _renamex_swap(src: Path, dst: Path) -> None:
    """Swap two existing directories in one syscall. Neither name is unlinked."""
    libc_name = ctypes.util.find_library("c")
    if not libc_name:
        raise FilterAssetError("libc not found for renamex_np")
    libc = ctypes.CDLL(libc_name, use_errno=True)
    renamex_np = libc.renamex_np
    renamex_np.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    renamex_np.restype = ctypes.c_int
    if renamex_np(os.fsencode(src), os.fsencode(dst), RENAME_SWAP) != 0:
        err = ctypes.get_errno()
        raise FilterAssetError(f"atomic publish failed: {os.strerror(err)}")


def publish(stage: Path, resources: Path) -> None:
    resources.parent.mkdir(parents=True, exist_ok=True)
    if not resources.exists():
        os.rename(stage, resources)
        return
    if sys.platform == "darwin":
        _renamex_swap(stage, resources)
        shutil.rmtree(stage)
        return
    # Non-atomic fallback. A crash after the first rename leaves no live
    # generation until the second rename. Rollback runs only if this process
    # is still alive. See docs/filter-assets.md.
    backup = resources.parent / f".resources-prev-{os.getpid()}"
    if backup.exists():
        shutil.rmtree(backup)
    os.rename(resources, backup)
    try:
        os.rename(stage, resources)
    except OSError:
        os.rename(backup, resources)
        raise
    shutil.rmtree(backup)


def prepare(cli: Path, output_root: Path, refresh: bool) -> dict:
    if not cli.is_file():
        raise FilterAssetError(f"converter not found: {cli}")
    cache_dir = output_root / "cache"
    resources_stage = Path(tempfile.mkdtemp(prefix=".resources-", dir=output_root))
    try:
        entries = []
        for spec in LISTS:
            data, digest, fetched_at, source_kind = obtain(cache_dir, spec, refresh)
            raw_name = f"{spec['id']}.txt"
            json_name = f"{spec['id']}.json"
            raw_path = resources_stage / "filter-sources" / raw_name
            json_path = resources_stage / "first-run" / json_name
            raw_path.parent.mkdir(parents=True, exist_ok=True)
            raw_path.write_bytes(data)
            rules, blocks, converted_sha = convert_list(cli, raw_path, json_path)
            entries.append(
                {
                    "id": spec["id"],
                    "title": spec["title"],
                    "url": spec["url"],
                    "sha256": digest,
                    "convertedSha256": converted_sha,
                    "fetchedAt": fetched_at,
                    "source": source_kind,
                    "convertedRules": rules,
                    "blockActions": blocks,
                }
            )
            print(
                f"{spec['id']}: {source_kind} sha256={digest} rules={rules} blocks={blocks}",
                file=sys.stderr,
            )
        # The runtime catalog also describes lists we must never distribute.
        # Only LISTS above are downloaded/converted by this asset preparation tool.
        catalog_path = ROOT / "RainMac/Browser/BundleLayout/Browser/Resources/filter-lists.json"
        catalog = json.loads(catalog_path.read_text(encoding="utf-8"))
        manifest = {
            "generatedAt": _utc_now(),
            "converter": {
                "revision": CONVERTER_REVISION,
                "adblock": ADBLOCK_CRATE,
            },
            "license": {
                "attribution": LICENSE_ATTRIBUTION,
                "terms": LICENSE_TERMS,
            },
            "lists": [
                {
                    "id": item["id"],
                    "url": item["url"],
                    "sha256": item["sha256"],
                    "convertedSha256": item["convertedSha256"],
                    "fetchedAt": item["fetchedAt"],
                    "convertedRules": item["convertedRules"],
                    "blockActions": item["blockActions"],
                }
                for item in entries
            ],
        }
        (resources_stage / "filter-lists.json").write_text(
            json.dumps(catalog, indent=2) + "\n", encoding="utf-8"
        )
        (resources_stage / "manifest.json").write_text(
            json.dumps(manifest, indent=2) + "\n", encoding="utf-8"
        )
        publish(resources_stage, output_root / "Browser" / "Resources")
        resources_stage = None
        return manifest
    finally:
        if resources_stage is not None and resources_stage.exists():
            shutil.rmtree(resources_stage)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cli", type=Path, default=DEFAULT_CLI, help="rain-adblock-cli binary")
    parser.add_argument("--output", type=Path, default=DEFAULT_OUT, help="output root")
    parser.add_argument("--refresh", action="store_true", help="download a new generation")
    parser.add_argument("--self-test", action="store_true", help="run built-in failure tests")
    return parser


class PrepareTests(unittest.TestCase):
    def test_rejects_html_and_empty(self):
        with self.assertRaises(FilterAssetError):
            validate_list_text("<!DOCTYPE html><html><body>error</body></html>")
        with self.assertRaises(FilterAssetError):
            validate_list_text("")
        with self.assertRaises(FilterAssetError):
            validate_list_text("[Adblock Plus 2.0]\n! only comments\n")

    def test_rejects_empty_and_blockless_json(self):
        with self.assertRaises(FilterAssetError):
            validate_converted([])
        with self.assertRaises(FilterAssetError):
            validate_converted([{"action": {"type": "css-display-none", "selector": ".ad"}}])
        rules, blocks = validate_converted([{"action": {"type": "block"}, "trigger": {}}])
        self.assertEqual((rules, blocks), (1, 1))

    def test_cache_reuse_requires_matching_hash(self):
        spec = LISTS[0]
        with tempfile.TemporaryDirectory() as tmp:
            cache = Path(tmp)
            payload = b"[Adblock Plus 2.0]\n||example.com^$third-party\n"
            digest = sha256_bytes(payload)
            store_cache(cache, spec, payload, digest, "2026-09-27T00:00:00Z")
            data, got, fetched, _kind = obtain(cache, spec, refresh=False)
            self.assertEqual(data, payload)
            self.assertEqual(got, digest)
            self.assertEqual(fetched, "2026-09-27T00:00:00Z")
            raw, meta = cache_paths(cache, spec["id"])
            raw.write_bytes(payload + b"\n")
            with self.assertRaises(FilterAssetError):
                load_cached(cache, spec)

    def test_http_redirect_rejected(self):
        handler = _HttpsRedirect()
        with self.assertRaises(FilterAssetError):
            handler.redirect_request(None, None, 302, "Found", {}, "http://example.test/list.txt")

    def test_convert_timeout(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cli = root / "sleep-cli"
            cli.write_text("#!/bin/sh\nsleep 30\n", encoding="utf-8")
            cli.chmod(0o755)
            source = root / "list.txt"
            source.write_text("[Adblock Plus 2.0]\n||example.com^\n", encoding="utf-8")
            with self.assertRaises(FilterAssetError) as caught:
                convert_list(cli, source, root / "out.json", timeout=1)
            self.assertIn("timed out after 1s", str(caught.exception))

    def test_existing_generation_survives_publish_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            resources = root / "Browser" / "Resources"
            resources.mkdir(parents=True)
            (resources / "marker.txt").write_text("previous", encoding="utf-8")
            stage = root / "stage"
            stage.mkdir()
            (stage / "marker.txt").write_text("next", encoding="utf-8")
            module = sys.modules[__name__]
            original = module._renamex_swap

            def fail_swap(src: Path, dst: Path) -> None:
                raise FilterAssetError("injected publish failure")

            module._renamex_swap = fail_swap
            try:
                with self.assertRaises(FilterAssetError):
                    publish(stage, resources)
            finally:
                module._renamex_swap = original
            self.assertEqual((resources / "marker.txt").read_text(encoding="utf-8"), "previous")
            self.assertEqual((stage / "marker.txt").read_text(encoding="utf-8"), "next")

    def test_failed_convert_does_not_publish(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out = root / "out"
            out.mkdir()
            cli = root / "fake-cli"
            cli.write_text("#!/bin/sh\nexit 1\n", encoding="utf-8")
            cli.chmod(0o755)
            payload = "[Adblock Plus 2.0]\n||example.com^$third-party\n".encode()
            store_cache(out / "cache", LISTS[0], payload, sha256_bytes(payload), "2026-09-27T00:00:00Z")
            store_cache(out / "cache", LISTS[1], payload, sha256_bytes(payload), "2026-09-27T00:00:00Z")
            with self.assertRaises(FilterAssetError):
                prepare(cli, out, refresh=False)
            self.assertFalse((out / "Browser" / "Resources").exists())


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    if args.self_test:
        suite = unittest.defaultTestLoader.loadTestsFromTestCase(PrepareTests)
        result = unittest.TextTestRunner(verbosity=2).run(suite)
        return 0 if result.wasSuccessful() else 1
    try:
        args.output.mkdir(parents=True, exist_ok=True)
        prepare(args.cli, args.output, args.refresh)
    except FilterAssetError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
