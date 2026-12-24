#!/usr/bin/env python3
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.
"""Merge Brave adblock-resources with Rain-authored scriptlet templates.

Reads the current resources.json and the bundled scriptlet templates, then
writes the Mac v2 payload: {"format": 2, "resources": [Resource, ...]}.

    python3 scripts/build_resources.py

A loose Resources mirror is written only when that directory already exists.
The Mac tree has no loose mirror, so the generator updates the bundle copy.

Scriptlet header (first lines):
  // name: set-constant
  // aliases: set, other
Numbered placeholders mark a template. Content is stored base64.
A shared `_prelude` of helpers is prepended inside each template IIFE so
the built resource is self-contained. The engine wraps each injection in
try{}catch{}.
"""

from __future__ import annotations

import argparse
import base64
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BUNDLE = ROOT / "RainMac" / "Browser" / "BundleLayout" / "Browser" / "Resources"
RESOURCES = BUNDLE / "resources.json"
# Parent is absent on Mac, so main() does not write a second copy.
MIRROR = ROOT / "RainMac" / "Browser" / "Resources" / "resources.json"
SCRIPTLETS = BUNDLE / "scriptlets"

NAME_RE = re.compile(r"^//\s*name:\s*(\S+)\s*$")
ALIAS_RE = re.compile(r"^//\s*aliases:\s*(.*)$")
PLACEHOLDER_RE = re.compile(r"\{\{[0-9]+\}\}")
# Tokenize literal/comment contexts before checking placeholders. Slash-delimited
# tokens are treated conservatively as regexes (division may also be rejected).
# Only a complete double-quoted placeholder token is allowed, never a comment,
# regex, template literal, single-quoted string, or part of a larger string.
JS_LITERAL_RE = re.compile(
    r'//[^\r\n\u2028\u2029]*|/\*[\s\S]*?\*/'
    r'|"(?:\\[\s\S]|[^"\\])*"'
    r"|'(?:\\[\s\S]|[^'\\])*'"
    r'|`(?:\\[\s\S]|[^`\\])*`'
    r'|/(?:\\[^\r\n]|\[(?:\\[^\r\n]|[^\]\\\r\n])*\]|[^/\\[\r\n])+/[a-z]*'
    r'|\{\{[0-9]+\}\}'
)
IIFE_TRY_RE = re.compile(r"(\(function\s*\(\)\s*\{\s*try\s*\{)")

# Helpers used by Rain templates. Must not contain {{n}} placeholders.
PRELUDE = r"""
    function rainUnreplaced(s) {
      return typeof s === 'string' && s.indexOf('{{') === 0;
    }
    function rainParseConstant(raw) {
      var val;
      var ok = true;
      if (raw == null) return { ok: true, value: '' };
      raw = String(raw);
      if (raw === 'undefined') val = undefined;
      else if (raw === 'false') val = false;
      else if (raw === 'true') val = true;
      else if (raw === 'null') val = null;
      else if (raw === '' || raw === 'emptyStr' || raw === "''" || raw === '""') val = '';
      else if (raw === '[]' || raw === 'emptyArr') val = [];
      else if (raw === '{}' || raw === 'emptyObj') val = {};
      else if (raw === 'noopFunc') val = function() {};
      else if (raw === 'trueFunc') val = function() { return true; };
      else if (raw === 'falseFunc') val = function() { return false; };
      else if (raw === 'throwFunc') val = function() { throw new Error(); };
      else if (raw === 'noopCallbackFunc') val = function(cb) {
        if (typeof cb === 'function') {
          try { cb(); } catch (e) {}
        }
      };
      else if (/^-?[0-9]+$/.test(raw)) {
        var n = parseInt(raw, 10);
        if (n < -32767 || n > 32767) ok = false;
        else val = n;
      } else if (
        (raw.charAt(0) === "'" && raw.charAt(raw.length - 1) === "'") ||
        (raw.charAt(0) === '"' && raw.charAt(raw.length - 1) === '"')
      ) {
        val = raw.slice(1, -1);
      } else {
        val = raw;
      }
      return { ok: ok, value: val };
    }
    function rainOwn(o, k) {
      return o != null && Object.prototype.hasOwnProperty.call(o, k);
    }
    function rainExtraArgs(list) {
      var o = {};
      var i = 0;
      while (i < list.length) {
        var k = list[i];
        if (rainUnreplaced(k)) break;
        var v = i + 1 < list.length ? list[i + 1] : '';
        if (rainUnreplaced(v)) v = '';
        o[k] = v;
        i += 2;
      }
      return o;
    }
    function rainPropsString(list) {
      if (!list || !list.length || rainUnreplaced(list[0])) return '';
      if (list[0] === 'propsToMatch' || list[0] === 'stackToMatch') {
        var extra = rainExtraArgs(list);
        return extra.propsToMatch || '';
      }
      return list[0];
    }
    function rainValueTest(value) {
      if (!value || value === '*') return function() { return true; };
      if (value.charAt(0) === '/') {
        var k = value.lastIndexOf('/');
        if (k > 0) {
          var flags = value.slice(k + 1);
          if (/^[gimsuy]*$/.test(flags)) {
            try {
              var re = new RegExp(value.slice(1, k), flags);
              return function(s) { return re.test(String(s)); };
            } catch (e) {}
          }
        }
      }
      return function(s) { return String(s).indexOf(value) !== -1; };
    }
    function rainMatchProps(props, ctx) {
      if (!props || rainUnreplaced(props)) return true;
      var parts = String(props).split(/\s+/).filter(Boolean);
      if (!parts.length) return true;
      for (var i = 0; i < parts.length; i++) {
        var p = parts[i];
        var name = 'url';
        var value = p;
        var c = p.indexOf(':');
        if (c > 0) {
          name = p.slice(0, c);
          value = p.slice(c + 1);
        }
        var v = ctx[name];
        if (v == null) return false;
        if (!rainValueTest(value)(v)) return false;
      }
      return true;
    }
    function rainRequestURL(input) {
      if (input == null) return '';
      if (typeof input === 'string') return input;
      try {
        if (typeof URL !== 'undefined' && input instanceof URL) return input.href;
      } catch (e) {}
      try {
        if (typeof Request !== 'undefined' && input instanceof Request) return input.url;
      } catch (e) {}
      if (typeof input.url === 'string') return input.url;
      if (typeof input.href === 'string') return input.href;
      return String(input);
    }
    function rainCopyOpts(src, dst) {
      if (!src || typeof src !== 'object') return;
      var keys = ['method', 'mode', 'credentials', 'cache', 'redirect', 'referrer', 'integrity', 'keepalive'];
      for (var i = 0; i < keys.length; i++) {
        var k = keys[i];
        if (src[k] != null) dst[k] = src[k];
      }
      if (typeof src.async === 'boolean') dst.async = src.async;
    }
    function rainFetchCtx(input, init) {
      var ctx = { url: rainRequestURL(input) };
      if (input && typeof input === 'object') rainCopyOpts(input, ctx);
      if (init && typeof init === 'object') rainCopyOpts(init, ctx);
      return ctx;
    }
    function rainIncludesOk(includes, text) {
      if (!includes || rainUnreplaced(includes)) return true;
      return rainValueTest(includes)(text);
    }
    function rainReplace(pattern, repl, text) {
      if (repl == null || rainUnreplaced(repl)) repl = '';
      if (pattern === '*') return repl;
      if (pattern.charAt(0) === '/') {
        var k = pattern.lastIndexOf('/');
        if (k > 0) {
          var flags = pattern.slice(k + 1);
          if (/^[gimsuy]*$/.test(flags)) {
            try {
              return String(text).replace(new RegExp(pattern.slice(1, k), flags), repl);
            } catch (e) {}
          }
        }
      }
      return String(text).split(pattern).join(repl);
    }
    // A page that requires Trusted Types refuses a plain string as script text
    // (a video site's watch page, 2026-12-13), so the node rewrites did nothing there.
    var rainTextPolicy;
    function rainSetNodeText(node, text) {
      if (node.nodeType === 3) { node.nodeValue = text; return; }
      try { node.textContent = text; return; } catch (e) {}
      if (rainTextPolicy === undefined) {
        rainTextPolicy = null;
        try {
          rainTextPolicy = window.trustedTypes.createPolicy(
            'p' + Math.random().toString(36).slice(2),
            { createScript: function(s) { return s; } }
          );
        } catch (e2) {}
      }
      if (rainTextPolicy) node.textContent = rainTextPolicy.createScript(text);
    }
    // Returns the function to install in place of the original so a page cannot tell it
    // was replaced. rainNative is defined by the app around the scriptlets (see
    // nativeHelper.js); without it the replacement is installed as written.
    function rainWrap(impl, original, keep) {
      try {
        if (typeof rainNative === 'function') return rainNative(impl, original, keep);
      } catch (e) {}
      return impl;
    }
    function rainProxy(original, handler) {
      return rainWrap(new Proxy(original, handler), original, 'proxy');
    }
    function rainTokens(path) {
      return String(path).split('.');
    }
    function rainWalkExists(cur, tokens, i) {
      if (i >= tokens.length) return cur !== undefined;
      if (cur == null) return false;
      var t = tokens[i];
      if (t === '[]' || t === '[-]') {
        if (!Array.isArray(cur)) return false;
        for (var j = 0; j < cur.length; j++) {
          if (rainWalkExists(cur[j], tokens, i + 1)) return true;
        }
        return false;
      }
      if (t === '*' || t === '{-}') {
        if (typeof cur !== 'object') return false;
        var keys = Object.keys(cur);
        for (var j = 0; j < keys.length; j++) {
          if (rainWalkExists(cur[keys[j]], tokens, i + 1)) return true;
        }
        return false;
      }
      if (!rainOwn(cur, t)) return false;
      return rainWalkExists(cur[t], tokens, i + 1);
    }
    function rainPathExists(obj, path) {
      return rainWalkExists(obj, rainTokens(path), 0);
    }
    function rainWalkPrune(cur, tokens, i) {
      if (cur == null || typeof cur !== 'object' || i >= tokens.length) return false;
      var t = tokens[i];
      var last = i === tokens.length - 1;
      if (t === '[-]') {
        if (!Array.isArray(cur)) return false;
        var found = false;
        var rest = tokens.slice(i + 1);
        for (var j = cur.length - 1; j >= 0; j--) {
          if (rest.length === 0 || rainWalkExists(cur[j], rest, 0)) {
            cur.splice(j, 1);
            found = true;
          }
        }
        return found;
      }
      if (t === '{-}') {
        if (Array.isArray(cur)) return false;
        var foundObj = false;
        var restObj = tokens.slice(i + 1);
        var objKeys = Object.keys(cur);
        for (var n = 0; n < objKeys.length; n++) {
          var ok = objKeys[n];
          if (restObj.length === 0 || rainWalkExists(cur[ok], restObj, 0)) {
            delete cur[ok];
            foundObj = true;
          }
        }
        return foundObj;
      }
      if (t === '[]') {
        if (!Array.isArray(cur)) return false;
        if (last) {
          if (cur.length) { cur.length = 0; return true; }
          return false;
        }
        var foundArr = false;
        for (var a = 0; a < cur.length; a++) {
          if (rainWalkPrune(cur[a], tokens, i + 1)) foundArr = true;
        }
        return foundArr;
      }
      if (t === '*') {
        var starKeys = Object.keys(cur);
        var foundStar = false;
        if (last) {
          for (var s = 0; s < starKeys.length; s++) {
            delete cur[starKeys[s]];
            foundStar = true;
          }
          return foundStar;
        }
        for (var s2 = 0; s2 < starKeys.length; s2++) {
          if (rainWalkPrune(cur[starKeys[s2]], tokens, i + 1)) foundStar = true;
        }
        return foundStar;
      }
      if (last) {
        if (!rainOwn(cur, t)) return false;
        delete cur[t];
        return true;
      }
      if (!rainOwn(cur, t)) return false;
      return rainWalkPrune(cur[t], tokens, i + 1);
    }
    function rainPrunePath(cur, path) {
      return rainWalkPrune(cur, rainTokens(path), 0);
    }
    function rainPrune(obj, pruneRaw, needleRaw) {
      if (obj == null || typeof obj !== 'object') return obj;
      var paths = String(pruneRaw || '').split(/\s+/).filter(Boolean);
      if (paths.length && (paths[0] === 'important' || paths[0] === 'legacyImportant')) {
        paths.shift();
      }
      var needles = [];
      if (needleRaw && !rainUnreplaced(needleRaw)) {
        needles = String(needleRaw).split(/\s+/).filter(Boolean);
      }
      for (var i = 0; i < needles.length; i++) {
        if (!rainPathExists(obj, needles[i])) return obj;
      }
      for (var j = 0; j < paths.length; j++) rainPrunePath(obj, paths[j]);
      return obj;
    }
"""


def with_js(name: str) -> str:
    return name if name.endswith(".js") else f"{name}.js"


def validate_placeholders(source: str, name: str) -> None:
    """adblock 0.13.3 escapes JSON string content, including double quotes only."""
    if PLACEHOLDER_RE.search(source) and chr(96) in source:
        raise ValueError(f"{name}: placeholder source must contain no backtick characters")
    for token in JS_LITERAL_RE.finditer(source):
        if not PLACEHOLDER_RE.search(token.group()):
            continue
        if re.fullmatch(r'"\{\{[0-9]+\}\}"', token.group()):
            continue
        line = source.count("\n", 0, token.start()) + 1
        raise ValueError(f"{name}:{line}: placeholder must be a complete double-quoted JS string literal")


INCLUDES = SCRIPTLETS / "includes"
USES_RE = re.compile(r"^//\s*uses:\s*(.*)$")


def inject_prelude(text: str, uses: list[str]) -> str:
    """Prepends the shared helpers, then each `// uses:` include, inside the IIFE."""
    extra = "".join((INCLUDES / f"{name}.js").read_text(encoding="utf-8") for name in uses)
    new, n = IIFE_TRY_RE.subn(lambda m: m.group(1) + PRELUDE + "\n" + extra, text, count=1)
    return new if n else text


def parse_scriptlet(path: Path) -> dict:
    text = path.read_text(encoding="utf-8")
    name = path.name
    aliases: list[str] = []
    uses: list[str] = []
    for line in text.splitlines():
        if not line.startswith("//"):
            break
        if m := NAME_RE.match(line):
            name = with_js(m.group(1).strip())
        elif m := ALIAS_RE.match(line):
            raw = [a.strip() for a in m.group(1).split(",") if a.strip()]
            aliases = [with_js(a) for a in raw]
        elif m := USES_RE.match(line):
            uses = [u.strip() for u in m.group(1).split(",") if u.strip()]
    is_template = PLACEHOLDER_RE.search(text) is not None
    if is_template:
        text = inject_prelude(text, uses)
    kind: dict | str = "template" if is_template else {"mime": "application/javascript"}
    content = base64.b64encode(text.encode("utf-8")).decode("ascii")
    return {
        "name": name,
        "aliases": aliases,
        "kind": kind,
        "content": content,
    }


# Base resources Rain must not ship, even when regenerating from an older base.
# de-amp.js derives from uBlock Origin's remove-attr (GPL-3.0-or-later), and it
# only runs when a page-level deAmpEnabled global is set, which Rain never does.
EXCLUDED_BASE = {"de-amp.js"}


def load_brave(path: Path) -> list[dict]:
    data = json.loads(path.read_text(encoding="utf-8"))
    if isinstance(data, dict) and type(data.get("format")) is int and data["format"] == 2:
        data = data.get("resources")
    if not isinstance(data, list):
        raise SystemExit(f"expected legacy base array or Mac v2 resources in {path}")
    return [entry for entry in data if entry.get("name") not in EXCLUDED_BASE]


# Compatibility spellings used by the runtime list catalog. Alias metadata only;
# the implementation payloads remain byte-identical.
COMPAT_ALIASES = {
    "no-fetch-if.js": ["prevent-fetch.js"],
    "no-setTimeout-if.js": ["setTimeout-defuser.js"],
    # prevent-xhr is the same scriptlet as no-xhr-if. Alias metadata only.
    "no-xhr-if.js": ["prevent-xhr.js"],
}

# uBO's requiresTrust applies to every spelling of this resource.
BASE_REQUIRES_TRUST = {"replace-node-text.js"}
TRUSTED = 1 << 0

# These ordinary policies must never be cloned into their full trusted resources.
# Require explicit Rain-authored templates, even when regenerating from an old base.
SEPARATE_TRUSTED_BODIES = {
    "set-local-storage-item.js": "trusted-set-local-storage-item.js",
    "set-session-storage-item.js": "trusted-set-session-storage-item.js",
    "set-constant.js": "trusted-set-constant.js",
    "set-cookie.js": "trusted-set-cookie.js",
    "set-attr.js": "trusted-set-attr.js",
    "remove-node-text.js": "trusted-rmnt.js",
}


def merge(brave: list[dict], rain: list[dict]) -> list[dict]:
    templates = {entry["name"]: entry for entry in rain}
    for ordinary, trusted in SEPARATE_TRUSTED_BODIES.items():
        if ordinary not in templates or trusted not in templates:
            raise ValueError(f"missing separate scriptlet templates: {ordinary}, {trusted}")
        if templates[ordinary]["content"] == templates[trusted]["content"]:
            raise ValueError(f"shared ordinary/trusted scriptlet body: {ordinary}")
        if trusted in templates[ordinary].get("aliases", []):
            raise ValueError(f"trusted name bound to ordinary template: {trusted}")
    by_name = {entry["name"]: entry for entry in brave}
    for entry in rain:
        previous = by_name.get(entry["name"], {})
        if previous.get("permission"):
            entry["permission"] = previous["permission"]
        if previous.get("requiresTrust") is True:
            entry["requiresTrust"] = True
        by_name[entry["name"]] = entry
    for name, aliases in COMPAT_ALIASES.items():
        entry = by_name[name]
        entry["aliases"] = list(dict.fromkeys(entry.get("aliases", []) + aliases))
    for entry in list(by_name.values()):
        source = base64.b64decode(entry["content"]).decode("utf-8", errors="replace")
        base_requires_trust = (entry["name"].startswith("trusted-")
                               or entry["name"] in BASE_REQUIRES_TRUST
                               or entry.get("requiresTrust") is True
                               or re.search(r"requiresTrust\s*:\s*true", source))
        trusted_aliases = [a for a in entry.get("aliases", []) if a.startswith("trusted-")]
        if base_requires_trust:
            entry["permission"] = entry.get("permission", 0) | TRUSTED
        elif trusted_aliases:
            entry["aliases"] = [a for a in entry["aliases"] if not a.startswith("trusted-")]
            # Undo the former alias-wide gate while preserving other permission bits.
            entry["permission"] = entry.get("permission", 0) & ~TRUSTED
            if not entry["permission"]:
                entry.pop("permission")
            if trusted_aliases[0] not in by_name:
                by_name[trusted_aliases[0]] = {
                    **entry, "name": trusted_aliases[0], "aliases": trusted_aliases[1:],
                    "permission": entry.get("permission", 0) | TRUSTED,
                }
    return [by_name[k] for k in sorted(by_name)]


def validate_resources(resources: list[dict]) -> None:
    if not isinstance(resources, list) or not resources:
        raise ValueError("resources must be a non-empty array")
    for entry in resources:
        name = entry["name"]
        aliases = entry.get("aliases", [])
        permission = entry.get("permission", 0)
        if not isinstance(name, str) or not name or not isinstance(aliases, list) or any(not isinstance(a, str) for a in aliases):
            raise ValueError("invalid resource name or aliases")
        if type(permission) is not int or not 0 <= permission <= 255:
            raise ValueError(f"{name}: invalid permission bits")
        if (name.startswith("trusted-") or name in BASE_REQUIRES_TRUST
                or any(a.startswith("trusted-") for a in aliases)) and not permission & TRUSTED:
            raise ValueError(f"{name}: trusted name or alias requires TRUSTED permission")
        source = base64.b64decode(entry["content"], validate=True).decode("utf-8", errors="replace")
        validate_placeholders(source, name)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("-o", "--output", type=Path, default=RESOURCES)
    parser.add_argument("--scriptlets", type=Path, default=SCRIPTLETS)
    parser.add_argument("--base", type=Path, default=RESOURCES)
    args = parser.parse_args()

    if not args.base.is_file():
        print(f"missing base resources {args.base}", file=sys.stderr)
        return 1
    if not args.scriptlets.is_dir():
        print(f"missing scriptlets dir {args.scriptlets}", file=sys.stderr)
        return 1

    brave = load_brave(args.base)
    # Check includes even when unused, and generator helpers before injection.
    validate_placeholders(PRELUDE, "generator prelude")
    for path in sorted(args.scriptlets.rglob("*.js")):
        validate_placeholders(path.read_text(encoding="utf-8"), str(path))
    rain = [parse_scriptlet(p) for p in sorted(args.scriptlets.glob("*.js"))]
    if not rain:
        print(f"no scriptlets in {args.scriptlets}", file=sys.stderr)
        return 1
    combined = merge(brave, rain)
    # Validate the actual output too, including third-party resources. Never
    # rewrite third-party bodies silently when a base resource fails this gate.
    validate_resources(combined)
    text = json.dumps({"format": 2, "resources": combined}, indent=2) + "\n"
    args.output.write_text(text, encoding="utf-8")
    if args.output == RESOURCES and MIRROR.parent.is_dir():
        MIRROR.write_text(text, encoding="utf-8")
    print(f"wrote {args.output} entries={len(combined)} rain={len(rain)} base={len(brave)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
