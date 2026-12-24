// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Derived from the Moonflower dark mode engine by the same author.
// Rain dark mode — theme definitions (light + dark variants) and HSL poles.
// Legacy themes (black/dark/gray/sepia) are dark-only. The Apple Books-style
// themes define both a light and a dark variant; the active appearance picks one.
(function () {
  "use strict";
  const N = (window.__rainDark = window.__rainDark || {});

  // bg = surface pole, text = ink pole. `dark` always present; `light` optional.
  const BUILT_IN = {
    // ---- Dark-only (original Rain dark mode set) ----
    black: { name: "Black", dark: { bg: "#000000", text: "#E6E6E6" }, imageBrightness: 1.0 },
    dark:  { name: "Dark",  dark: { bg: "#1B1C1E", text: "#DCDCDC" }, imageBrightness: 0.9 },
    gray:  { name: "Gray",  dark: { bg: "#2B2B2E", text: "#D0D0D0" }, imageBrightness: 0.95 },
    sepia: { name: "Sepia", dark: { bg: "#27231B", text: "#D8C7A3" }, imageBrightness: 0.9, sepia: 0.4 },

    // ---- Apple Books style (light + dark) ----
    original: { name: "Original",
      light: { bg: "#FFFFFF", text: "#1C1C1E" }, dark: { bg: "#000000", text: "#E0E0E0" }, imageBrightness: 1.0 },
    quiet: { name: "Quiet",
      light: { bg: "#C9C9C9", text: "#1A1A1A" }, dark: { bg: "#2B2B2B", text: "#CFCFCF" }, imageBrightness: 0.95 },
    paper: { name: "Paper",
      light: { bg: "#ECEEF2", text: "#2A2D33" }, dark: { bg: "#191D25", text: "#C8CCD4" }, imageBrightness: 0.95 },
    bold: { name: "Bold",
      light: { bg: "#FFFFFF", text: "#000000" }, dark: { bg: "#000000", text: "#FFFFFF" }, imageBrightness: 1.0, bold: true },
    calm: { name: "Calm",
      light: { bg: "#E9DCC3", text: "#43392B" }, dark: { bg: "#2E2920", text: "#D8C7A3" }, imageBrightness: 0.9, sepia: 0.3 },
    focus: { name: "Focus",
      light: { bg: "#F5F3EA", text: "#2A2A22" }, dark: { bg: "#14160F", text: "#C6C8BC" }, imageBrightness: 0.9 },
  };

  // Flatten a theme definition (built-in or custom) into the concrete colors the
  // engine uses for the given appearance ("light" | "dark").
  function resolve(id, settings, appearance) {
    const app = appearance === "light" ? "light" : "dark";
    const custom = settings && settings.themes && settings.themes[id];
    const def = custom || BUILT_IN[id] || BUILT_IN.dark;

    // Accept both shapes: nested {light:{},dark:{}} (JS built-ins, app preview
    // JSON) and the flat Theme struct the Swift app persists in settings.themes
    // (bg/text + optional lightBg/lightText).
    const light = def.light ||
      (def.lightBg ? { bg: def.lightBg, text: def.lightText || "#1C1C1E" } : null);
    const dark = def.dark ||
      (def.bg ? { bg: def.bg, text: def.text || "#DCDCDC" } : null);

    let variant, mode;
    if (app === "light" && light) {
      variant = light; mode = "light";
    } else if (dark) {
      variant = dark; mode = "dark";
    } else {
      variant = { bg: "#1B1C1E", text: "#DCDCDC" };
      mode = "dark";
    }
    return {
      id: id || "dark",
      name: def.name || id || "Custom",
      bg: variant.bg,
      text: variant.text,
      imageBrightness: def.imageBrightness == null ? 0.9 : Number(def.imageBrightness),
      grayscale: def.grayscale == null ? 0 : Number(def.grayscale),
      sepia: def.sepia == null ? 0 : Number(def.sepia),
      bold: !!def.bold,
      mode,
    };
  }

  // Precompute HSL poles for a (resolved) theme.
  function poles(theme) {
    const bg = N.color.rgbToHsl(N.color.parse(theme.bg));
    const fg = N.color.rgbToHsl(N.color.parse(theme.text));
    return { bg, fg, theme };
  }

  N.themes = { BUILT_IN, resolve, poles };
})();
