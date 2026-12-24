// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Derived from the Moonflower dark mode engine by the same author.
// Rain dark mode — stylesheet analysis & rewriting.
// Walks every readable stylesheet and emits a parallel override stylesheet that
// remaps each color-bearing declaration toward the theme. Value transformation
// (literal colors + var() usages) is delegated to N.variables.transformValue.
(function () {
  "use strict";
  const N = (window.__rainDark = window.__rainDark || {});

  // Kept for inline.js, which transforms standalone values.
  function rewriteValue(value, cat, poles) {
    return N.variables.transformValue(value, cat, poles);
  }

  // Shorthands we re-check for var() content (their longhands go "pending").
  const SHORTHANDS = [
    ["background", "bg"],
    ["border", "border"], ["border-top", "border"], ["border-right", "border"],
    ["border-bottom", "border"], ["border-left", "border"], ["outline", "border"],
  ];

  function categorize(prop) {
    if (prop === "background-color" || prop === "background") return "bg";
    if (prop === "background-image") return "bgimage";
    if (prop === "color" || prop === "caret-color" || prop === "fill" ||
        prop === "stroke" || prop === "-webkit-text-fill-color" ||
        prop === "text-decoration-color" || prop === "column-rule-color" ||
        prop === "text-emphasis-color" || prop === "stop-color" ||
        prop === "flood-color" || prop === "lighting-color") return "fg";
    if (prop.indexOf("shadow") !== -1) return "shadow";
    if (prop.indexOf("border") !== -1 || prop.indexOf("outline") !== -1) return "border";
    return null;
  }

  // The page's own !important declarations: their copies go in a cascade layer. Among
  // !important declarations a layered one beats every unlayered one, whatever the order
  // or the specificity. Without it a page rule in a style sheet placed in <body> (CSS
  // modules, streamed components) came after the engine's sheets in <head> and won the
  // tie: a header kept `background: #fff !important` under lightened text.
  const HARD_LAYER = "rain-dark-important";
  function processStyleRule(rule, poles, advanced, nested) {
    const style = rule.style;
    if (!style || !style.length) return "";
    const decls = [], hard = [];
    // Not inside a nested rule: the copy keeps its place under the parent selector.
    const into = (prop) => !nested && style.getPropertyPriority(prop) === "important" ? hard : decls;
    const killImages = !!(advanced && advanced.backgroundImages === false);
    let killBgImage = false; // a `background:` shorthand carried a url() to strip
    let emptyColor = false; // a color longhand read back empty (see recoverShorthands)
    for (let i = 0; i < style.length; i++) {
      const prop = style.item(i);
      if (prop.indexOf("--") === 0) continue; // var defs handled by variables.js

      // Neutralize blend modes. Sites use mix-blend-mode (multiply/screen/etc.)
      // to composite logos and product images against their ORIGINAL light
      // background; once we darken that background the blend turns images muddy
      // or washed-out (Amazon's product grid is the classic case). Forcing
      // normal restores them, engine-wide.
      if (prop === "mix-blend-mode") {
        const v = style.getPropertyValue(prop);
        if (v && v !== "normal") decls.push("mix-blend-mode:normal !important;");
        continue;
      }

      const cat = categorize(prop);
      if (!cat) continue;
      const value = style.getPropertyValue(prop);
      if (!value) {
        if (RECOVERABLE.has(prop)) emptyColor = true;
        continue;
      }

      if (cat === "bgimage") {
        if (killImages) {
          decls.push("background-image:none !important;");
          continue;
        }
        // Rewrite gradient stops + any var() colors; leave url() images alone.
        const out = N.variables.transformValue(value, "bg", poles);
        if (out) into(prop).push(`background-image:${out} !important;`);
        continue;
      }

      // The `background:` shorthand can also carry an image (`background:url(...)`);
      // the bgimage branch above only sees the longhand. Flag it so we strip the
      // image with a trailing background-image:none (appended last, so it wins
      // over the shorthand we still emit below to keep the darkened color).
      if (killImages && prop === "background" && value.indexOf("url(") !== -1) {
        killBgImage = true;
      }

      const out = N.variables.transformValue(value, cat, poles);
      if (out) into(prop).push(`${prop}:${out} !important;`);
    }

    // Shorthands containing var() (e.g. `background: var(--c)`) are stored as
    // pending-substitution values: their longhands read as empty, so the loop
    // above skips them. Handle those shorthands explicitly.
    for (const [prop, cat] of SHORTHANDS) {
      const value = style.getPropertyValue(prop);
      if (value && value.indexOf("var(") !== -1) {
        const out = N.variables.transformValue(value, cat, poles);
        if (out) into(prop).push(`${prop}:${out} !important;`);
        if (killImages && prop === "background" && value.indexOf("url(") !== -1) {
          killBgImage = true;
        }
      }
    }

    if (emptyColor && rule.styleMap) recoverShorthands(rule, poles, decls);

    // Appended LAST so this longhand overrides the background-image set by any
    // `background:` shorthand we emitted above.
    if (killBgImage) decls.push("background-image:none !important;");

    let out = decls.length ? `${rule.selectorText}{${decls.join("")}}\n` : "";
    if (hard.length) out += `@layer ${HARD_LAYER}{${rule.selectorText}{${hard.join("")}}}\n`;
    return out;
  }

  // A shorthand holding var() whose longhand the same rule sets afterwards
  // (`background: color-mix(in sRGB, var(--bg) 85%, transparent); background-clip:
  // padding-box`) reads back empty: WebKit serializes the shorthand and its pending
  // longhands as "", so the loops above never saw it and a sticky header stayed light.
  // Typed OM still holds the author's text. Only the color is overridden, so the
  // author's other longhands keep their own values.
  const RECOVER = [["background", "background-color", "bg"],
    ["border-top", "border-top-color", "border"], ["border-right", "border-right-color", "border"],
    ["border-bottom", "border-bottom-color", "border"], ["border-left", "border-left-color", "border"],
    ["outline", "outline-color", "border"]].map(([shorthand, longhand, cat]) =>
      [shorthand, longhand, cat, new RegExp("(^|[\\s;{])" + longhand + ":\\s*;")]);
  const RECOVERABLE = new Set(RECOVER.map((r) => r[1]));
  const IMAGE_FN = /^(url|[a-z-]*gradient|image-set|-webkit-image-set|cross-fade|element)\(/i;
  const COLOR_FN = /^(rgba?|hsla?|hwb|lab|lch|oklab|oklch|color-mix|light-dark|color)\(/i;
  function recoverShorthands(rule, poles, decls) {
    const style = rule.style;
    let css = null;
    for (const [shorthand, longhand, cat, lost] of RECOVER) {
      if (style.getPropertyValue(shorthand) || style.getPropertyValue(longhand)) continue;
      // Lost only when the rule serializes the longhand itself as empty; a readable
      // covering shorthand (`border: var(--b)`) was handled above.
      if (css === null) css = style.cssText;
      if (!lost.test(css)) continue;
      let text = "";
      try {
        const value = rule.styleMap.get(longhand);
        if (value && value.constructor && value.constructor.name === "CSSUnparsedValue") text = String(value);
      } catch (e) {}
      if (!text || text.indexOf("var(") === -1) continue;
      const tokens = splitTop(splitTop(text, ",").pop(), " ");
      // A lone var() may hold a color or an image. Only the color longhand is set: if
      // the variable holds an image, that declaration is invalid at computed time and
      // the color falls back to transparent, as in the author's shorthand, while the
      // author's image (and any image a more specific rule sets) stays.
      const lone = tokens.length === 1 && /^var\(/i.test(tokens[0]);
      // A lone var() in a border holds the whole border (`1px solid …`), not a color.
      const color = lone ? (cat === "bg" ? tokens[0] : null)
        : tokens.length === 1 ? (IMAGE_FN.test(tokens[0]) ? null : tokens[0]) : pickColor(tokens);
      if (color) {
        const out = N.variables.transformValue(color, cat, poles);
        if (out) decls.push(`${longhand}:${out} !important;`);
      }
    }
  }
  // Splits at top-level separators (outside parentheses).
  function splitTop(text, sep) {
    const parts = [];
    let depth = 0, start = 0;
    for (let i = 0; i < text.length; i++) {
      const ch = text[i];
      if (ch === "(") depth++;
      else if (ch === ")") depth--;
      else if (depth === 0 && (sep === " " ? /\s/.test(ch) : ch === sep)) { parts.push(text.slice(start, i)); start = i + 1; }
    }
    parts.push(text.slice(start));
    return parts.map((p) => p.trim()).filter(Boolean);
  }
  // The one color among a shorthand's tokens: a literal if there is exactly one,
  // otherwise a single var(); none when it's ambiguous.
  function pickColor(tokens) {
    const literal = [], vars = [];
    for (const t of tokens) {
      if (/^var\(/i.test(t)) vars.push(t);
      else if (COLOR_FN.test(t) || N.color.parse(t)) literal.push(t);
    }
    if (literal.length === 1) return literal[0];
    return !literal.length && vars.length === 1 ? vars[0] : null;
  }

  // Wrap processed inner rules back into the grouping at-rule they came from.
  // Explicit dispatch (media / container / supports / layer) — the old
  // media-vs-conditionText heuristic mislabeled @container as @supports and
  // skipped @layer entirely.
  function wrapGrouping(rule, inner) {
    const ctor = (rule.constructor && rule.constructor.name) || "";
    if (ctor === "CSSMediaRule" || rule.type === 4 || rule.media) {
      const cond = (rule.media && rule.media.mediaText) || "all";
      return `@media ${cond}{\n${inner}}\n`;
    }
    if (ctor === "CSSContainerRule" ||
        (typeof CSSContainerRule !== "undefined" && rule instanceof CSSContainerRule)) {
      return `@container ${rule.conditionText}{\n${inner}}\n`;
    }
    if (ctor === "CSSSupportsRule" || rule.type === 12 ||
        (rule.conditionText != null && ctor !== "CSSLayerBlockRule")) {
      // Known @supports, plus any unknown conditional grouping rule —
      // @supports is the safest wrapper for a bare condition.
      return `@supports ${rule.conditionText}{\n${inner}}\n`;
    }
    if (ctor === "CSSScopeRule" ||
        (typeof CSSScopeRule !== "undefined" && rule instanceof CSSScopeRule)) {
      // @scope selectors are scope-relative; emitting them unwrapped would
      // apply our !important overrides document-wide. Re-wrap when the
      // prelude is reconstructible; a prelude-less @scope is scoped to its
      // owner <style>'s parent, which we can't reproduce — skip it (matches
      // the pre-fix behavior for these rules).
      if (rule.start) {
        const end = rule.end ? ` to (${rule.end})` : "";
        return `@scope (${rule.start})${end}{\n${inner}}\n`;
      }
      return "";
    }
    // @layer blocks (and other unconditional groupings): emit the inner rules
    // UNWRAPPED. Our overrides live in an injected, unlayered sheet and every
    // declaration processStyleRule emits carries !important; for the page's
    // (normal) declarations, unlayered author styles beat layered ones, so
    // hoisting the overrides out of the layer preserves — in fact strengthens
    // — their cascade position. Re-wrapping in `@layer <name>` would instead
    // merge them into the page's global layer order, where an earlier layer
    // could beat them.
    return inner;
  }

  function processRules(rules, poles, advanced, crossOrigin, nested) {
    let out = "";
    for (const rule of rules) {
      try {
        if (rule.type === 1 || (rule.selectorText && rule.style)) {
          out += processStyleRule(rule, poles, advanced, nested);
          // Native CSS nesting: a style rule can itself contain child rules
          // (nested style rules and nested @media/@supports/...). Child
          // selectorText is serialized relative to the parent (e.g. "& .b"),
          // NOT resolved, so emitting children as top-level siblings would
          // drop the parent constraint. Re-nest the processed children under
          // the parent selector instead — Safari parses nesting natively.
          if (rule.cssRules && rule.cssRules.length) {
            const inside = processRules(rule.cssRules, poles, advanced, crossOrigin, true);
            if (inside) out += `${rule.selectorText}{\n${inside}}\n`;
          }
        } else if (rule.styleSheet) {
          // @import — the imported sheet hangs off .styleSheet, not .cssRules.
          let imported = null;
          try { imported = rule.styleSheet.cssRules; } catch (e) {
            // Cross-origin import: hand it to the background fetch like a
            // cross-origin <link>.
            if (crossOrigin && rule.styleSheet.href) crossOrigin.push(rule.styleSheet.href);
          }
          if (imported) {
            const inner = processRules(imported, poles, advanced, crossOrigin, nested);
            if (inner) {
              const cond = rule.media && rule.media.mediaText;
              out += cond ? `@media ${cond}{\n${inner}}\n` : inner;
            }
          }
        } else if (rule.cssRules) {
          // Any grouping rule: @media, @supports, @container, @layer, ...
          const inner = processRules(rule.cssRules, poles, advanced, crossOrigin, nested);
          if (inner) out += wrapGrouping(rule, inner);
        }
      } catch (e) {}
    }
    return out;
  }

  // Gather readable rule lists from a root's <style>/<link> sheets AND its
  // constructable adoptedStyleSheets. Works for `document` or a ShadowRoot.
  function collectSheets(root) {
    const sheets = [];
    const crossOrigin = [];
    const lists = [];
    if (root.styleSheets) lists.push(...Array.from(root.styleSheets));
    if (root.adoptedStyleSheets) lists.push(...Array.from(root.adoptedStyleSheets));
    for (const sheet of lists) {
      const node = sheet.ownerNode;
      if (node && node.classList && node.classList.contains("rain-dark-style")) continue;
      let rules = null;
      try { rules = sheet.cssRules; } catch (e) {
        if (sheet.href) crossOrigin.push(sheet.href);
        continue;
      }
      if (rules) sheets.push({ sheet, rules, node });
    }
    return { sheets, crossOrigin };
  }

  // Shared by document and shadow roots. Weak keys do not retain removed sheets.
  let sheetCache = new WeakMap();
  function clearCache() { sheetCache = new WeakMap(); }

  // Count rules and serialized lengths, including nested and imported rules.
  // Same-length edits remain an accepted gap in this cheap content signature.
  function contentSignature(rules) {
    let count = rules.length, length = 0;
    for (const rule of rules) {
      try {
        length += rule.cssText.length;
        const inner = rule.styleSheet ? rule.styleSheet.cssRules : rule.cssRules;
        if (inner) {
          const signature = contentSignature(inner);
          count += signature.count;
          length += signature.length;
        }
      } catch (e) {} // Unreadable cross-origin imports are fetched separately.
    }
    return { count, length };
  }

  // Returns { css, crossOrigin: [hrefs] } for any root (document or ShadowRoot).
  function buildFromRoot(root, poles, advanced) {
    const { sheets, crossOrigin } = collectSheets(root);
    const store = [];
    const parts = [];
    // Collect every changed sheet's variables before preparing any: an alias gets
    // channel copies only when its target is a channel variable (variables.js), and
    // the target may be defined in a later sheet.
    const fresh = new Map();
    for (const { sheet, rules, node } of sheets) {
      const signature = contentSignature(rules);
      const entry = sheetCache.get(sheet);
      if (!entry || entry.count !== signature.count ||
          entry.length !== signature.length || entry.owner !== node) {
        const vars = [];
        N.variables.collect(rules, vars);
        fresh.set(sheet, { signature, vars });
      }
    }
    for (const { sheet, rules, node } of sheets) {
      let entry = sheetCache.get(sheet);
      const pending = fresh.get(sheet);
      if (pending) {
        const urls = [];
        entry = { count: pending.signature.count, length: pending.signature.length, owner: node,
                  vars: N.variables.prepareOverrides(pending.vars, poles),
                  css: processRules(rules, poles, advanced, urls), urls };
        sheetCache.set(sheet, entry);
      }
      for (const def of entry.vars) store.push(def);
      parts.push(entry.css);
      crossOrigin.push(...entry.urls);
    }
    // Keep the original all-variables-first cascade and selector grouping.
    return { css: N.variables.buildOverrides(store, poles) + parts.join(""), crossOrigin };
  }

  function buildFromDocument(poles, advanced) {
    return buildFromRoot(document, poles, advanced);
  }

  // Parse a raw CSS text blob (fetched cross-origin sheet) via a detached
  // <style> so we get a real CSSOM to walk.
  function buildFromText(cssText, poles, advanced) {
    const el = document.createElement("style");
    el.className = "rain-dark-style"; // parsing only; never a source sheet
    el.textContent = cssText;
    el.media = "max-width: 1px"; // never applies; just parses
    (document.head || document.documentElement).appendChild(el);
    let out = "";
    try {
      if (el.sheet && el.sheet.cssRules) {
        const store = [];
        N.variables.collect(el.sheet.cssRules, store);
        out = N.variables.buildOverrides(store, poles) +
              processRules(el.sheet.cssRules, poles, advanced);
      }
    } catch (e) {}
    el.remove();
    return out;
  }

  // Does this sheet give the engine anything to override? An unreadable sheet
  // counts (its colors arrive by fetch), and so does one no build has seen yet.
  function contributes(sheet) {
    if (!sheet) return false;
    try { if (!sheet.cssRules) return false; } catch (e) { return true; }
    const entry = sheetCache.get(sheet);
    return !entry || !!(entry.css || (entry.vars && entry.vars.length));
  }

  N.css = { rewriteValue, buildFromDocument, buildFromRoot, buildFromText, categorize, processRules, clearCache, contributes };
})();
