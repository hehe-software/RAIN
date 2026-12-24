// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Derived from the Moonflower dark mode engine by the same author.
// Rain dark mode — orchestration. Owns the injected <style> elements, builds the
// dynamic override sheet, wires up the inline-style + new-stylesheet observers,
// and toggles the whole engine on/off.
(function () {
  "use strict";
  const N = (window.__rainDark = window.__rainDark || {});

  // Easing for color changes — slower/gentler reads as less "glitchy".
  const TRANSITION = "0.4s ease";

  const state = {
    enabled: false,
    poles: null,
    advanced: null,
    els: {},
    rebuildTimer: null,
    docObserver: null,
  };

  function makeStyle(id) {
    // createElementNS (not createElement): in an XML/SVG document a bare
    // createElement("style") yields a null-namespace element with no `dataset`,
    // so the assignment below throws and aborts engine startup. Matches color.js.
    const el = document.createElementNS("http://www.w3.org/1999/xhtml", "style");
    el.className = "rain-dark-style";
    el.dataset.rainDark = id;
    el.media = "screen";
    return el;
  }

  function insert(el) {
    const parent = document.head || document.documentElement;
    parent.appendChild(el);
    return el;
  }

  // Broad, !important strict fallback so nothing flashes white while we build.
  function fallbackCSS(p) {
    const bg = p.theme.bg, text = p.theme.text;
    return (
      `html, body { background-color: ${bg} !important; }\n` +
      `body :not(iframe):not(img):not(video):not(canvas):not(svg):not(path) {\n` +
      `  background-color: ${bg} !important;\n` +
      `  border-color: ${N.modify.border("#808080", p)} !important;\n` +
      `  color: ${text} !important;\n}`
    );
  }

  function baseCSS(p) {
    const bg = p.theme.bg, text = p.theme.text;
    const thumb = N.modify.bg("#b3b3b3", p);
    const track = N.modify.bg("#f1f1f1", p);
    const sel = N.modify.bg("#0060d4", p);
    // A frame the page writes itself (about:blank, srcdoc) is often a transparent
    // container (a launcher, an ad slot): its canvas stays the page's, and only the
    // backgrounds its author set are darkened.
    const canvas = location.protocol === "about:" ? "" :
      `html { background-color: ${bg} !important; }\nbody { background-color: ${bg} !important; }\n`;
    return (
      canvas +
      `body { color: ${text} !important; }\n` +
      `input:not([type=checkbox]):not([type=radio]):not([type=range]):not([type=color]),\n` +
      `textarea, select {\n` +
      `  background-color: ${N.modify.bg("#ffffff", p)} !important;\n` +
      `  color: ${text} !important;\n` +
      `  border-color: ${N.modify.border("#cccccc", p)} !important;\n}\n` +
      `* { scrollbar-color: ${thumb} ${track}; }\n` +
      `::selection { background-color: ${sel}; color: ${text}; }\n` +
      `::-moz-selection { background-color: ${sel}; color: ${text}; }\n` +
      // "Bold" theme bumps text weight (not the typeface). Inherits to body text;
      // headings/strong keep their own heavier weights.
      (p.theme.bold ? `body { font-weight: 600 !important; }\n` : "")
    );
  }

  let transitionStyle = null, transitionTimer = null;
  function liveChange(change, motion) {
    if (!motion || (!state.enabled && document.readyState !== "complete")) {
      if (transitionTimer) clearTimeout(transitionTimer);
      finishTransition();
      change();
      return;
    }
    if (!transitionStyle) {
      transitionStyle = insert(makeStyle("transition"));
      transitionStyle.textContent = `:where(html, body, body *) {` +
        `transition: background-color ${TRANSITION}, color ${TRANSITION},` +
        ` border-color ${TRANSITION}, fill ${TRANSITION};}`;
    }
    if (transitionTimer) clearTimeout(transitionTimer);
    // Establish the old colors with the transition rule before changing them.
    getComputedStyle(document.documentElement).backgroundColor;
    change();
    // Start the fade now, even if the caller and next rendering opportunity are
    // far apart. Repeated user changes renew the entire 400ms fade window.
    getComputedStyle(document.documentElement).backgroundColor;
    // Retire on a fixed deadline: page-owned transitions may run forever.
    transitionTimer = setTimeout(finishTransition, 400 + 150);
  }

  function finishTransition() {
    if (transitionStyle) transitionStyle.remove();
    transitionStyle = null;
    transitionTimer = null;
    if (state.rebuildAfterTransition) {
      state.rebuildAfterTransition = false;
      scheduleRebuild();
    }
  }

  // Read CORS sheets without credentials before asking Rain's bounded native fetcher.
  let fetchedCSS = new Map();
  const MAX_CROSS = 40;
  const rawCSS = new Map();
  function rawFetch(url) {
    if (rawCSS.has(url)) return rawCSS.get(url);
    if (rawCSS.size >= MAX_CROSS) return Promise.resolve("");
    const pending = fetchRawCSS(url);
    rawCSS.set(url, pending);
    return pending;
  }
  async function fetchRawCSS(url) {
    try {
      const response = await fetch(url, { mode: "cors", credentials: "omit" });
      if (!response.ok) throw new Error("stylesheet refused");
      return await response.text();
    } catch (_) {
      try {
        const reply = await N.post({ type: "css", url });
        return reply && typeof reply.css === "string" ? reply.css : "";
      } catch (_) { return ""; }
    }
  }

  function fetchCSSList(urls) {
    const slice = urls.slice(0, MAX_CROSS);
    return Promise.all(slice.map((url) => {
      if (!fetchedCSS.has(url)) {
        fetchedCSS.set(url, rawFetch(url).then((text) =>
          text ? N.css.buildFromText(text, state.poles, state.advanced) : ""));
      }
      return fetchedCSS.get(url);
    })).then((parts) => parts.join("\n"));
  }

  // Replace the dynamic sheet only when it actually changed, so a rebuild that
  // produces identical CSS doesn't trigger a needless (visible) restyle.
  // When a page sheet with colors sits after ours, the update also moves our sheets
  // to the end of <head> (see keepLast): detached, the dynamic sheet's new text
  // isn't parsed until it's back, so the move and the update cost one parse
  // together. Sheets without colors can't win a tie and don't count, so pages that
  // keep injecting them pay nothing; a re-inserted identical sheet does count.
  function setDynamic(css) {
    const changed = css !== state.lastDynamic;
    const move = misplaced();
    if (!changed && !move) return;
    state.lastDynamic = css;
    const el = state.els.dynamic;
    if (move) {
      el.remove();
      if (changed) el.textContent = css;
      for (const own of ourStyles()) document.head.appendChild(own);
    } else {
      el.textContent = css;
    }
  }

  function buildDynamic() {
    // Snapshot the build generation: a theme switch or disable/enable bumps it,
    // so a cross-origin fetch that resolves AFTER a re-theme won't overwrite the
    // dynamic sheet with stale (old-poles) CSS.
    const gen = state.buildGen;
    const { css, crossOrigin } = N.css.buildFromDocument(state.poles, state.advanced);
    if (crossOrigin.length) {
      // Fold cross-origin overrides into one update to avoid a second restyle.
      fetchCSSList(crossOrigin).then((extra) => {
        if (state.enabled && gen === state.buildGen) setDynamic(extra ? css + "\n" + extra : css);
      });
      // Show same-origin result immediately if we don't have it yet.
      if (state.lastDynamic == null) setDynamic(css);
    } else {
      setDynamic(css);
    }
  }

  function scheduleRebuild() {
    if (state.rebuildTimer) return;
    state.rebuildTimer = setTimeout(() => {
      state.rebuildTimer = null;
      // Catch-up passes must not start new fades in the live-change window.
      // Drain them after the temporary transition rule has retired.
      if (transitionStyle) { state.rebuildAfterTransition = true; return; }
      if (state.enabled) { buildDynamic(); N.shadow.rebuild(); }
    }, 500); // coalesce bursts of stylesheet changes into one gentle rebuild
  }

  function attachLinkLoad(node) {
    // Only links still loading (no .sheet yet) will fire `load`. Attaching to an
    // already-loaded link — which happens every re-theme, since watchDocument()
    // re-scans — would leak a listener that can never fire or be removed.
    if (node && node.tagName === "LINK" && !node.sheet) {
      node.addEventListener("load", scheduleRebuild, { once: true });
    }
  }

  function watchDocument() {
    // A <link> already in the DOM may still be loading (cssRules empty) when we
    // first build — rebuild once it finishes.
    document.querySelectorAll("link[rel~=stylesheet]").forEach(attachLinkLoad);
    state.docObserver = new MutationObserver((records) => {
      // A head manager that rewrites <head> can take our sheets with it.
      if (records.some((rec) => rec.removedNodes.length) && ourStyles().some((el) => !el.isConnected)) keepLast();
      for (const rec of records) {
        for (const node of rec.addedNodes) {
          if (node.classList && node.classList.contains("rain-dark-style")) continue;
          const tag = node.tagName;
          if (tag === "HEAD") keepLast();
          if (tag === "STYLE" || tag === "LINK") {
            attachLinkLoad(node);
            scheduleRebuild(); // also moves our sheets after it (setDynamic)
            return;
          }
        }
      }
    });
    state.docObserver.observe(document.documentElement, {
      childList: true,
      subtree: true,
    });
  }

  // Our sheets must come after the page's in document order: where a page rule
  // and our override are both !important and equally specific (Bootstrap-style
  // utilities, consent banners), the later sheet wins. At document start there is
  // no <head> yet, so ours land before it and every page sheet follows. A page
  // sheet triggers a rebuild, and the rebuild's update moves ours (setDynamic).
  // This timer covers the rest: <head> appearing, and a head manager removing our
  // sheets. It waits for a burst to settle and moves at most 20 times in 10 s;
  // past the cap, once more when the window ends, and after three capped windows
  // (a page that keeps removing them) not at all. Sheets in <body> stay after
  // ours: moving ours into <body> would disturb the page's own DOM.
  const KEEP_LAST_DEBOUNCE = 100, KEEP_LAST_MAX_WAIT = 300;
  let keepTimer = 0, keepFirst = 0, keepWindow = [], keepCaps = 0, retryTimer = 0;
  function ourStyles() {
    return ["fallback", "base", "inlineBase", "svg", "image", "dynamic", "fixes"].map((k) => state.els[k]).filter(Boolean);
  }
  // A page sheet with colors after ours (sheets without any can't win a tie).
  function pageSheetAfter(el) {
    for (let n = el.nextElementSibling; n; n = n.nextElementSibling) {
      if (n.classList && n.classList.contains("rain-dark-style")) continue;
      if ((n.tagName === "STYLE" || (n.tagName === "LINK" && /\bstylesheet\b/i.test(n.rel || ""))) &&
          N.css.contributes(n.sheet)) return true;
    }
    return false;
  }
  function keepLast() {
    if (!state.enabled || keepCaps >= 3 || retryTimer) return;
    const now = Date.now();
    if (!keepTimer) keepFirst = now;
    clearTimeout(keepTimer);
    const wait = Math.max(0, Math.min(KEEP_LAST_DEBOUNCE, keepFirst + KEEP_LAST_MAX_WAIT - now));
    keepTimer = setTimeout(moveLast, wait);
  }
  function misplaced() {
    const head = document.head, ours = ourStyles();
    return !!head && ours.length > 0 && (!ours.every((el) => el.parentNode === head) || pageSheetAfter(ours[0]));
  }
  function moveLast() {
    keepTimer = 0;
    const head = document.head;
    const ours = ourStyles();
    if (!state.enabled || !misplaced()) return;
    const now = Date.now();
    keepWindow = keepWindow.filter((t) => now - t < 10000);
    if (keepWindow.length >= 20) {
      keepCaps++;
      retryTimer = setTimeout(() => { retryTimer = 0; moveLast(); }, 10000 - (now - keepWindow[0]));
      return;
    }
    keepWindow.push(now);
    for (const el of ours) head.appendChild(el);
  }

  let originalColorScheme = null, hadStyleAttribute = true;
  function setGuard(theme) {
    const html = document.documentElement;
    if (originalColorScheme === null) {
      originalColorScheme = { value: html.style.getPropertyValue("color-scheme"),
                              priority: html.style.getPropertyPriority("color-scheme") };
      hadStyleAttribute = html.hasAttribute("style");
    }
    html.setAttribute("data-rain-dark", "on");
    html.setAttribute("data-rain-dark-theme", theme.id);
    html.style.colorScheme = theme.mode === "light" ? "light" : "dark";
  }
  function clearGuard() {
    const html = document.documentElement;
    html.removeAttribute("data-rain-dark");
    html.removeAttribute("data-rain-dark-theme");
    if (originalColorScheme !== null) {
      html.style.setProperty("color-scheme", originalColorScheme.value, originalColorScheme.priority);
      // Restoring an absent property leaves style="" behind; the author had none.
      if (!hadStyleAttribute && html.getAttribute("style") === "") html.removeAttribute("style");
      originalColorScheme = null;
    }
    html.classList.add("rain-dark-disable");
  }

  function enable(theme, advanced) {
    const p = N.themes.poles(theme);
    const reTheme = state.enabled; // already running -> update in place, no flash
    state.buildGen = (state.buildGen || 0) + 1; // invalidate in-flight async builds
    state.poles = p;
    state.advanced = advanced || {};
    N.modify.clearCache();
    N.css.clearCache();
    fetchedCSS = new Map(); // theme changed -> drop cached cross-origin overrides
    state.lastDynamic = null;
    state.enabled = true;
    document.documentElement.classList.remove("rain-dark-disable");

    if (reTheme) {
      // Re-theme without tearing down: just recompute styles + restart the
      // observers with the new poles. No removal means no flash between themes.
      if (state.docObserver) { state.docObserver.disconnect(); state.docObserver = null; }
      if (state.timers) { state.timers.forEach(clearTimeout); state.timers = null; }
      state.els.base.textContent = baseCSS(p);
      state.els.image.textContent = N.image.cssRules(p);
      N.inline.stop();
      N.image.stop();
      N.shadow.stop();
      setGuard(theme);
      // When dynamic colors are off, actively CLEAR the sheet — the previous
      // run's overrides are still in it, and skipping the rebuild alone would
      // leave them applied (the toggle would visibly do nothing).
      if (state.advanced.dynamicColors !== false) buildDynamic();
      else setDynamic("");
      N.inline.start(p, state.advanced, state.ignoreInline, state.els.svg);
      N.image.start(p, state.advanced, state.ignoreImage);
      N.shadow.start(p, state.advanced);
      watchDocument();
      // Re-arm the same late-stylesheet catch-up the fresh-enable path uses —
      // switching theme mid-load would otherwise leave late sheets/shadow roots
      // un-darkened until an unrelated mutation happened to trigger a rebuild.
      if (state.advanced.dynamicColors !== false) {
        try { window.addEventListener("load", scheduleRebuild, { once: true }); } catch (e) {}
        state.timers = [1200, 3500].map((ms) => setTimeout(scheduleRebuild, ms));
      }
      return;
    }

    // 1. strict fallback (removed once everything is built)
    state.els.fallback = insert(makeStyle("fallback"));
    state.els.fallback.textContent = fallbackCSS(p);

    // 2. base canvas / form / scrollbar / selection
    state.els.base = insert(makeStyle("base"));
    state.els.base.textContent = baseCSS(p);

    // 3. inline-style backing rules
    state.els.inlineBase = insert(makeStyle("inline"));
    state.els.inlineBase.textContent = N.inline.baseRules();

    // 3b. SVG ink attributes (filled in by the inline module as it finds them)
    state.els.svg = insert(makeStyle("svg"));

    // 4. image dimming + inversion rules
    state.els.image = insert(makeStyle("image"));
    state.els.image.textContent = N.image.cssRules(p);

    // 5. dynamic per-stylesheet overrides
    state.els.dynamic = insert(makeStyle("dynamic"));

    // 6. per-site fix overrides — inserted last so they win over everything.
    state.els.fixes = insert(makeStyle("fixes"));
    state.els.fixes.textContent = state.fixCSS || "";

    setGuard(theme);

    // Set up once, synchronously, at document_start. The observers + timed
    // passes catch stylesheets/elements that appear as the page parses.
    if (state.advanced.dynamicColors !== false) buildDynamic();
    N.inline.start(p, state.advanced, state.ignoreInline, state.els.svg);
    N.image.start(p, state.advanced, state.ignoreImage);
    N.shadow.start(p, state.advanced);
    watchDocument();
    if (state.advanced.dynamicColors !== false) {
      try { window.addEventListener("load", scheduleRebuild, { once: true }); } catch (e) {}
      state.timers = [1200, 3500].map((ms) => setTimeout(scheduleRebuild, ms));
    }

    // Keep the broad strict fallback until the DOM is ready so nothing flashes
    // light, then relax it (the per-element dynamic overrides have taken over).
    const removeFallback = () => {
      if (state.els.fallback) { state.els.fallback.remove(); state.els.fallback = null; }
      // Head sheets that arrived since the last move would win until the rebuild.
      if (state.enabled && misplaced()) moveLast();
    };
    if (document.readyState === "loading") {
      document.addEventListener("DOMContentLoaded", () => {
        scheduleRebuild();
        requestAnimationFrame(removeFallback);
      }, { once: true });
    } else {
      requestAnimationFrame(removeFallback);
    }
  }

  function disable() {
    if (!state.enabled) return;
    state.enabled = false;
    state.rebuildAfterTransition = false;
    state.buildGen = (state.buildGen || 0) + 1; // invalidate in-flight async builds
    if (state.rebuildTimer) { clearTimeout(state.rebuildTimer); state.rebuildTimer = null; }
    if (state.timers) { state.timers.forEach(clearTimeout); state.timers = null; }
    if (state.docObserver) { state.docObserver.disconnect(); state.docObserver = null; }
    if (keepTimer) { clearTimeout(keepTimer); keepTimer = 0; }
    if (retryTimer) { clearTimeout(retryTimer); retryTimer = 0; }
    keepWindow = []; keepCaps = 0;
    N.inline.stop();
    N.image.stop();
    N.shadow.stop(); // also clears engine residue inside every processed shadow root
    // Strip every class / attribute / custom property the engine added to the
    // main document so a disabled page serializes exactly as the author wrote it
    // (broken React hydration, in-page editors). Shadow roots are handled by
    // N.shadow.stop() above.
    try { N.inline.cleanup(); } catch (e) {}
    try { N.image.cleanupWithin(document); } catch (e) {}
    for (const k in state.els) {
      if (state.els[k]) state.els[k].remove();
    }
    state.els = {};
    clearGuard();
  }

  // Returns true if the page already ships its own dark theme (so we shouldn't
  // double-darken). Cheap heuristic: a dark computed background on html/body,
  // or an explicit dark color-scheme declaration.
  function pageIsNativelyDark() {
    const own = Object.values(state.els).filter(Boolean);
    if (transitionStyle) own.push(transitionStyle);
    const disabled = own.map(el => el.disabled);
    const wasEnabled = state.enabled;
    const htmlStyle = document.documentElement.style;
    const colorScheme = { value: htmlStyle.getPropertyValue("color-scheme"),
                          priority: htmlStyle.getPropertyPriority("color-scheme") };
    const guard = insert(makeStyle("probe"));
    guard.textContent = "*, *::before, *::after { transition: none !important; }";
    try {
      own.forEach(el => { el.disabled = true; });
      state.enabled = false;
      if (wasEnabled && originalColorScheme) {
        htmlStyle.setProperty("color-scheme", originalColorScheme.value, originalColorScheme.priority);
      }
      const html = document.documentElement;
      // Before <body> exists, a framework's dark switch on <html> (Bootstrap,
      // Tailwind, etc.) is the only evidence there is.
      if (!document.body) return darkSignal(html);
      // Once the page renders, only what it renders counts, read while the engine's
      // own styles are off: a light page that merely carries a "dark" word
      // (data-theme="dark-blue") or a dark band at the centre of the first screen was
      // left white. `color-scheme: dark` only declares support, so it never counted alone.
      return renderedDark();
    } catch (e) {} finally {
      own.forEach((el, i) => { el.disabled = disabled[i]; });
      state.enabled = wasEnabled;
      htmlStyle.setProperty("color-scheme", colorScheme.value, colorScheme.priority);
      // Flush the restored dark styles while transitions are still suppressed.
      getComputedStyle(document.documentElement).backgroundColor;
      guard.remove();
    }
    return false;
  }

  function darkSignal(el) {
    const cls = " " + (el.className && el.className.baseVal != null
      ? el.className.baseVal : (el.className || "")) + " ";
    if (/\s(dark|dark-mode|darkmode|night|theme-dark)\s/i.test(cls)) return true;
    for (const a of ["data-theme", "data-bs-theme", "data-color-mode", "data-color-scheme",
                     "data-mode", "color-scheme", "theme"]) {
      const v = el.getAttribute && el.getAttribute(a);
      if (v && /dark/i.test(v) && !/light/i.test(v)) return true;
    }
    return false;
  }

  // A page renders dark when most of the first screen does: five points across the
  // viewport, each the nearest opaque background under it (the page canvas, html or
  // else body, where nothing is). On a light canvas four of five must be dark, so a
  // dark hero or video in the middle of a white page doesn't count. Only meaningful
  // while the engine's styles are off (pageIsNativelyDark).
  function renderedDark() {
    const dark = (el) => {
      const c = N.color.parse(getComputedStyle(el).backgroundColor);
      return c && c.a > 0.5 ? N.color.rgbToHsl(c).l < 0.32 : null;
    };
    let canvas = dark(document.documentElement);
    if (canvas === null) canvas = dark(document.body);
    const w = window.innerWidth || 0, h = window.innerHeight || 0;
    if (!w || !h) return canvas === true;
    let count = 0;
    for (const [fx, fy] of [[0.5, 0.5], [0.25, 0.25], [0.75, 0.25], [0.25, 0.75], [0.75, 0.75]]) {
      let el = document.elementFromPoint(Math.round(w * fx), Math.round(h * fy)), hops = 0, d = null;
      while (el && hops < 8 && d === null) { d = dark(el); el = el.parentElement; hops++; }
      if (d === null ? canvas === true : d) count++;
    }
    return count >= (canvas === false ? 4 : 3);
  }

  // Set the per-site fix CSS (from N.fixes). Stored so enable() can apply it,
  // and updated live if we're already running.
  function setFix(css) {
    state.fixCSS = css || "";
    if (state.els.fixes) state.els.fixes.textContent = state.fixCSS;
  }

  // Per-site fix selector lists that inline.js / image.js must skip. Stored so
  // enable() can hand them to those modules' start() (they flow just like the
  // fix CSS via setFix). Applied on the next enable(), which content.js always
  // calls immediately after this — no live re-walk needed.
  function setFixIgnores(inlineList, imageList) {
    state.ignoreInline = Array.isArray(inlineList) ? inlineList : [];
    state.ignoreImage = Array.isArray(imageList) ? imageList : [];
  }

  N.manager = { enable, disable, pageIsNativelyDark, fetchCSSList, setFix, setFixIgnores, liveChange, state };
})();
