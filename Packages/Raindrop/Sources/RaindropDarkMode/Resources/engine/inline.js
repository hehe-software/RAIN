// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Derived from the Moonflower dark mode engine by the same author.
// Rain dark mode — inline style ("style=…") handling.
// Inline styles can't be reached from a stylesheet, so for each color-bearing
// inline property we set a custom property + a marker attribute, backed by a
// global rule:  [data-rain-dark-inline-color]{ color: var(--rain-dark-inline-color)!important }
// This never clobbers the author's value, so we can recompute idempotently.
(function () {
  "use strict";
  const N = (window.__rainDark = window.__rainDark || {});

  // prop -> { cat: bg|fg|border|shadow, multi: bool }
  const PROPS = {
    "background-color": { cat: "bg", multi: false },
    "background": { cat: "bg", multi: true },
    "color": { cat: "fg", multi: false },
    "fill": { cat: "fg", multi: false },
    "stroke": { cat: "fg", multi: false },
    "caret-color": { cat: "fg", multi: false },
    "text-decoration-color": { cat: "fg", multi: false },
    "border-color": { cat: "border", multi: false },
    "border-top-color": { cat: "border", multi: false },
    "border-right-color": { cat: "border", multi: false },
    "border-bottom-color": { cat: "border", multi: false },
    "border-left-color": { cat: "border", multi: false },
    "outline-color": { cat: "border", multi: false },
    "box-shadow": { cat: "shadow", multi: true },
    "text-shadow": { cat: "shadow", multi: true },
  };

  let seen = new WeakMap(); // element -> author signature (reset on each start)
  // Elements whose style attribute the engine created (a legacy `bgcolor`, `text` or
  // `<font color>` with no style of its own): it goes again once it's empty.
  const addedStyle = new WeakSet();
  function dropAddedStyle(el) {
    if (!addedStyle.has(el)) return;
    if (el.getAttribute("style") === "") el.removeAttribute("style");
    if (!el.hasAttribute("style")) addedStyle.delete(el);
  }
  let poles = null;
  let advanced = null;
  let observer = null;
  let ignoreSel = ""; // per-site fix: elements whose inline styles we must not touch

  // Validate each selector individually (an invalid one would poison the joined
  // list) and join for a single cheap el.matches() per element.
  function setIgnores(list) {
    const ok = [];
    if (Array.isArray(list)) {
      for (const s of list) {
        try { document.documentElement.matches(s); ok.push(s); } catch (e) {}
      }
    }
    ignoreSel = ok.join(",");
  }

  function isIgnored(el) {
    if (!ignoreSel || !el.matches) return false;
    try { return el.matches(ignoreSel); } catch (e) { return false; }
  }

  function baseRules() {
    return Object.keys(PROPS)
      .map((prop) => {
        const a = "[data-rain-dark-inline-" + prop + "]";
        // Repeat the attribute selector to raise specificity so author rules
        // that target [style] (e.g. `button[style]`) don't win.
        return `${a}${a}${a}{ ${prop}: var(--rain-dark-inline-${prop}) !important; }`;
      })
      .join("\n");
  }

  // Legacy presentational color attributes (old-style sites, e.g. Hacker News)
  // -> treated like the matching inline property. `only` restricts the attr to
  // one tag: `text` is only a color attribute on <body>; custom elements often
  // carry unrelated text="…" attributes and must not get colors from them.
  const ATTRS = {
    bgcolor: { prop: "background-color", cat: "bg" },
    text: { prop: "color", cat: "fg", only: "BODY" },
    // <font color="#000">: black text stayed black on the darkened page.
    color: { prop: "color", cat: "fg", only: "FONT" },
  };

  function attrValue(el, a) {
    const m = ATTRS[a];
    if (m.only && el.tagName !== m.only) return null;
    return el.getAttribute ? el.getAttribute(a) : null;
  }

  // Custom properties the author defines inline, as name/value pairs.
  const VARS_ATTR = "data-rain-dark-inline-vars";
  function authorVars(style) {
    const vars = [];
    for (let i = 0; i < style.length; i++) {
      const name = style.item(i);
      if (name.startsWith("--") && !name.startsWith("--rain-dark")) vars.push([name, style.getPropertyValue(name).trim()]);
    }
    return vars;
  }

  // WebKit may re-space a custom property's value when it serializes it; compare
  // without whitespace so an unchanged copy is never rewritten (a rewrite is a
  // style mutation, which would bring us straight back here).
  const same = (a, b) => a.replace(/\s+/g, "") === b.replace(/\s+/g, "");

  // Our properties are all still there: each marked inline property's value and
  // each wanted variable copy.
  function intact(el, wanted) {
    const style = el.style;
    for (const prop in PROPS) {
      if (el.hasAttribute("data-rain-dark-inline-" + prop) && !style.getPropertyValue("--rain-dark-inline-" + prop)) return false;
    }
    for (const [copy, out] of wanted) if (!same(style.getPropertyValue(copy), out)) return false;
    return true;
  }

  // Make the element's variable copies exactly `wanted`, touching only what changed.
  function syncVars(el, wanted) {
    const style = el.style, stale = [];
    for (let i = 0; i < style.length; i++) {
      const name = style.item(i);
      if (/^--rain-dark-(bg|fg|border)(-ch)?--/.test(name) && !wanted.has(name)) stale.push(name);
    }
    for (const name of stale) style.removeProperty(name);
    for (const [copy, out] of wanted) if (!same(style.getPropertyValue(copy), out)) style.setProperty(copy, out);
    if (wanted.size && !el.hasAttribute(VARS_ATTR)) el.setAttribute(VARS_ATTR, "");
    else if (!wanted.size && el.hasAttribute(VARS_ATTR)) el.removeAttribute(VARS_ATTR);
  }

  // A page that rewrites the style attribute whenever it changes (an editor, a
  // sanitizer) would trade repairs with us forever: at most 10 a second each.
  let repairs = new WeakMap();
  function mayRepair(el) {
    const now = Date.now(), r = repairs.get(el);
    if (!r || now - r[1] > 1000) { repairs.set(el, [1, now]); return true; }
    return ++r[0] <= 10;
  }

  // Drop the role copies we set for inline custom properties (the marker may be
  // gone: a DOM morph can strip it).
  function clearVars(el) {
    if (!el.style) return;
    const style = el.style, ours = [];
    for (let i = 0; i < style.length; i++) {
      const name = style.item(i);
      if (/^--rain-dark-(bg|fg|border)(-ch)?--/.test(name)) ours.push(name);
    }
    for (const name of ours) style.removeProperty(name);
    el.removeAttribute(VARS_ATTR);
  }

  // Remove everything we applied to one element (fix-ignored or teardown).
  function clearElement(el) {
    for (const prop in PROPS) {
      const attr = "data-rain-dark-inline-" + prop;
      if (el.hasAttribute && el.hasAttribute(attr)) {
        el.removeAttribute(attr);
        el.style.removeProperty("--rain-dark-inline-" + prop);
      }
    }
    clearVars(el);
    dropAddedStyle(el);
    seen.delete(el);
  }

  function processElement(el) {
    if (!el.style || el.nodeType !== 1) return;
    // Per-site fix: leave this element's inline styles alone (and revert
    // anything a previous pass already applied to it).
    if (isIgnored(el)) { clearElement(el); return; }
    const style = el.style;
    // Build a signature from the author's color props + legacy attrs.
    let sig = "";
    for (const prop in PROPS) {
      const v = style.getPropertyValue(prop);
      if (v) sig += prop + ":" + v + ";";
    }
    for (const a in ATTRS) {
      const v = attrValue(el, a);
      if (v) sig += "@" + a + ":" + v + ";";
    }
    // Inline custom properties get the same copies a style sheet's do. Only the
    // ones that yield copies count, so a script writing `--progress` every frame
    // doesn't rewrite them.
    const wanted = new Map();
    for (const [name, value] of authorVars(style)) {
      const copies = N.variables.inlineOverrides(name, value, poles);
      if (!copies) continue;
      sig += name + ":" + value + ";";
      for (const [copy, out] of copies) wanted.set(copy, out);
    }
    // A rewrite of the style attribute with the same author values (cssText,
    // setAttribute) drops our properties without changing the signature.
    if (seen.get(el) === sig && (intact(el, wanted) || !mayRepair(el))) return;
    seen.set(el, sig);
    syncVars(el, wanted);

    const setVar = (prop, cat, author) => {
      const attr = "data-rain-dark-inline-" + prop;
      const clear = () => {
        if (el.hasAttribute(attr)) {
          el.removeAttribute(attr);
          style.removeProperty("--rain-dark-inline-" + prop);
          dropAddedStyle(el);
        }
      };
      if (!author) { clear(); return; }
      // transformValue handles single colors, multi-color values and var().
      const out = N.css.rewriteValue(author, cat, poles);
      if (out && out !== author) {
        if (!el.hasAttribute("style")) addedStyle.add(el);
        style.setProperty("--rain-dark-inline-" + prop, out);
        if (!el.hasAttribute(attr)) el.setAttribute(attr, "");
      } else {
        // Rewrite declined (passthrough value like transparent/currentColor/
        // inherit/unset) → the author's new value must win, not a stale
        // transformed color kept alive by the !important backing rule.
        clear();
      }
    };

    for (const prop in PROPS) {
      setVar(prop, PROPS[prop].cat, style.getPropertyValue(prop));
    }
    // Legacy attrs only fill in when the inline style didn't already set them.
    for (const a in ATTRS) {
      const m = ATTRS[a];
      const v = attrValue(el, a);
      if (v && !style.getPropertyValue(m.prop)) setVar(m.prop, m.cat, v);
    }
  }

  const WALK_SEL = "[style],[bgcolor],body[text],font[color]"; // `text` is body-only

  // SVG presentation attributes (fill="#000", stroke="#101214") are below every style
  // rule, so the dynamic sheet never sees them: a black chevron stayed black on a
  // darkened header. Only ink is changed: a neutral or very dark colour, as stroke, as
  // the fill of text, or as the fill of a small shape (an icon, a wordmark; a shape in
  // a <symbol> has no box and counts as small). Brand colours, white glyphs, large dark
  // shapes and icons that already carry a light part (a dark disc behind a white glyph)
  // stay as drawn. The override is a :where() rule without !important in the engine's
  // svg sheet: above the attribute, below any page rule and the dynamic sheet.
  const SVG_NS = "http://www.w3.org/2000/svg";
  const SVG_SEL = "svg[fill],svg [fill],svg[stroke],svg [stroke]";
  const SVG_TEXT = /^(text|tspan|textPath)$/;
  const SVG_SMALL = 32;
  let svgSheet = null;           // the engine's svg <style>
  let svgKeys = new Map();       // override color -> key
  let svgSeen = new WeakMap();   // element -> attribute signature
  let svgSmall = new WeakMap();  // element -> fits an icon box (read once)
  let svgBadge = new WeakMap();  // icon unit -> already has a light part
  let svgFlush = false;

  function luminance(c) {
    const lin = (v) => { v /= 255; return v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4); };
    return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b);
  }
  function svgColor(value) {
    const v = (value || "").trim().toLowerCase();
    if (!v || v === "none" || v === "currentcolor" || v === "inherit" || v === "transparent" ||
        v.startsWith("url(") || v.startsWith("var(") || v.startsWith("context-")) return null;
    const c = N.color.parse(v);
    if (!c || c.a === 0) return null;
    const hsl = N.color.rgbToHsl(c);
    hsl.y = luminance(c);
    return hsl;
  }
  const isInk = (hsl) => !!hsl && (hsl.l < 0.2 || (hsl.s < 0.16 && hsl.l < 0.45));
  // Light by luminance, not HSL lightness: a pure yellow node behind a black label is light.
  const isLight = (hsl) => !!hsl && hsl.y >= 0.4;
  // Shapes that are never painted as they are: masks, clip paths and pattern tiles.
  const unpainted = (el) => !!(el.closest && el.closest("mask, clipPath, pattern"));

  // The icon an element belongs to: its <symbol> in a sprite, else its outermost <svg>.
  function svgUnit(el) {
    const symbol = el.closest && el.closest("symbol");
    if (symbol) return symbol;
    let root = el.tagName === "svg" ? el : el.ownerSVGElement || el;
    while (root.ownerSVGElement) root = root.ownerSVGElement;
    return root;
  }
  // An icon with a light part (a white glyph on a dark disc) or a raster image inside
  // (a map under drawn routes) reads already; it stays as drawn.
  function hasLightPart(unit) {
    if (svgBadge.has(unit)) return svgBadge.get(unit);
    let light = !!unit.querySelector("image, foreignObject");
    const parts = [unit].concat(Array.from(unit.querySelectorAll("[fill],[stroke]")));
    for (const part of parts) {
      if (light) break;
      if (unpainted(part)) continue;
      if (isLight(svgColor(part.getAttribute("fill"))) || isLight(svgColor(part.getAttribute("stroke")))) light = true;
    }
    svgBadge.set(unit, light);
    return light;
  }

  // At most 64 override colors: a script tweening a fill through dark shades would
  // otherwise rewrite the sheet on every frame.
  function svgRule(prop, color) {
    let key = svgKeys.get(prop + color);
    if (key === undefined) {
      if (svgKeys.size >= 64) return null;
      key = String(svgKeys.size);
      svgKeys.set(prop + color, key);
      if (!svgFlush) {
        svgFlush = true;
        queueMicrotask(() => {
          svgFlush = false;
          if (!svgSheet) return;
          let css = "";
          for (const [k, v] of svgKeys) {
            const prop = k.startsWith("fill") ? "fill" : "stroke";
            css += `:where([data-rain-dark-svg-${prop}="${v}"]) { ${prop}: ${k.slice(prop.length)}; }\n`;
          }
          svgSheet.textContent = css;
        });
      }
    }
    return key;
  }

  function clearSvg(el) {
    el.removeAttribute("data-rain-dark-svg-fill");
    el.removeAttribute("data-rain-dark-svg-stroke");
    svgSeen.delete(el);
    svgWant.delete(el);
  }
  // The markers each element should carry, so a DOM morph that strips them is repaired.
  let svgWant = new WeakMap();

  // Reads (boxes) for the whole batch first, then writes, so a page of icons costs one
  // layout, not one per icon.
  function processSvg(list) {
    const todo = [];
    for (const el of list) {
      if (el.namespaceURI !== SVG_NS || !el.getAttribute) continue;
      if (isIgnored(el)) { clearSvg(el); continue; }
      const fill = el.getAttribute("fill"), stroke = el.getAttribute("stroke");
      const sig = (fill || "") + "|" + (stroke || "");
      if (svgSeen.get(el) === sig) continue;
      svgSeen.set(el, sig);
      const f = svgColor(fill), s = svgColor(stroke);
      const unit = svgUnit(el);
      // A light part arriving later turns the icon's earlier ink decisions around.
      if ((isLight(f) || isLight(s)) && svgBadge.get(unit) === false && !unpainted(el)) {
        svgBadge.set(unit, true);
        for (const marked of unit.querySelectorAll("[data-rain-dark-svg-fill],[data-rain-dark-svg-stroke]")) clearSvg(marked);
      }
      if ((!isInk(f) && !isInk(s)) || unpainted(el)) { clearSvg(el); svgSeen.set(el, sig); continue; }
      todo.push({ el, fill, stroke, f, s, unit });
    }
    for (const t of todo) {
      t.badge = hasLightPart(t.unit);
      t.small = isInk(t.f) && !t.badge ? fillIsSmall(t.el, t.unit) : false;
      if (t.small === null) svgSeen.delete(t.el); // size unknown yet: decide again later
    }
    for (const t of todo) {
      const el = t.el;
      const fillInk = !t.badge && isInk(t.f) && t.small === true;
      const strokeInk = !t.badge && isInk(t.s);
      const set = (prop, on, value) => {
        const attr = "data-rain-dark-svg-" + prop;
        const out = on ? N.modify.fg(value, poles) : null;
        const key = out ? svgRule(prop, out) : null;
        if (key !== null) {
          if (el.getAttribute(attr) !== key) el.setAttribute(attr, key);
        } else if (el.hasAttribute(attr)) {
          el.removeAttribute(attr);
        }
        return key;
      };
      const want = { fill: set("fill", fillInk, t.fill), stroke: set("stroke", strokeInk, t.stroke) };
      if (want.fill !== null || want.stroke !== null) svgWant.set(el, want); else svgWant.delete(el);
    }
  }

  // Is a filled shape icon-sized? Text and sprite glyphs (<symbol>, drawn through <use>)
  // are; so is anything in an outermost <svg> declared at most 32 tall. Otherwise its box
  // decides, read only after load (before its style sheet arrives an <svg> without size
  // attributes is 300×150) and cached. A shape with no box (a closed menu) stays as drawn.
  let svgWaiting = null;
  function fillIsSmall(el, unit) {
    if (SVG_TEXT.test(el.tagName) || unit.tagName === "symbol") return true;
    let root = el;
    while (root.ownerSVGElement) root = root.ownerSVGElement;
    const declared = parseFloat(root.getAttribute("height"));
    if (declared > 0 && declared <= SVG_SMALL) return true;
    if (svgSmall.has(el)) return svgSmall.get(el);
    if (document.readyState !== "complete") {
      if (!svgWaiting) {
        svgWaiting = [];
        // After the load event, not in it (a chart's thousand bars shouldn't hold it up),
        // or after 5 s on a page whose load never fires.
        const run = () => {
          if (!svgWaiting) return;
          const list = svgWaiting; svgWaiting = null;
          if (observer) processSvg(list);
        };
        window.addEventListener("load", () => setTimeout(run, 0), { once: true });
        setTimeout(run, 5000);
      }
      svgWaiting.push(el);
      return null;
    }
    const box = el.getBoundingClientRect();
    if (!box.width && !box.height) { watchSize(root); return null; }
    svgSmall.set(el, box.height <= SVG_SMALL);
    return box.height <= SVG_SMALL;
  }

  // A shape with no box yet (a closed menu): decide once its <svg> gets a size.
  let sizeObserver = null;
  function watchSize(root) {
    if (typeof ResizeObserver !== "function") return;
    if (!sizeObserver) {
      sizeObserver = new ResizeObserver((entries) => {
        const list = [];
        for (const entry of entries) {
          if (!entry.contentRect.width && !entry.contentRect.height) continue;
          sizeObserver.unobserve(entry.target);
          list.push(entry.target, ...entry.target.querySelectorAll("[fill]"));
        }
        if (list.length && observer) processSvg(list);
      });
    }
    sizeObserver.observe(root);
  }

  function walkSvg(root) {
    if (!root.querySelectorAll) return;
    const list = Array.from(root.querySelectorAll(SVG_SEL));
    if (root.nodeType === 1 && root.matches && root.matches(SVG_SEL)) list.unshift(root);
    if (list.length) processSvg(list);
  }

  function walk(root) {
    if (root.nodeType === 1 && root.matches && root.matches(WALK_SEL)) {
      processElement(root);
    }
    const styled = root.querySelectorAll ? root.querySelectorAll(WALK_SEL) : [];
    for (const el of styled) processElement(el);
  }

  function start(p, adv, ignore, sheet) {
    poles = p;
    advanced = adv;
    setIgnores(ignore);
    seen = new WeakMap(); // recompute all inline styles for the (possibly new) theme
    svgSheet = sheet || null;
    svgKeys = new Map(); svgSeen = new WeakMap(); // new theme, new override colors
    if (observer) observer.disconnect();
    if (document.documentElement) { walk(document.documentElement); walkSvg(document.documentElement); }

    observer = new MutationObserver((records) => {
      const svg = [];
      for (const rec of records) {
        if (rec.type === "attributes" && rec.target.nodeType === 1) {
          if (rec.attributeName === "fill" || rec.attributeName === "stroke") {
            if (rec.target.namespaceURI === SVG_NS) svg.push(rec.target);
            continue;
          }
          if (rec.attributeName.startsWith("data-rain-dark-svg-")) {
            // A DOM morph that drops our marker: put it back (rate-limited like inline repairs).
            const el = rec.target, want = svgWant.get(el), prop = rec.attributeName.slice(19);
            if (want && want[prop] !== undefined && el.getAttribute(rec.attributeName) !== want[prop] && mayRepair(el)) {
              if (want[prop] === null) el.removeAttribute(rec.attributeName); else el.setAttribute(rec.attributeName, want[prop]);
            }
            continue;
          }
          // `text` only means color on <body>; ignore it elsewhere (custom
          // elements churn unrelated text="…" attributes).
          if (rec.attributeName === "text" && rec.target.tagName !== "BODY") continue;
          if (rec.attributeName === "color" && rec.target.tagName !== "FONT") continue;
          processElement(rec.target);
        } else if (rec.type === "childList") {
          for (const node of rec.addedNodes) {
            if (node.nodeType !== 1) continue;
            walk(node);
            if (node.namespaceURI === SVG_NS && node.matches(SVG_SEL)) svg.push(node);
            if (node.querySelectorAll) for (const el of node.querySelectorAll(SVG_SEL)) svg.push(el);
          }
        }
      }
      if (svg.length) processSvg(svg);
    });
    observer.observe(document.documentElement, {
      subtree: true,
      childList: true,
      attributes: true,
      attributeFilter: ["style", "bgcolor", "text", "color", "fill", "stroke", "data-rain-dark-svg-fill", "data-rain-dark-svg-stroke"],
    });
  }

  // Strip every marker attribute + custom property we set, so a disabled page
  // serializes exactly as the author wrote it (React hydration, editors).
  function cleanup() {
    for (const prop in PROPS) {
      const attr = "data-rain-dark-inline-" + prop;
      document.querySelectorAll("[" + attr + "]").forEach((el) => {
        el.removeAttribute(attr);
        el.style.removeProperty("--rain-dark-inline-" + prop);
        dropAddedStyle(el);
      });
    }
    document.querySelectorAll("[" + VARS_ATTR + "], [style*='--rain-dark-']").forEach(clearVars);
    document.querySelectorAll("[data-rain-dark-svg-fill],[data-rain-dark-svg-stroke]").forEach(clearSvg);
    seen = new WeakMap();
    svgKeys = new Map(); svgSeen = new WeakMap(); svgSmall = new WeakMap(); svgBadge = new WeakMap(); svgWaiting = null;
    svgWant = new WeakMap();
  }

  function stop() {
    if (observer) observer.disconnect();
    observer = null;
    if (sizeObserver) { sizeObserver.disconnect(); sizeObserver = null; }
  }

  N.inline = { baseRules, start, stop, cleanup };
})();
