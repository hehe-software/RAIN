#!/usr/bin/env python3
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.
"""Build offline About-panel credits from THIRD_PARTY_NOTICES.md and licenses/.

Only the credits:start/end region is presented in the app. It uses a small,
deliberately strict Markdown subset: paragraphs, level 2/3 headings, flat lists,
inline code and links. Repository-only audit evidence stays outside the region.
No package checkouts, network, third-party Python modules or timestamps needed.
"""

from __future__ import annotations

import argparse
import hashlib
import html
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
NOTICES = ROOT / "THIRD_PARTY_NOTICES.md"
LICENSES = ROOT / "licenses"
OUTPUT = ROOT / "RainMac/Resources/Credits.html"
START = "<!-- credits:start -->"
END = "<!-- credits:end -->"
INLINE = re.compile(r"\[([^\]\n]+)\]\(([^)\s]+)\)|`([^`\n]+)`|https?://[^\s<>]+")
REQUIRED_FIELDS = {"Version", "License", "Copyright", "Source", "Full license texts"}


def license_id(name: str) -> str:
    return "license-" + name.removesuffix(".txt").lower()


def inline(text: str, texts: dict[str, str], used: set[str]) -> str:
    """Escape all source HTML; allow only local license anchors and web links."""
    result = []
    offset = 0
    for match in INLINE.finditer(text):
        result.append(html.escape(text[offset:match.start()]))
        label, url, code = match.groups()
        if code is not None:
            result.append(f"<code>{html.escape(code)}</code>")
        else:
            if url is None:
                url = match.group().rstrip(".,;")
                label = url
                suffix = match.group()[len(url):]
            else:
                suffix = ""
            if url.startswith("licenses/"):
                name = url.removeprefix("licenses/")
                if name not in texts:
                    raise ValueError(f"Missing license text: {url}")
                used.add(name)
                url = "#" + license_id(name)
            elif not url.startswith(("https://", "http://")):
                raise ValueError(f"Unsupported credits link: {url}")
            result.append(f'<a href="{html.escape(url, quote=True)}">'
                          f"{html.escape(label)}</a>{html.escape(suffix)}")
        offset = match.end()
    result.append(html.escape(text[offset:]))
    return "".join(result)


def render(source: str, texts: dict[str, str]) -> tuple[str, int]:
    if source.count(START) != 1 or source.count(END) != 1:
        raise ValueError("Expected one credits:start and one credits:end marker")
    start, end = source.index(START), source.index(END)
    if end <= start:
        raise ValueError("Credits markers are out of order")
    content = source[start + len(START):end].strip()
    output = []
    used: set[str] = set()
    components: set[str] = set()
    fields: set[str] | None = None
    in_list = False

    def finish_component() -> None:
        if fields is not None and REQUIRED_FIELDS - fields:
            missing = ", ".join(sorted(REQUIRED_FIELDS - fields))
            raise ValueError(f"Component is missing fields: {missing}")

    for block in re.split(r"\n\s*\n", content):
        if in_list:
            output.append("</ul>")
            in_list = False
        if block.startswith(("## ", "### ")):
            finish_component()
            fields = None
            if "\n" in block:
                raise ValueError("Headings must be followed by a blank line")
            if block.startswith("### "):
                name = block[4:]
                if name in components:
                    raise ValueError(f"Duplicate component: {name}")
                components.add(name)
                fields = set()
                output.append('<h3 class="component-title">'
                              + inline(name, texts, used) + "</h3>")
            else:
                output.append("<h2>" + inline(block[3:], texts, used) + "</h2>")
        elif block.startswith("- "):
            output.append("<ul>")
            in_list = True
            for line in block.splitlines():
                if not line.startswith("- "):
                    raise ValueError("Only flat, one-line list items are supported")
                text = line[2:]
                field = text.partition(":")[0]
                if fields is None or field not in REQUIRED_FIELDS | {"Notice"}:
                    raise ValueError(f"Unexpected component field: {field}")
                if field in fields or not text.partition(":")[2].strip():
                    raise ValueError(f"Empty or duplicate component field: {field}")
                fields.add(field)
                output.append("<li>" + inline(text, texts, used) + "</li>")
        else:
            if re.search(r"(?m)^(#|\||```|<|- )", block):
                raise ValueError(f"Unsupported credits Markdown: {block[:60]}")
            output.append("<p>" + inline(" ".join(block.splitlines()), texts, used) + "</p>")
    if in_list:
        output.append("</ul>")
    finish_component()
    if not components:
        raise ValueError("No components found")
    if unused := texts.keys() - used:
        raise ValueError("Unreferenced license texts: " + ", ".join(sorted(unused)))
    output.append("<h2>Full license texts</h2>")
    for name, text in texts.items():
        output.append(f'<h3 id="{license_id(name)}">{html.escape(name)}</h3>')
        output.append("<pre>" + html.escape(text) + "</pre>")
    return "\n".join(output), len(components)


def build() -> tuple[bytes, int, int]:
    inputs = [NOTICES, *sorted(LICENSES.glob("*.txt"))]
    if len(inputs) == 1:
        raise ValueError("No license texts found")
    digest = hashlib.sha256()
    contents = {}
    for path in inputs:
        data = path.read_bytes()
        if not data.strip():
            raise ValueError(f"Empty input: {path.relative_to(ROOT)}")
        digest.update(path.relative_to(ROOT).as_posix().encode() + b"\0")
        digest.update(len(data).to_bytes(8, "big"))
        digest.update(data)
        contents[path] = data.decode("utf-8")
    texts = {path.name: contents[path] for path in inputs[1:]}
    body, count = render(contents[NOTICES], texts)
    page = f'''<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="light dark">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
<title>Rain — Third-party notices</title>
<style>
:root {{ color-scheme: light dark; }}
body {{ font: 13px -apple-system, BlinkMacSystemFont, system-ui, sans-serif;
        line-height: 1.5; margin: 20px; overflow-wrap: anywhere; }}
h2 {{ font-size: 17px; margin-top: 28px; }}
h3 {{ font-size: 14px; margin-top: 22px; }}
ul {{ padding-left: 20px; }}
li {{ margin: 4px 0; }}
pre {{ white-space: pre-wrap; overflow-wrap: anywhere;
       font: 11px ui-monospace, Menlo, monospace; line-height: 1.5; }}
a {{ color: LinkText; }}
@media (prefers-color-scheme: dark) {{ a {{ color: #8ec7ff; }} }}
</style>
</head>
<body>
<!-- Generated by scripts/build_credits.py; do not edit. Inputs SHA-256: {digest.hexdigest()} -->
{body}
</body>
</html>
'''
    return page.encode("utf-8"), count, len(texts)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="Fail if Credits.html is missing or stale")
    args = parser.parse_args()
    try:
        data, count, licenses = build()
        if args.check:
            if not OUTPUT.is_file() or OUTPUT.read_bytes() != data:
                print("Credits.html is missing or stale; run python3 scripts/build_credits.py", file=sys.stderr)
                return 1
            print(f"Credits.html is current ({count} components, {licenses} license texts)")
        else:
            OUTPUT.parent.mkdir(parents=True, exist_ok=True)
            OUTPUT.write_bytes(data)
            print(f"Wrote {OUTPUT.relative_to(ROOT)} ({count} components, {licenses} license texts)")
    except (OSError, UnicodeError, ValueError) as error:
        print(f"Credits generation failed: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
