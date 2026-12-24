// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Derived from the Moonflower dark mode engine by the same author.
// Rain dark mode — CSS custom-property ("--var") handling + unified value transform.
//
// Modern sites declare `--c: #fff` and use `color: var(--c)`. We can't know a
// raw `var(--c)` color, so for every color-bearing variable we emit three
// modified overrides (--rain-dark-bg/fg/border--c) under the same selector, then
// rewrite each usage to the override that matches the property's role, with a
// fallback to the original variable so nothing breaks if an override is missing.
(function () {
  "use strict";
  const N = (window.__rainDark = window.__rainDark || {});

  const NAMED = [
    "white","black","red","green","blue","yellow","orange","purple","pink","gray","grey",
    "silver","gold","navy","teal","maroon","olive","lime","aqua","cyan","magenta","fuchsia",
    "brown","beige","ivory","khaki","coral","salmon","crimson","indigo","violet","turquoise",
    "tan","tomato","orchid","plum","azure","lavender","wheat","snow","linen","gainsboro",
    "darkgray","darkgrey","lightgray","lightgrey","dimgray","dimgrey","slategray","slategrey",
    "whitesmoke","ghostwhite","floralwhite","seashell","aliceblue","honeydew","mintcream",
    "darkblue","darkred","darkgreen","lightblue","lightgreen","steelblue","royalblue",
    "midnightblue","forestgreen","seagreen","firebrick","goldenrod","chocolate","sienna",
  ];
  const NAMED_RE = new RegExp("(^|[^\\w-])(" + NAMED.join("|") + ")(?![\\w-])", "gi");
  // Color functions, found with balanced parentheses by eachColorFunction. Before
  // the modern ones were listed, oklch(), lab(), color() and relative colors passed
  // through untouched: their light surfaces stayed white and their dark text stayed
  // dark on the darkened page.
  const COLOR_FN_SRC = "(^|[^\\w-])(rgba?|hsla?|hwb|lab|lch|oklab|oklch|color-mix|light-dark|color)\\(";
  const HEX_RE = /#[0-9a-fA-F]{3,8}\b/g;
  const URL_RE = /url\(\s*(?:"[^"]*"|'[^']*'|[^)]*)\)/gi;
  const COLORISH_RE = /#[0-9a-fA-F]{3,8}\b|\b(?:rgba?|hsla?|hwb|lab|lch|oklab|oklch|color-mix|light-dark|color)\(|\bvar\(|gradient\(/i;

  // Private-use sentinels protect already-transformed var() expressions from
  // the literal-color regexes that run afterwards.
  const OPEN = String.fromCharCode(0xE000);
  const CLOSE = String.fromCharCode(0xE001);
  const SLOT_RE = new RegExp(OPEN + "(\\d+)" + CLOSE, "g");

  function roleName(cat) {
    if (cat === "fg") return "fg";
    if (cat === "border") return "border";
    return "bg"; // bg, shadow, bgimage
  }

  function modifierFor(cat, poles) {
    const role = roleName(cat);
    if (role === "fg") return (v) => N.modify.fg(v, poles);
    if (role === "border") return (v) => N.modify.border(v, poles);
    return (v) => N.modify.bg(v, poles);
  }

  function overrideName(role, rawName) {
    return "--rain-dark-" + role + "--" + rawName.replace(/^--/, "");
  }

  // --- channel variables: `--c: 255 255 255` used as `rgb(var(--c))` ---
  // Theme systems (Shopify, Bootstrap's *-rgb, Tailwind and shadcn tokens) keep
  // bare channels in a variable and wrap it in rgb()/hsl() where it's used. The
  // value isn't a color on its own, so it got no override and every such color
  // stayed as authored. Channel copies get their own names and are referenced
  // only from inside a color function, so other uses of the variable are untouched.
  const CHANNELS_RE = /^(-?[\d.]+(?:deg)?)(\s*,\s*|\s+)(-?[\d.]+%?)(\s*,\s*|\s+)(-?[\d.]+%?)(?:\s*\/\s*([\d.]+%?))?$/;
  // fn( var(--c) …  or  fn( var(--c, fallback) …  (a fallback without parentheses)
  const CHANNEL_FN_RE = /\b(rgba?|hsla?)\(\s*var\(\s*(--[A-Za-z0-9_-]+)\s*(,[^()]*)?\)/gi;
  const ALIAS_RE = /^var\(\s*(--[A-Za-z0-9_-]+)\s*(?:,[^()]*)?\)$/;

  // Names holding bare channels anywhere in the document, so far. Only aliases of
  // these get channel copies: most design-token aliases point at whole colors, and
  // copying every alias grew the override sheet by up to half.
  const channelNames = new Set();

  function channelName(role, rawName) {
    return "--rain-dark-" + role + "-ch--" + rawName.replace(/^--/, "");
  }

  function channelColor(value) {
    const m = CHANNELS_RE.exec(String(value).trim());
    if (!m) return null;
    const [a, b, c, alpha] = [m[1], m[3], m[5], m[6]];
    const comma = m[2].indexOf(",") !== -1;
    if (!a.endsWith("%") && b.endsWith("%") && c.endsWith("%")) {
      return { fn: "hsl", css: `hsl(${parseFloat(a)}, ${b}, ${c})`, comma, alpha };
    }
    if (![a, b, c].some((x) => x.endsWith("%") || x.endsWith("deg")) && [a, b, c].every((x) => +x >= 0 && +x <= 255)) {
      return { fn: "rgb", css: `rgb(${a}, ${b}, ${c})`, comma, alpha };
    }
    return null;
  }

  function channelValue(value, role, poles) {
    const ch = channelColor(value);
    if (!ch) return null;
    const rgb = N.color.parse(modifierFor(role, poles)(ch.css) || "");
    if (!rgb) return null;
    const sep = ch.comma ? ", " : " ";
    const tail = ch.alpha ? " / " + ch.alpha : "";
    if (ch.fn === "rgb") return [rgb.r, rgb.g, rgb.b].map((v) => Math.round(v)).join(sep) + tail;
    const hsl = N.color.rgbToHsl(rgb);
    const pct = (v) => Math.round(v * 1000) / 10 + "%";
    return [Math.round(hsl.h * 10) / 10, pct(hsl.s), pct(hsl.l)].join(sep) + tail;
  }

  // Three or more bare numbers (channels in a form we can't darken): their channel
  // copies just repeat the value, so a section's redefinition isn't overridden by a
  // darkened copy inherited from an ancestor's definition.
  function numericList(value) {
    const v = String(value).trim();
    if (v.length > 64) return false; // also keeps the pattern below linear
    return /^[-+\d.\s,%\/]*(?:deg)?[-+\d.\s,%\/]*$/i.test(v) && (v.match(/[\d.]+/g) || []).length >= 3;
  }

  // --- value transform: rewrite var() usages + modify literal colors ---

  function transformValue(value, cat, poles) {
    if (value == null || value === "") return null;
    let changed = false;
    const mark = () => { changed = true; };

    const role = roleName(cat);
    value = String(value).replace(CHANNEL_FN_RE, (match, fn, name, fallback) => {
      if (name.startsWith("--rain-dark")) return match;
      changed = true;
      return fn + "(var(" + channelName(role, name) + ", var(" + name + (fallback || "") + "))";
    });

    const { text, slots, originals } = extractVars(value, cat, poles, mark);

    // Shield url(...) contents from the color regexes — `url(white.png)` or
    // `fill: url(#abc)` must pass through byte-for-byte, not become rgb() soup.
    const masked = text.replace(URL_RE, (m) => {
      slots.push(m);
      originals.push(m);
      return OPEN + (slots.length - 1) + CLOSE;
    });

    const mod = modifierFor(cat, poles);
    const repl = (m) => { const r = mod(m); if (r) { changed = true; return r; } return m; };
    // rgb()/hsl() get a dedicated first pass so the ubiquitous Tailwind form
    // `rgb(255 255 255 / var(--tw-bg-opacity))` — whose masked var() alpha makes
    // color.parse fail, previously leaving the surface white AND pinned
    // !important — has its channels darkened with the alpha var() kept verbatim.
    const funcRepl = (m) => {
      const r = mod(m);
      if (r) { changed = true; return r; }
      const alt = modColorFuncAlpha(m, mod);
      if (alt) { changed = true; return alt; }
      return m;
    };
    // A color the engine can't compute (relative colors that set a channel, modern
    // functions of var()) is mapped by the page's own CSS instead: the author's
    // expression, with the author's variables, inside a relative color that applies
    // the role's lightness mapping. It's slotted so the passes below leave it alone.
    const mapInCSS = (whole) => {
      const original = whole.replace(SLOT_RE, (_, i) => originals[Number(i)]);
      const mapped = cssMap(original, cat, poles);
      if (!mapped) return whole;
      changed = true;
      slots.push(mapped);
      originals.push(original);
      return OPEN + (slots.length - 1) + CLOSE;
    };
    const colorFunctions = (text) => eachColorFunction(text, (name, whole, inner) => {
      // Mixes and light-dark() pairs: each color inside takes the role.
      if (name === "color-mix" || name === "light-dark") return name + "(" + colorFunctions(inner) + ")";
      const relative = /^\s*from\s/i.exec(inner);
      if (relative) {
        const [origin, rest] = firstToken(inner.slice(relative[0].length));
        if (/^currentcolor$/i.test(origin)) return whole; // already the element's (mapped) text color
        // Only the alpha changes (`oklch(from var(--x) l c h / 0.2)`): the origin's
        // own role copy carries the role. Any channel set (`5%` lightness) needs CSS.
        if (keepsChannels(name, rest)) return name + "(from " + colorFunctions(origin) + rest + ")";
        return mapInCSS(whole);
      }
      if (name.startsWith("rgb") || name.startsWith("hsl")) return funcRepl(whole);
      if (whole.indexOf(OPEN) !== -1) return mapInCSS(whole);
      return repl(whole);
    });
    let out = colorFunctions(masked).replace(HEX_RE, repl).replace(NAMED_RE, (_, prefix, name) => prefix + repl(name));

    out = out.replace(SLOT_RE, (_, i) => slots[Number(i)]);
    return changed ? out : null;
  }

  // Rescue an rgb()/hsl() whose ALPHA slot is a masked var() (Tailwind's
  // `rgb(R G B / var(--tw-bg-opacity))`). color.parse rejects the sentinel and
  // fails the whole value, so darken just the numeric channels and re-attach the
  // original alpha expression (restored from its slot later). Returns null when
  // this doesn't apply (channels themselves carry a var, non-rgb/hsl fn, etc.).
  function modColorFuncAlpha(match, mod) {
    const open = match.indexOf("(");
    if (open === -1) return null;
    const fn = match.slice(0, open).toLowerCase();
    if (fn !== "rgb" && fn !== "rgba" && fn !== "hsl" && fn !== "hsla") return null;
    const inner = match.slice(open + 1, -1);
    let channels, alphaExpr;
    const slash = inner.split("/");
    if (slash.length === 2) {
      channels = slash[0].trim();
      alphaExpr = slash[1].trim();
    } else {
      const parts = inner.split(",");
      if (parts.length !== 4) return null; // no isolable alpha slot
      channels = parts.slice(0, 3).join(",").trim();
      alphaExpr = parts[3].trim();
    }
    // Only rescue when the alpha is the masked/unparseable part and the channels
    // are clean literals — otherwise leave it to the normal (failed) path.
    if (alphaExpr.indexOf(OPEN) === -1) return null;
    if (channels.indexOf(OPEN) !== -1) return null;
    const base = fn.replace(/a$/, ""); // rgba->rgb, hsla->hsl
    const darkened = mod(base + "(" + channels + ")");
    if (!darkened) return null;
    const nums = darkened.match(/-?[\d.]+/g); // "rgb(30, 30, 30)" -> [30,30,30]
    if (!nums || nums.length < 3) return null;
    return "rgb(" + nums[0] + " " + nums[1] + " " + nums[2] + " / " + alphaExpr + ")";
  }

  // Replaces each top-level color function call (balanced parentheses) with
  // fn(name, whole, inner).
  function eachColorFunction(text, fn) {
    const re = new RegExp(COLOR_FN_SRC, "gi");
    let out = "", last = 0, m;
    while ((m = re.exec(text))) {
      const start = m.index + m[1].length, open = re.lastIndex - 1;
      let depth = 0, j = open;
      for (; j < text.length; j++) {
        if (text[j] === "(") depth++;
        else if (text[j] === ")" && --depth === 0) break;
      }
      if (j >= text.length) break; // unbalanced: leave the rest as written
      out += text.slice(last, start) + fn(m[2].toLowerCase(), text.slice(start, j + 1), text.slice(open + 1, j));
      last = j + 1;
      re.lastIndex = last;
    }
    return out + text.slice(last);
  }

  // The first space-separated token (a function call counts as one) and the rest.
  function firstToken(text) {
    let i = 0, depth = 0;
    while (i < text.length && /\s/.test(text[i])) i++;
    const start = i;
    for (; i < text.length; i++) {
      const ch = text[i];
      if (ch === "(") depth++;
      else if (ch === ")") depth--;
      else if (depth === 0 && /\s/.test(ch)) break;
    }
    return [text.slice(start, i), text.slice(i)];
  }

  // A relative color whose channels are the origin's own (`l c h`, `r g b`, or the
  // color() space's), so at most its alpha changes.
  const CHANNELS = { rgb: "r g b", rgba: "r g b", hsl: "h s l", hsla: "h s l", hwb: "h w b",
                     lab: "l a b", oklab: "l a b", lch: "l c h", oklch: "l c h" };
  function keepsChannels(name, rest) {
    const channels = rest.split("/")[0].trim().toLowerCase().split(/\s+/).join(" ");
    if (name === "color") return /^[a-z0-9-]+ (r g b|x y z)$/.test(channels);
    return CHANNELS[name] === channels;
  }

  // The role's mapping written as a relative color, for colors only the page can
  // resolve. It follows modify.js's dark-theme curves in HSL lightness (the channel
  // keywords are numbers, 0–100): text lands at the theme's ink lightness or at least
  // 55, surfaces at 40 or below toward the theme's background, borders between 50 and
  // 20. Hue is kept and saturation capped as there; the neutral-gray hue swap and the
  // accent luminance cap need branches CSS doesn't have. Light themes don't use it.
  let relativeColors = null;
  function cssMap(expr, cat, poles) {
    if (poles.theme.mode === "light") return null;
    if (relativeColors === null) {
      try { relativeColors = CSS.supports("color", "hsl(from red h min(s, 45) max(55, calc(80 - l * 0.5)) / alpha)"); }
      catch (e) { relativeColors = false; }
    }
    if (!relativeColors) return null;
    const n = (v) => Math.round(v * 1000) / 1000;
    const role = roleName(cat);
    let s = "s", l;
    if (role === "fg") {
      const ink = poles.fg.l * 100, k = (ink - 80) / 50;
      l = `max(55, ${k >= 0 ? "max" : "min"}(calc(${n(ink)} - l * ${n(k)}), calc(80 + (l - 50) * ${n(k)})))`;
      // Near-black text reads as neutral whatever its HSL saturation (a 5% oklch
      // near-black is "89% saturated" navy): below 10 lightness it takes the ink's
      // saturation, from 20 up its own, as Dark Reader treats dark text.
      s = `min(s, max(${n(poles.fg.s * 100)}, calc((l - 10) * 10)))`;
    } else if (role === "border") {
      s = "min(s, 30)";
      l = "calc(50 - l * 0.3)";
    } else {
      l = `min(calc(l * 0.8), calc(40 + (l - 50) * ${n((poles.bg.l * 100 - 40) / 50)}))`;
      s = `min(s, clamp(15, calc(15 + (${l} - 12) * 1.0714), 45))`;
    }
    return `hsl(from ${expr} h ${s} ${l} / alpha)`;
  }

  function extractVars(value, cat, poles, mark) {
    let out = "", i = 0;
    const slots = [], originals = [];
    while (i < value.length) {
      const idx = value.indexOf("var(", i);
      if (idx === -1) { out += value.slice(i); break; }
      out += value.slice(i, idx);
      let depth = 0, j = idx + 3;
      for (; j < value.length; j++) {
        const ch = value[j];
        if (ch === "(") depth++;
        else if (ch === ")") { depth--; if (depth === 0) break; }
      }
      const inner = value.slice(idx + 4, j);
      slots.push(transformVarExpr(inner, cat, poles, mark));
      originals.push("var(" + inner + ")");
      out += OPEN + (slots.length - 1) + CLOSE;
      i = j + 1;
    }
    return { text: out, slots, originals };
  }

  function transformVarExpr(inner, cat, poles, mark) {
    let depth = 0, comma = -1;
    for (let k = 0; k < inner.length; k++) {
      const c = inner[k];
      if (c === "(") depth++;
      else if (c === ")") depth--;
      else if (c === "," && depth === 0) { comma = k; break; }
    }
    const name = (comma === -1 ? inner : inner.slice(0, comma)).trim();
    const fallback = comma === -1 ? null : inner.slice(comma + 1).trim();

    if (!name.startsWith("--") || name.startsWith("--rain-dark")) {
      return "var(" + inner + ")";
    }
    mark();
    const nv = overrideName(roleName(cat), name);
    let fb;
    if (fallback != null) {
      const t = transformValue(fallback, cat, poles);
      fb = t != null ? t : fallback;
    } else {
      fb = "var(" + name + ")"; // safety net: original variable
    }
    return "var(" + nv + ", " + fb + ")";
  }

  // --- variable definition collection + override emission ---

  function isColorish(value) {
    if (!value) return false;
    if (COLORISH_RE.test(value)) return true;
    NAMED_RE.lastIndex = 0;
    if (NAMED_RE.test(value)) return true;
    return !!N.color.parse(value.trim());
  }

  // Walks rules and appends {sel, name, value, cond} for each color-bearing var.
  // `cond` is the at-rule preludes around the definition: a high-contrast or print
  // branch's copies used to merge into the unconditional ones and win.
  function collect(rules, store, cond) {
    cond = cond || "";
    for (const rule of rules) {
      try {
        if (rule.style && rule.selectorText) {
          const s = rule.style;
          for (let i = 0; i < s.length; i++) {
            const prop = s.item(i);
            if (prop.startsWith("--") && !prop.startsWith("--rain-dark")) {
              const value = s.getPropertyValue(prop).trim();
              if (numericList(value)) channelNames.add(prop);
              if (isColorish(value) || numericList(value)) {
                store.push({ sel: rule.selectorText, name: prop, value, cond });
              }
            }
          }
        } else if (rule.styleSheet) {
          // @import — recurse into the imported sheet (cross-origin access
          // throws and is skipped; css.js fetches those via the background).
          const media = rule.media && rule.media.mediaText;
          collect(rule.styleSheet.cssRules, store, media ? cond + "@media " + media + "{" : cond);
        } else if (rule.cssRules) {
          // Any grouping rule: @media, @supports, @container, @layer, ...
          // (the old media/conditionText gate skipped @layer blocks, losing
          // every custom property Tailwind v4-era sites define inside them).
          // Layers add no condition: like css.js, their copies are hoisted out.
          collect(rule.cssRules, store, cond + prelude(rule));
        }
      } catch (e) {}
    }
  }

  function prelude(rule) {
    const ctor = (rule.constructor && rule.constructor.name) || "";
    if (ctor === "CSSMediaRule" || rule.type === 4) return "@media " + ((rule.media && rule.media.mediaText) || "all") + "{";
    if (ctor === "CSSSupportsRule" || rule.type === 12) return "@supports " + rule.conditionText + "{";
    if (ctor === "CSSContainerRule") return "@container " + rule.conditionText + "{";
    return "";
  }

  // Prepare each definition once per stylesheet. Root assembly still merges by
  // selector/name in the original order, including last-definition wins.
  function prepareOverrides(store, poles) {
    return store.map(def => ({ sel: def.sel, name: def.name, cond: def.cond, decls: declsFor(def.name, def.value, poles) }));
  }

  // One definition's override declarations: channel copies for bare channels,
  // otherwise the three role copies of a color.
  function declsFor(name, value, poles) {
    let decls = "";
    for (const [prop, out] of overridePairs(name, value, poles) || []) decls += prop + ":" + out + ";";
    return decls;
  }

  function overridePairs(name, value, poles) {
    const roles = ["bg", "fg", "border"];
    if (numericList(value)) {
      return roles.map((role) => [channelName(role, name), channelValue(value, role, poles) || value]);
    }
    if (!isColorish(value)) return null;
    const pairs = roles.map((role) => {
      const t = transformValue(value, role, poles);
      return [overrideName(role, name), t != null ? t : value];
    });
    // An alias of a channel variable (`--fg: var(--base-rgb)`) passes the channel
    // copies along too, and becomes one itself for aliases of it.
    const alias = ALIAS_RE.exec(String(value).trim());
    if (alias && channelNames.has(alias[1])) {
      channelNames.add(name);
      for (const role of roles) pairs.push([channelName(role, name), "var(" + channelName(role, alias[1]) + ", " + value.trim() + ")"]);
    }
    return pairs;
  }

  function buildOverrides(store, poles) {
    if (!store.length) return "";
    // Group by condition and selector; last definition of a name within a group wins.
    const bySel = new Map();
    for (const def of store) {
      const key = (def.cond || "") + "\u0000" + def.sel;
      if (!bySel.has(key)) bySel.set(key, new Map());
      bySel.get(key).set(def.name, def);
    }
    let css = "";
    for (const [key, vars] of bySel) {
      const [cond, sel] = key.split("\u0000");
      let decls = "";
      for (const [name, def] of vars) {
        decls += def.decls != null ? def.decls : declsFor(name, def.value, poles);
      }
      if (decls) css += cond + sel + "{" + decls + "}" + "}".repeat((cond.match(/\{/g) || []).length) + "\n";
    }
    return css;
  }

  // The three role copies for one custom property defined outside a style sheet
  // (an inline style="--x: …"), or null when the value isn't a color. Without
  // them a rewritten `var(--rain-dark-bg--x, var(--x))` falls back to the light
  // original while the text above it is lightened.
  function inlineOverrides(name, value, poles) {
    if (!name.startsWith("--") || name.startsWith("--rain-dark")) return null;
    // Inline values can change every frame (`--progress: 0.53`, `--pos: 12px 40px`):
    // only forms a pattern recognizes count, never the canvas parse.
    const v = String(value).trim();
    if (/^-?[\d.]+[a-z%]*$/i.test(v)) return null;
    NAMED_RE.lastIndex = 0;
    const channels = numericList(v);
    if (!channels && !COLORISH_RE.test(v) && !NAMED_RE.test(v)) return null;
    if (channels) channelNames.add(name);
    return overridePairs(name, value, poles);
  }

  N.variables = { transformValue, collect, prepareOverrides, buildOverrides, inlineOverrides };
})();
