// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Derived from the Moonflower dark mode engine by the same author.
// Rain dark mode — role-based color modification (the darkening math).
// Maps every page color toward dark/light "poles" derived from the active
// theme, following Dark Reader's documented HSL approach.
(function () {
  "use strict";
  const N = (window.__rainDark = window.__rainDark || {});

  const MAX_BG_LIGHTNESS = 0.4;   // light backgrounds cannot become brighter than this
  const MIN_FG_LIGHTNESS = 0.55;  // text is always at least this light
  const NEUTRAL_SAT = 0.16;       // below this saturation a color is "gray"

  function clamp(v, lo, hi) { return Math.max(lo, Math.min(hi, v)); }
  // Linear remap of v from [inLo,inHi] to [outLo,outHi], clamped.
  function scale(v, inLo, inHi, outLo, outHi) {
    if (inHi === inLo) return outLo;
    const t = clamp((v - inLo) / (inHi - inLo), 0, 1);
    return outLo + t * (outHi - outLo);
  }

  // --- Background: light -> dark pole, dark stays dark ---
  function bgHSL(hsl, p) {
    const isNeutral = hsl.s < NEUTRAL_SAT;
    let l;
    if (hsl.l < 0.5) {
      l = scale(hsl.l, 0, 0.5, 0, MAX_BG_LIGHTNESS);
    } else {
      l = scale(hsl.l, 0.5, 1, MAX_BG_LIGHTNESS, p.bg.l);
    }
    return {
      h: isNeutral ? p.bg.h : hsl.h,
      // Cap saturation so warm/colored backgrounds (e.g. Amazon's tan & orange
      // banners) don't darken into muddy brown. Darker results tolerate less
      // saturation, so the cap scales with the final lightness.
      s: isNeutral ? p.bg.s : Math.min(hsl.s, scale(l, 0.12, 0.4, 0.15, 0.45)),
      l,
      a: hsl.a,
    };
  }

  // WCAG relative luminance of an { r, g, b } in 0–255.
  function luminance(c) {
    const lin = (v) => { v /= 255; return v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4); };
    return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b);
  }

  // A darkened surface must carry the theme's own text at 4.5:1. The lightness cap
  // above isn't enough on its own: at one HSL lightness a yellow, green or cyan is
  // several times as luminous as a blue, so bright accents came out olive under
  // light text (a sign-in button's yellow at 3.1:1). Lower the lightness until the
  // luminance fits, keeping hue and saturation. The target sits a little over 4.5 so
  // rounding to whole channel values can't drop below it, and the cap never goes below
  // the theme's own background (a custom theme with dim text would flatten every
  // surface to black).
  const MIN_CONTRAST = 4.6;
  function capLuminance(hsl, p) {
    const cap = Math.max(luminance(N.color.hslToRgb(p.bg)),
                         (luminance(N.color.hslToRgb(p.fg)) + 0.05) / MIN_CONTRAST - 0.05);
    if (luminance(N.color.hslToRgb(hsl)) <= cap) return hsl;
    let lo = 0, hi = hsl.l;
    for (let i = 0; i < 12; i++) {
      const mid = (lo + hi) / 2;
      if (luminance(N.color.hslToRgb({ h: hsl.h, s: hsl.s, l: mid, a: hsl.a })) <= cap) lo = mid; else hi = mid;
    }
    return { h: hsl.h, s: hsl.s, l: lo, a: hsl.a };
  }

  // --- Foreground (text): dark -> light pole, floored so it stays readable ---
  function fgHSL(hsl, p) {
    const isNeutral = hsl.s < NEUTRAL_SAT;
    let l;
    if (hsl.l < 0.5) {
      l = scale(hsl.l, 0, 0.5, p.fg.l, 0.8);
    } else {
      l = scale(hsl.l, 0.5, 1, 0.8, p.fg.l);
    }
    l = Math.max(l, MIN_FG_LIGHTNESS);
    return {
      h: isNeutral ? p.fg.h : hsl.h,
      // Neutral (black/gray) page text adopts the ink pole's saturation, same
      // as bgHSL does for surfaces — min(hsl.s, pole.s) was ~0 for all normal
      // text, which erased the theme's text color entirely (only its lightness
      // survived), making the Text Color picker appear dead.
      s: isNeutral ? p.fg.s : hsl.s,
      l,
      a: hsl.a,
    };
  }

  // --- Borders: collapse toward dim gray ---
  function borderHSL(hsl, p) {
    return {
      h: hsl.s < NEUTRAL_SAT ? p.bg.h : hsl.h,
      s: Math.min(hsl.s, 0.3),
      l: scale(hsl.l, 0, 1, 0.5, 0.2),
      a: hsl.a,
    };
  }

  // ===== Light-target themes (Paper / Calm / Quiet light, etc.) =====
  // Surfaces move toward the (light) bg pole; ink moves toward the (dark) fg
  // pole but stays dark enough to read on a light surface.
  function bgHSL_light(hsl, p) {
    const isNeutral = hsl.s < NEUTRAL_SAT;
    // white -> bg pole; darker surfaces -> proportionally darker tint of it
    const l = p.bg.l - (1 - hsl.l) * 0.72 * (p.bg.l - 0.16);
    return {
      h: isNeutral ? p.bg.h : hsl.h,
      s: isNeutral ? p.bg.s : Math.min(hsl.s, 0.5),
      l: clamp(l, 0.12, 1),
      a: hsl.a,
    };
  }

  function fgHSL_light(hsl, p) {
    const isNeutral = hsl.s < NEUTRAL_SAT;
    const maxFg = Math.max(0.22, p.bg.l - 0.28); // keep ink dark enough on the surface
    const l = Math.min(scale(hsl.l, 0, 1, p.fg.l, maxFg), maxFg);
    return {
      h: isNeutral ? p.fg.h : hsl.h,
      s: isNeutral ? p.fg.s : hsl.s,
      l: clamp(l, 0, 0.7),
      a: hsl.a,
    };
  }

  function borderHSL_light(hsl, p) {
    return {
      h: hsl.s < NEUTRAL_SAT ? p.bg.h : hsl.h,
      s: Math.min(hsl.s, 0.3),
      l: scale(hsl.l, 0, 1, 0.55, 0.82),
      a: hsl.a,
    };
  }

  // Apply the theme's image-style matrix (sepia/grayscale) to a generated color
  // so flat themes still read tinted. Cheap approximation of feColorMatrix.
  function applyMatrix(rgb, p) {
    const { sepia, grayscale } = p.theme;
    let { r, g, b, a } = rgb;
    if (grayscale > 0) {
      const lum = 0.299 * r + 0.587 * g + 0.114 * b;
      r = r + (lum - r) * grayscale;
      g = g + (lum - g) * grayscale;
      b = b + (lum - b) * grayscale;
    }
    if (sepia > 0) {
      const sr = 0.393 * r + 0.769 * g + 0.189 * b;
      const sg = 0.349 * r + 0.686 * g + 0.168 * b;
      const sb = 0.272 * r + 0.534 * g + 0.131 * b;
      r = r + (sr - r) * sepia;
      g = g + (sg - g) * sepia;
      b = b + (sb - b) * sepia;
    }
    return { r, g, b, a };
  }

  const cache = new Map();

  function make(kind) {
    return function (input, p) {
      const parsed = N.color.parse(input);
      if (!parsed) return null;
      const light = p.theme.mode === "light";
      const key = kind + "|" + p.theme.id + "|" + p.theme.mode + "|" +
                  p.theme.sepia + "|" + p.theme.grayscale + "|" + input;
      if (cache.has(key)) return cache.get(key);
      const hsl = N.color.rgbToHsl(parsed);
      let out;
      if (kind === "bg") out = light ? bgHSL_light(hsl, p) : capLuminance(bgHSL(hsl, p), p);
      else if (kind === "fg") out = light ? fgHSL_light(hsl, p) : fgHSL(hsl, p);
      else out = light ? borderHSL_light(hsl, p) : borderHSL(hsl, p);
      let rgb = N.color.hslToRgb(out);
      rgb = applyMatrix(rgb, p);
      const str = N.color.toString(rgb);
      cache.set(key, str);
      return str;
    };
  }

  N.modify = {
    bg: make("bg"),
    fg: make("fg"),
    border: make("border"),
    // Shadows are tinted like backgrounds.
    shadow: make("bg"),
    clearCache: () => cache.clear(),
  };
})();
