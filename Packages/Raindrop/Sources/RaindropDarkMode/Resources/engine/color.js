// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Derived from the Moonflower dark mode engine by the same author.
// Rain dark mode — color parsing & color-space conversion.
// Attaches to a shared global so the other engine files (loaded after this one
// in the same content-script world) can use it.
(function () {
  "use strict";
  const N = (window.__rainDark = window.__rainDark || {});

  // A single offscreen canvas context normalizes ANY valid CSS color string
  // (named colors, hsl(), rgb(), hex, etc.) into a canonical form.
  let ctx = null, ctxTried = false;
  function getCtx() {
    if (!ctxTried) {
      ctxTried = true;
      try {
        // createElementNS: in XML/SVG documents a bare createElement("canvas")
        // yields a null-namespace element with no getContext, which would
        // throw on the first named-color parse and abort engine startup.
        const c = document.createElementNS("http://www.w3.org/1999/xhtml", "canvas");
        c.width = c.height = 1;
        ctx = c.getContext ? c.getContext("2d", { willReadFrequently: false }) : null;
      } catch (e) {
        ctx = null;
      }
    }
    return ctx;
  }

  const parseCache = new Map();

  // Returns {r,g,b,a} (0-255, a 0-1) or null if not a parseable color.
  // Passthrough keywords (inherit, transparent, currentColor, ...) return null
  // so callers can leave them untouched.
  const PASSTHROUGH = new Set([
    "inherit", "initial", "unset", "revert", "auto", "none",
    "currentcolor", "transparent",
  ]);

  function parse(input) {
    if (input == null) return null;
    const str = String(input).trim();
    if (str === "") return null;
    // Reject anything carrying variables.js's private-use masking sentinels
    // (U+E000/U+E001): it's a masked var() expression, not a real color, and
    // "parsing" it would drop the var() when the match gets replaced.
    if (str.indexOf("\uE000") !== -1 || str.indexOf("\uE001") !== -1) return null;
    const low = str.toLowerCase();
    if (PASSTHROUGH.has(low)) return null;
    // These resolve against the element (its text color, its color-scheme); a
    // detached canvas would answer for itself, not for the page.
    if (low.indexOf("currentcolor") !== -1 || low.indexOf("light-dark(") !== -1) return null;
    if (parseCache.has(low)) return parseCache.get(low);

    let result = parseFast(low);
    if (!result) result = parseViaCanvas(str);
    parseCache.set(low, result);
    return result;
  }

  function parseFast(s) {
    // #rgb / #rgba / #rrggbb / #rrggbbaa
    if (s[0] === "#") {
      const h = s.slice(1);
      if (h.length === 3 || h.length === 4) {
        const r = parseInt(h[0] + h[0], 16);
        const g = parseInt(h[1] + h[1], 16);
        const b = parseInt(h[2] + h[2], 16);
        const a = h.length === 4 ? parseInt(h[3] + h[3], 16) / 255 : 1;
        return ok(r, g, b, a);
      }
      if (h.length === 6 || h.length === 8) {
        const r = parseInt(h.slice(0, 2), 16);
        const g = parseInt(h.slice(2, 4), 16);
        const b = parseInt(h.slice(4, 6), 16);
        const a = h.length === 8 ? parseInt(h.slice(6, 8), 16) / 255 : 1;
        return ok(r, g, b, a);
      }
      return null;
    }
    const rgb = s.match(/^rgba?\(([^)]+)\)$/);
    if (rgb) {
      const parts = rgb[1].split(/[\s,/]+/).filter(Boolean);
      if (parts.length >= 3) {
        const r = chan(parts[0]);
        const g = chan(parts[1]);
        const b = chan(parts[2]);
        const a = parts[3] != null ? alpha(parts[3]) : 1;
        // a == null means the alpha slot didn't parse (e.g. a masked var()
        // expression): fail the whole parse so callers leave the value alone.
        if (r != null && g != null && b != null && a != null) return ok(r, g, b, a);
      }
      return null;
    }
    return null; // hsl / named handled by canvas
  }

  function chan(v) {
    if (v.endsWith("%")) return Math.round((parseFloat(v) / 100) * 255);
    const n = parseFloat(v);
    return isNaN(n) ? null : n;
  }
  function alpha(v) {
    const n = parseFloat(v);
    if (isNaN(n)) return null; // unparseable alpha must fail, never default to 1
    return v.endsWith("%") ? n / 100 : n;
  }

  function parseViaCanvas(str) {
    const c = getCtx();
    if (!c) return null; // no 2D context available (e.g. XML document)
    // Detect invalid input: it leaves fillStyle unchanged from the sentinel.
    c.fillStyle = "#000000";
    c.fillStyle = str;
    const a = c.fillStyle;
    c.fillStyle = "#ffffff";
    c.fillStyle = str;
    const b = c.fillStyle;
    if (a !== b) return null; // unstable -> invalid
    return parseFast(a.toLowerCase()) || parseViaPixel(str);
  }

  // Modern color syntax (oklch(), lab(), color(srgb …), hwb(), relative colors
  // without var()) is valid but serializes in its own space, which parseFast
  // can't read, so those colors were never darkened. Paint one pixel and read it
  // back in sRGB. parse() caches results, so each distinct value paints once.
  let pixel = null, pixelTried = false;
  function parseViaPixel(str) {
    if (!pixelTried) {
      pixelTried = true;
      try {
        const c = document.createElementNS("http://www.w3.org/1999/xhtml", "canvas");
        c.width = c.height = 1;
        pixel = c.getContext ? c.getContext("2d", { willReadFrequently: true }) : null;
      } catch (e) {
        pixel = null;
      }
    }
    if (!pixel) return null;
    try {
      // A value the canvas rejects leaves fillStyle unchanged; two sentinels tell it apart.
      pixel.fillStyle = "#000"; pixel.fillStyle = str;
      const first = pixel.fillStyle;
      pixel.fillStyle = "#fff"; pixel.fillStyle = str;
      if (pixel.fillStyle !== first) return null;
      pixel.clearRect(0, 0, 1, 1);
      pixel.fillRect(0, 0, 1, 1);
      const d = pixel.getImageData(0, 0, 1, 1).data;
      return ok(d[0], d[1], d[2], d[3] / 255);
    } catch (e) {
      return null;
    }
  }

  function ok(r, g, b, a) {
    return {
      r: clamp255(r),
      g: clamp255(g),
      b: clamp255(b),
      a: a == null ? 1 : Math.max(0, Math.min(1, a)),
    };
  }
  const clamp255 = (n) => Math.max(0, Math.min(255, Math.round(n)));

  function toString(c) {
    const r = clamp255(c.r), g = clamp255(c.g), b = clamp255(c.b);
    if (c.a >= 1) {
      return `rgb(${r}, ${g}, ${b})`;
    }
    return `rgba(${r}, ${g}, ${b}, ${round3(c.a)})`;
  }
  const round3 = (n) => Math.round(n * 1000) / 1000;

  // ---- HSL conversion (h 0-360, s/l 0-1) ----
  function rgbToHsl({ r, g, b, a }) {
    const rr = r / 255, gg = g / 255, bb = b / 255;
    const max = Math.max(rr, gg, bb), min = Math.min(rr, gg, bb);
    let h = 0, s = 0;
    const l = (max + min) / 2;
    const d = max - min;
    if (d !== 0) {
      s = l > 0.5 ? d / (2 - max - min) : d / (max + min);
      switch (max) {
        case rr: h = (gg - bb) / d + (gg < bb ? 6 : 0); break;
        case gg: h = (bb - rr) / d + 2; break;
        default: h = (rr - gg) / d + 4; break;
      }
      h *= 60;
    }
    return { h, s, l, a };
  }

  function hslToRgb({ h, s, l, a }) {
    h = ((h % 360) + 360) % 360;
    let r, g, b;
    if (s === 0) {
      r = g = b = l;
    } else {
      const q = l < 0.5 ? l * (1 + s) : l + s - l * s;
      const p = 2 * l - q;
      const hk = h / 360;
      r = hue2rgb(p, q, hk + 1 / 3);
      g = hue2rgb(p, q, hk);
      b = hue2rgb(p, q, hk - 1 / 3);
    }
    return ok(r * 255, g * 255, b * 255, a == null ? 1 : a);
  }
  function hue2rgb(p, q, t) {
    if (t < 0) t += 1;
    if (t > 1) t -= 1;
    if (t < 1 / 6) return p + (q - p) * 6 * t;
    if (t < 1 / 2) return q;
    if (t < 2 / 3) return p + (q - p) * (2 / 3 - t) * 6;
    return p;
  }

  N.color = { parse, toString, rgbToHsl, hslToRgb };
})();
