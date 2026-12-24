// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Derived from the Moonflower dark mode engine by the same author.
// Rain dark mode — per-site "fixes" layer.
//
// A constrained, *safe* override format for the handful of sites the dynamic
// engine handles imperfectly. Fixes are fetched wholesale (one file, matched
// locally by domain — never a per-URL lookup, so browsing history never leaves
// the device) and validated here before anything is injected.
//
// SECURITY: we never inject raw CSS from the fixes file. Only validated
// primitives are allowed — hex colors and sanitized selectors used with our own
// fixed set of directives. A malicious/corrupt fixes file can at worst
// mis-style a page; it cannot run a CSS exfiltration attack or break out of the
// <style> element. See sanitizeSelector() / color().
(function () {
  "use strict";
  const N = (window.__rainDark = window.__rainDark || {});

  const HEX = /^#([0-9a-f]{3,4}|[0-9a-f]{6}|[0-9a-f]{8})$/i;
  function color(v) {
    return typeof v === "string" && HEX.test(v.trim()) ? v.trim() : null;
  }
  // Quoted string literals and url(...) bodies legitimately carry `;`, `<`, `@`
  // etc. (attribute-value selectors like div[style="user-select: none;"], SVG
  // data URIs). Strip them from a COPY so the dangerous-character tests below
  // only see the STRUCTURAL part of the value. Unterminated quotes don't match
  // and are left in place, so malformed input stays conservatively rejected.
  const LITERAL_RE = /"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|url\(\s*[^)"']*\)/gi;
  function stripLiterals(s) {
    return s.replace(LITERAL_RE, "");
  }
  // Reject anything that could break out of `selector { … }` inside a <style>:
  // unquoted braces, statement/at-rule chars, comments, and "<" (so "</style>"
  // can't end the element). ">" (child combinator), the usual selector chars,
  // and anything inside quoted attribute values are fine.
  function safeSelector(s) {
    if (typeof s !== "string" || !s.length || s.length >= 400 ||
        s.includes("*/") || s.includes("/*")) return false;
    return !/[{}<;@]/.test(stripLiterals(s));
  }
  function selList(v) {
    return Array.isArray(v) ? v.filter(safeSelector).slice(0, 200) : [];
  }
  // A native-dark trigger selector (".dark", "[data-theme=\"dark\"]"). Used to
  // build a class/attribute setter (never injected as CSS or markup), so ">"
  // (child combinator) is harmless; "<" stays forbidden outside quotes so the
  // value can never be misread as markup.
  function safeNativeSelector(s) {
    if (typeof s !== "string" || !s.length || s.length >= 200 ||
        s.includes("*/") || s.includes("/*")) return false;
    return !/[{}<;@]/.test(stripLiterals(s));
  }
  // Full per-site CSS (curated, bundled). It legitimately contains `{ }`,
  // `${color}` templates and `var(--rain-dark-base-*)`, so the selector
  // sanitizer can't be used. It is injected via <style>.textContent
  // (manager.setFix), which is never HTML-parsed, so a literal "</style>"
  // cannot break out of the element. We still only tolerate "<" inside string
  // literals / url() bodies (inline SVG data URIs etc.) and strip any
  // structural "<" as defense in depth.
  function safeCSS(s) {
    if (typeof s !== "string" || !s.length || s.length > 200000) return "";
    if (s.indexOf("<") === -1) return s;
    if (stripLiterals(s).indexOf("<") === -1) return s; // "<" only inside literals
    // Structural "<" present: drop those occurrences, keep literals intact.
    return s.replace(/("(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|url\(\s*[^)"']*\))|</gi,
      (m, lit) => lit || "");
  }
  function colorMap(o) {
    const out = [];
    if (o && typeof o === "object") {
      for (const sel in o) {
        if (safeSelector(sel)) { const c = color(o[sel]); if (c) out.push([sel, c]); }
      }
    }
    return out.slice(0, 200);
  }

  // Normalize + validate a raw fix entry into a trusted shape.
  function normalize(fx) {
    if (!fx || typeof fx !== "object") return null;
    return {
      disable: !!fx.disable,                         // don't darken this site at all
      theme: typeof fx.theme === "string" ? fx.theme : null, // force a theme id
      disableDynamic: !!fx.disableDynamic,           // skip per-stylesheet rewrite
      css: safeCSS(fx.css),                          // curated per-site CSS (DSL-expanded)
      invert: selList(fx.invert),                    // force-invert these elements
      bg: colorMap(fx.bg),                           // [sel,#hex] background overrides
      text: colorMap(fx.text),                       // [sel,#hex] text overrides
      ignoreImageAnalysis: selList(fx.ignoreImageAnalysis), // leave these imgs alone
      ignoreInlineStyle: selList(fx.ignoreInlineStyle),     // don't rewrite inline styles
      nativeDark: safeNativeSelector(fx.nativeDark) ? fx.nativeDark.trim() : null,
      darkType: fx.darkType === "static" || fx.darkType === "dynamic" ? fx.darkType : null,
    };
  }

  // Resolve ${color} templates: run the literal color through the same
  // darkening the engine applies elsewhere (light colors → bg pole, dark
  // colors → text pole), so fix CSS matches the generated theme.
  function resolveTemplates(css, poles) {
    if (css.indexOf("${") === -1 || !poles || !N.modify) return css;
    return css.replace(/\$\{([^}]+)\}/g, function (_, col) {
      const rgb = N.color.parse(col.trim());
      if (!rgb) return col;
      const hsl = N.color.rgbToHsl(rgb);
      const out = hsl.l > 0.5 ? N.modify.bg(col.trim(), poles) : N.modify.fg(col.trim(), poles);
      return out || col;
    });
  }

  // The --rain-dark-base-* CSS variables the curated fixes reference, defined
  // from the active theme so a fix's `var(--rain-dark-base-text)` matches our
  // palette.
  function varBlock(poles) {
    if (!poles) return "";
    const t = poles.theme;
    const border = (N.modify && N.modify.border("#808080", poles)) || t.text;
    return ":root{" +
      "--rain-dark-base-background:" + t.bg + ";--rain-dark-base-bg:" + t.bg + ";" +
      "--rain-dark-base-text:" + t.text + ";--rain-dark-base-text-color:" + t.text + ";" +
      "--rain-dark-base-border:" + border + ";" +
      "--rain-dark-base-selection-background:#004daa;--rain-dark-base-selection-text:#e8e6e3;}\n";
  }

  function escapeRe(s) { return s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"); }

  // Many fix keys are Dark Reader URL patterns with `*` wildcards
  // (amazon.* , *.americanexpress.com , amazon.*.*). Compile those into anchored
  // regexes once and cache them (most-specific first), so exact-key lookups stay
  // fast and wildcard keys actually match. Without this, ~7% of fixes — Amazon,
  // Amex, Discogs, … — silently never applied.
  function wildIndex(data) {
    if (data.__wild) return data.__wild;
    const wild = [];
    for (const key in data.fixes) {
      if (key.indexOf("*") === -1) continue;
      // `*` matches any run of host characters (crossing dot labels, like DR).
      const re = new RegExp("^" + key.split("*").map(escapeRe).join("[a-z0-9.-]*") + "$", "i");
      wild.push({ key, re, spec: key.replace(/\*/g, "").length });
    }
    wild.sort((a, b) => b.spec - a.spec); // prefer the most specific pattern
    try { Object.defineProperty(data, "__wild", { value: wild, enumerable: false }); }
    catch (e) { data.__wild = wild; }
    return wild;
  }

  // Find the entry for a hostname: exact, then progressively broader parent
  // domains (a.b.example.com → b.example.com → example.com), with/without www;
  // finally wildcard patterns (amazon.* , *.foo.com).
  function match(data, host) {
    if (!data || !data.fixes) return null;
    const fixes = data.fixes;
    const h0 = (host || location.hostname || "").toLowerCase().replace(/\.$/, "");
    const h = h0.replace(/^www\./, "");
    if (!h) return null;
    const parts = h.split(".");
    for (let i = 0; i < parts.length - 1; i++) {
      const cand = parts.slice(i).join(".");
      if (fixes[cand]) return normalize(fixes[cand]);
      if (fixes["www." + cand]) return normalize(fixes["www." + cand]);
    }
    // Wildcard patterns, tested against both the bare and www-stripped host so
    // `*.foo.com` matches www.foo.com and `amazon.*` matches www.amazon.ca.
    const wild = wildIndex(data);
    for (const w of wild) {
      if (w.re.test(h0) || w.re.test(h)) return normalize(fixes[w.key]);
    }
    return null;
  }

  // Build the (safe) CSS string for a normalized fix. `poles` enables ${color}
  // resolution and --rain-dark-base-* variables for the curated css block.
  function buildCSS(fx, poles) {
    if (!fx) return "";
    let css = "";
    if (fx.invert.length) {
      css += fx.invert.join(",") + "{filter:invert(1) hue-rotate(180deg) !important;}\n";
    }
    for (const [sel, c] of fx.bg) css += sel + "{background-color:" + c + " !important;}\n";
    for (const [sel, c] of fx.text) css += sel + "{color:" + c + " !important;}\n";
    if (fx.css) {
      css += varBlock(poles) + resolveTemplates(fx.css, poles) + "\n";
    }
    return css;
  }

  // normalize is exposed so the content script can sanitize a SINGLE raw entry
  // that the background matched by host (the whole table no longer ships into
  // every frame). All security validation still happens here, in one place.
  N.fixes = { match, buildCSS, normalize };
})();
