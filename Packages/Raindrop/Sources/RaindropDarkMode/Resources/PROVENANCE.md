The website dark mode engine and its per-site fixes are bundled locally and are not fetched during browsing.

- Engine files (`engine/color.js`, `theme.js`, `modify.js`, `variables.js`, `image.js`, `inline.js`, `css.js`, `shadow.js`, `manager.js`, `fixes.js`) come from Moonflower, the same author's Safari extension. The Moonflower source is not public. They are relicensed MPL-2.0 for Rain, with the MPL header above each file's existing first comment.
  At import (task 3.47a), only names changed: `window.__nocturne` → `window.__rainDark`, `dataset.nocturne` → `dataset.rainDark`, `--nocturne-` → `--rain-dark-`, `data-nocturne` → `data-rain-dark` (same suffix), and the `nocturne-…` classes → `rain-dark-…`. `Moonflower` in comments reads `Rain dark mode`. There were no logic changes at import: reversing only those renames reproduced each Moonflower file byte for byte. See "Adapted for Rain" below for subsequent changes.
- `dark-fixes.json` is Moonflower's per-site fixes list, derived from Dark Reader's dynamic theme fixes: https://github.com/darkreader/darkreader, MIT, Copyright (c) 2026 Dark Reader Ltd. It was checked against `main` at `1a1e3afa98e561db6e1a20333f79694229d8fdb2`. See `DarkReader-LICENSE`.
  The list keeps the same one-line JSON, `version` 2, `updated` 2026-06-25, and 4722 `fixes` entries. Only `--nocturne-` and `data-nocturne` names changed. Attributes real websites use, such as `[data-darkreader-scheme="dark"]` in `nativeDark` entries, are untouched.
- `modify.js` follows Dark Reader's documented HSL color approach.

Import baseline SHA-256 (task 3.47a, before the adaptations below):

| File | SHA-256 |
| --- | --- |
| DarkReader-LICENSE | `f0a5f835174494f8981b2cbb1a34054d4f887a5c865318650d6a17afe1c7850e` |
| dark-fixes.json | `3b9c19fd59aff3a178aebda66c88fc3b54d95dde35219b84f2cb12e033fa3fb5` |
| engine/color.js | `c417bb7e9b01771dcbaeb3906de151ff035335a34d64dc0e3e5b8112016247ba` |
| engine/css.js | `381b9bdc5f719f19940a67929b360170d1f3bee2a9486049d6577c89b463298f` |
| engine/fixes.js | `ecfc1e2efff4506e2b667d38da64355c5d3c5da4ea1a470957f7b47453ec8ec9` |
| engine/image.js | `b604ef86daaaf6de6796feb1ae5fc6f2c31a2c161fac8574d6af551c40d8ed90` |
| engine/inline.js | `319a54d8307231915f3dab49dd0fe8139feab2965d9c171d6e88b099d49bb89a` |
| engine/manager.js | `2336ce797db2bd5db4e00543fc7836958c46411adb7de08a7dd5cd241e5eb971` |
| engine/modify.js | `f6590cb04c82b10b573ae6b87bc6113e5cf1e72a71f6a6ccee909a8a452b869c` |
| engine/shadow.js | `9e5163f556901b8cafbc4b08fc6214503d5c8fd5d7dbf5da201633874488f866` |
| engine/theme.js | `db0ead2c144e9d4ab54441dd18fb360796cd6275f47362369b74edd23ff8b98e` |
| engine/variables.js | `732fa1390f6ed970712f8e782b3b222392ef67fb7f9cd46156276ad3da14dab2` |

## Adapted for Rain

- `rain-dark.js`: replaces Moonflower content.js with authoritative native configuration, isolated reply messaging, per-frame fixes and live state; removes extension messaging, Reader, entitlement and page-storage handling.
- `engine/manager.js`: CORS-first stylesheet reads with a native fallback, document fetch budget, motion-aware transitions, and synchronous native-theme detection that ignores the engine's own styles on re-apply.
- `WebsiteDarkTheme.swift` ports the six dark theme values from Moonflower `Model.swift` (`Theme.builtIns`); `DarkModeFixes.swift` ports the local `background.js` host matching order. Both carry MPL-2.0 headers.
- The import hashes above remain the original task 3.47a baseline.

- `rain-dark.js` messages carry a per-document token that Rain checks for CSS fallback and page-cache re-registration. Native attributes are restricted; native-theme and selector-only detection run at lifecycle, activation and color-scheme change boundaries. `engine/manager.js` restores inline color-scheme exactly and suppresses transitions during native-theme probes.

- `engine/variables.js`: removes the named-color regex lookbehind and prepares cached variable declarations while preserving selector/name merge order (DARK-perf2).
- `engine/css.js`: caches generated sheet overrides and prepared variables by CSSStyleSheet, rule count and owner for document and shadow roots (DARK-perf2).
- `engine/manager.js`: limits 400ms color transitions to live native updates, removes their rule after 500ms, and invalidates sheet caches on configuration changes (DARK-perf2).
- `engine/shadow.js`: avoids rewriting identical cached shadow override CSS (DARK-perf2).
- `rain-dark.js`: marks native update applications as live changes; startup and lifecycle applications do not request transitions (DARK-perf2).

- Contrast fixes from Rain for Mac's real-site QA (2026-11-20, `mac-dark-contrast`; the Mac lead edited this package with the owner's go-ahead):
  - `engine/manager.js`: the engine's sheets move to the end of `<head>` (they sat before `<head>`, so a page `!important` rule with the same selector won): with the rebuild a page sheet triggers, in the same parse, whenever a page sheet with colors follows them, and otherwise on a capped timer when `<head>` appears or a head manager removes them; `<html>` gets no empty `style` attribute back on disable.
  - `engine/inline.js`: custom properties defined in a `style` attribute get the same dark copies as a style sheet's, kept in sync (diffed, repaired after a same-value rewrite) and removed on disable.
  - `engine/variables.js`: bare channel variables (`--c: 18, 18, 18`, `--c: 0 0% 100%`, with an optional `/ alpha`) used as `rgb(var(--c))` or `hsl(var(--c))` get dark channel copies, passed along aliases of channel variables; `inlineOverrides` serves inline.js, recognizing values by pattern only.
  - `engine/css.js`: `contributes(sheet)` tells whether a page sheet gives the engine anything to override (manager.js moves its sheets only past those); a build collects every changed sheet's variables before preparing any.
- Accents and ink from the second real-site round (2026-11-21, `mac-dark-ink`; the Mac lead edited this package again with the owner's go-ahead, "Start next round"):
  - `engine/modify.js`: a darkened background (dark themes) also caps its relative luminance so the theme's text color reaches 4.5:1 (target 4.6 for rounding), lowering lightness with hue and saturation kept; bright yellows, greens and cyans no longer turn olive under light text.
  - `engine/inline.js`: SVG `fill` and `stroke` presentation attributes in a neutral or very dark color get the engine's text color through `data-rain-dark-svg-*` markers and `:where()` rules without `!important` (above the attribute, below page rules and the dynamic sheet): strokes, text fills and the fills of icon-sized shapes, not icons that already have a light part; box sizes are read after load.
  - `engine/manager.js`: a `svg` engine sheet for those rules, moved and removed with the others.
  - `engine/image.js`: a same-origin, dark, grey, at least 10% transparent, logo-shaped image is inverted (the dark and transparent thresholds are Dark Reader's for CSS background images, `src/inject/dynamic-theme/image.ts` at the commit above).
- White pages (2026-12-10, `mac-dark-white-pages`; the Mac lead edited this package with the owner's go-ahead). Moonflower's own engine leaves the same pages white:
  - `engine/color.js`: colors the fast path can't read (`oklch()`, `lab()`, `lch()`, `oklab()`, `hwb()`, `color()`, relative colors without `var()`) are painted on a 1-pixel canvas and read back in sRGB; values the canvas rejects return null. `currentColor` and `light-dark()` are left alone.
  - `engine/variables.js`: color functions are found with balanced parentheses, so the colors inside `color-mix()` and `light-dark()` are darkened one by one. Relative colors that set a channel, and modern functions of `var()`, become a CSS relative color (`hsl(from <author's expression> h s l / alpha)`) that applies the role's lightness mapping from `modify.js`'s dark-theme curves, on dark themes where the browser supports it. Variables defined inside `@media`, `@supports` or `@container` keep that condition on their dark copies.
  - `engine/css.js`: a `background`, border-side or `outline` shorthand holding `var()`, which CSSOM reads back as empty when the same rule sets a longhand afterwards, is read through Typed OM (`rule.styleMap`); only its color longhand is overridden, so the author's images and other longhands stay.
  - `engine/inline.js` and `engine/manager.js`: a style attribute the engine created for a legacy color attribute goes again on disable; an `about:` frame's canvas isn't painted, so a transparent frame stays transparent.
  - `engine/inline.js`: `<font color>` is drawn in the text role and restored on disable.
  - `engine/manager.js`: once `<body>` exists, a page counts as natively dark only if its first screen renders dark (4 of 5 sample points on a light canvas, otherwise 3); a dark class or attribute on `<html>` is only an early hint before `<body>` exists.
  - `rain-dark.js`: `about:` subframes (srcdoc, about:blank) follow the page's configuration and fix (`mainFix`); `ignoreNative` (a site set to On) skips the rendered-dark check, while a per-site fix naming the site's own dark theme (switch or selector) still applies.
  - `DarkModeConfig.swift`: `ignoreNative`, in the JSON only when true.
- 2026-12-15, listed sites that stay light and page `!important` rules in `<body>` (Mac `mac-dark-listed-light`):
  - `rain-dark.js`: after setting a listed site's own dark-theme switch (`nativeDark` with a class or attribute), the top document is checked once it has loaded (at `load`, or 1.5 s after DOMContentLoaded), and at once when dark mode is switched on in a loaded page. If its first screen still renders light, the switch is taken back and the engine darkens the page for the rest of that document. A page that passed isn't judged again. An attribute is reverted only while it still holds the value set here. Before, such pages (a search home page, a signed-out landing page) stayed white with the engine off.
  - `engine/css.js`: the copies of a page's own `!important` declarations are emitted in `@layer rain-dark-important` (not inside nested rules), so they win over the page's unlayered `!important` rules whatever the order. A style sheet placed in `<body>` comes after the engine's sheets in `<head>` and used to win that tie.

## Raindrop reconstruction

`dark-fixes.json` was absent from the Mac source tree. Rebuilt from Moonflower `Shared (Extension)/Resources/fixes.json` by byte replacements `--nocturne-` → `--rain-dark-` and `data-nocturne` → `data-rain-dark` only; one-line formatting, version 2, updated 2026-06-25, and all 4722 entries are preserved.

| File | Rebuilt SHA-256 | Mac import SHA-256 | Comparison |
| --- | --- | --- | --- |
| dark-fixes.json | `3b9c19fd59aff3a178aebda66c88fc3b54d95dde35219b84f2cb12e033fa3fb5` | `3b9c19fd59aff3a178aebda66c88fc3b54d95dde35219b84f2cb12e033fa3fb5` | Match |

All engine files, `rain-dark.js`, and `DarkReader-LICENSE` were copied byte-for-byte from the Mac source. This provenance file retains the Mac text above with this reconstruction note appended.

## Package shipped bytes

Current SHA-256 values for the resources shipped by `RaindropDarkMode` (including the adaptations above):

| Resource | SHA-256 |
| --- | --- |
| `DarkReader-LICENSE` | `f0a5f835174494f8981b2cbb1a34054d4f887a5c865318650d6a17afe1c7850e` |
| `dark-fixes.json` | `3b9c19fd59aff3a178aebda66c88fc3b54d95dde35219b84f2cb12e033fa3fb5` |
| `engine/color.js` | `e87406bc94a93a2fcd454d8ab7aaa121ad8123da85b2b2596a4d2f6ab28b0aeb` |
| `engine/css.js` | `6be87c114416e192a3024faf22ba96fae880cf3ec5f877b943a0aa7afe9819c5` |
| `engine/fixes.js` | `ecfc1e2efff4506e2b667d38da64355c5d3c5da4ea1a470957f7b47453ec8ec9` |
| `engine/image.js` | `08aa294483aa8d83d967f70c3a5552f054b518e812b43be890a12461d3670c9a` |
| `engine/inline.js` | `70a771750852d919d4b9e077b60320b41913221ea769b16d837b9e13efe77545` |
| `engine/manager.js` | `dd8009f6186f9abcf7a3108f6d10cb98ea1bc8b9eefcbf7af9db185ae22735da` |
| `engine/modify.js` | `030ebbc6cc336c1a1275847a3b1af52ffef34b6dc15a113401293aef13872054` |
| `engine/shadow.js` | `ca13d455e8015f0978709cb91c89142990a0ced8c54c06ae56d685bb04c41e84` |
| `engine/theme.js` | `db0ead2c144e9d4ab54441dd18fb360796cd6275f47362369b74edd23ff8b98e` |
| `engine/variables.js` | `775f9bac0fead54e5b7bb4d01230c52427ac0b524548c9f3ae3e90938d255cab` |
| `rain-dark.js` | `b1246f4ad73059603987270e4ee3dd40b814833f6679ac2b0cd31ebbee775a1e` |
