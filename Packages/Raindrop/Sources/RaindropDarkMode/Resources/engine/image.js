// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Derived from the Moonflower dark mode engine by the same author.
// Rain dark mode — media handling.
// Dims images per the theme, and (when image inversion is on) analyzes each
// image's pixels to invert light, low-saturation graphics (diagrams, text
// screenshots, black-on-white logos) while leaving photos untouched.
// Cross-origin images taint the canvas and can't be read — they fall back to
// the dimming filter only.
(function () {
  "use strict";
  const N = (window.__rainDark = window.__rainDark || {});

  const round = (n) => Math.round(n * 100) / 100;
  let observer = null;
  const analyzed = new WeakSet();
  let ignoreSel = ""; // per-site fix: images to exclude from analysis/inversion

  // Image analysis (classify) is CPU-heavy — each call allocates a canvas and
  // reads back pixels. On image-heavy pages a MutationObserver burst would run
  // hundreds of these synchronously and jank/evict the tab. So we queue images
  // and drain the queue in small batches scheduled on idle time instead.
  const queue = [];
  let scheduled = 0; // handle from requestIdleCallback / setTimeout, 0 = none
  const BATCH = 6; // images analyzed per idle callback before yielding

  const ric =
    typeof window.requestIdleCallback === "function"
      ? (cb) => window.requestIdleCallback(cb, { timeout: 250 })
      : (cb) => setTimeout(cb, 0);
  const cancelRic =
    typeof window.cancelIdleCallback === "function"
      ? (h) => window.cancelIdleCallback(h)
      : (h) => clearTimeout(h);

  function schedule() {
    if (scheduled || queue.length === 0) return;
    scheduled = ric(drainQueue);
  }

  function drainQueue() {
    scheduled = 0;
    for (let i = 0; i < BATCH && queue.length; i++) {
      process(queue.shift());
    }
    schedule(); // keep draining until empty; yields the thread between batches
  }

  // Defer an image's analysis onto the batched queue instead of running the
  // heavy classify() synchronously. Cheap guards live in process(), so a
  // re-enqueued image (already analyzed/skipped) is dropped cheaply on drain.
  function enqueue(img) {
    queue.push(img);
    schedule();
  }

  // Validate each selector individually (an invalid one would poison the joined
  // list) and join for a single cheap el.matches() per image.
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

  function cssRules(p) {
    const t = p.theme;
    const filters = [];
    if (t.imageBrightness !== 1) filters.push(`brightness(${round(t.imageBrightness)})`);
    if (t.grayscale > 0) filters.push(`grayscale(${round(t.grayscale)})`);
    let rules = "";
    if (filters.length) {
      // NOTE: no `picture` here — <picture> is a non-rendering container around
      // its <img>, so filtering both double-dimmed standard responsive markup.
      rules +=
        `img:not(.rain-dark-invert):not([data-rain-dark-skip]), video, canvas { ` +
        `filter: ${filters.join(" ")} !important; }\n`;
    }
    rules += `.rain-dark-invert { filter: invert(1) hue-rotate(180deg) !important; }`;
    return rules;
  }

  // A dark logo or icon on a transparent background (a black wordmark PNG) vanishes
  // on a darkened page; invert it like a diagram. The thresholds (at least 70% of the
  // opaque pixels dark, at least 10% transparent) are the ones Dark Reader uses to
  // invert CSS background images. Here they apply to <img>, only to grey ones, and only
  // to logo shapes (at most 48 pt tall, or wide and at most 120 pt tall), so a black
  // product cut out on a transparent background keeps its look.
  // null: not laid out yet (a closed menu), so decide once it has a size.
  function logoShaped(img) {
    const box = img.getBoundingClientRect();
    if (!box.width || !box.height) return null;
    return box.height <= 48 || (box.width / box.height >= 2.5 && box.height <= 120);
  }
  let darkTheme = true; // dark logos are inverted only onto a dark page
  let waiting = null;
  function afterLoad(img) {
    if (!waiting) {
      waiting = [];
      window.addEventListener("load", () => setTimeout(() => {
        const list = waiting || []; waiting = null;
        if (observer) list.forEach(enqueue);
      }, 0), { once: true });
    }
    waiting.push(img);
  }
  let sizeObserver = null;
  function retryWhenSized(img) {
    if (typeof ResizeObserver !== "function") return;
    if (!sizeObserver) {
      sizeObserver = new ResizeObserver((entries) => {
        for (const entry of entries) {
          if (!entry.contentRect.width || !entry.contentRect.height) continue;
          sizeObserver.unobserve(entry.target);
          analyzed.delete(entry.target);
          enqueue(entry.target);
        }
      });
    }
    sizeObserver.observe(img);
  }

  // Returns 'invert' | 'keep' | null (null = couldn't analyze).
  function classify(img) {
    try {
      if (!img.naturalWidth || !img.naturalHeight) return null;
      const cv = document.createElement("canvas");
      cv.width = 32; cv.height = 32;
      const ctx = cv.getContext("2d", { willReadFrequently: true });
      ctx.drawImage(img, 0, 0, 32, 32);
      const data = ctx.getImageData(0, 0, 32, 32).data; // throws if tainted
      let light = 0, dark = 0, total = 0, satSum = 0, alphaSum = 0;
      for (let i = 0; i < data.length; i += 4) {
        const a = data[i + 3];
        if (a < 12) continue; // ignore (near-)transparent pixels
        const r = data[i], g = data[i + 1], b = data[i + 2];
        const mx = Math.max(r, g, b), mn = Math.min(r, g, b);
        total++;
        alphaSum += a;
        satSum += mx === 0 ? 0 : (mx - mn) / mx;
        const l = (mx + mn) / 2 / 255;
        if (l > 0.7) light++;
        else if (l < 0.4) dark++;
      }
      if (total === 0) return null;
      const lightFrac = light / total;
      const avgSat = satSum / total;
      // Mostly light + nearly grayscale => diagram/text/logo => invert.
      if (lightFrac >= 0.6 && avgSat < 0.18) return "invert";
      const transparent = 1 - total / (data.length / 4);
      // Mostly solid ink (a soft shadow strip would turn into a glow).
      if (darkTheme && transparent >= 0.1 && dark / total >= 0.7 && avgSat < 0.18 && alphaSum / total >= 128) {
        // Its shape only counts once the page's style sheets have sized it.
        if (document.readyState !== "complete") return "later";
        const logo = logoShaped(img);
        if (logo === null) return "unsized";
        if (logo) return "invert";
      }
      return "keep";
    } catch (e) {
      return null; // cross-origin taint
    }
  }

  function process(img) {
    // Per-site fix: leave this image completely alone. The data-rain-dark-skip
    // attribute keys the CSS escape hatch in cssRules() (no dim filter either).
    if (isIgnored(img)) {
      if (!img.hasAttribute("data-rain-dark-skip")) {
        img.setAttribute("data-rain-dark-skip", "");
      }
      img.classList.remove("rain-dark-invert");
      return;
    }
    // Honor a skip set by anything else (other engine parts, earlier pass).
    if (img.hasAttribute("data-rain-dark-skip")) return;
    if (analyzed.has(img)) return;
    if (!img.complete || !img.naturalWidth) {
      img.addEventListener("load", () => enqueue(img), { once: true });
      return;
    }
    analyzed.add(img);
    const verdict = classify(img);
    if (verdict === "invert") img.classList.add("rain-dark-invert");
    else if (verdict === "unsized") { analyzed.delete(img); retryWhenSized(img); }
    else if (verdict === "later") { analyzed.delete(img); afterLoad(img); }
  }

  // Analyze every <img> within a root (document or shadow root).
  function processWithin(root, advanced) {
    if (advanced && advanced.imageInversion === false) return;
    if (root.querySelectorAll) root.querySelectorAll("img").forEach(enqueue);
  }

  // Remove every class/attribute the module added within a root (document or
  // shadow root) and forget the analysis, so a later re-enable re-classifies
  // each image (the WeakSet would otherwise skip them forever) and a disabled
  // page serializes exactly as the author wrote it.
  function cleanupWithin(root) {
    if (!root.querySelectorAll) return;
    root.querySelectorAll(".rain-dark-invert, [data-rain-dark-skip]").forEach((el) => {
      el.classList.remove("rain-dark-invert");
      el.removeAttribute("data-rain-dark-skip");
      analyzed.delete(el);
    });
  }

  function start(p, advanced, ignore) {
    setIgnores(ignore);
    darkTheme = !(p && p.theme && p.theme.mode === "light");
    if (advanced && advanced.imageInversion === false) {
      // Toggled off on a live page: classes from the previous run must go too,
      // or the images stay inverted until a full reload.
      cleanupWithin(document);
      return;
    }
    document.querySelectorAll("img").forEach(enqueue);
    observer = new MutationObserver((recs) => {
      for (const r of recs) {
        for (const n of r.addedNodes) {
          if (n.nodeType !== 1) continue;
          if (n.tagName === "IMG") enqueue(n);
          else if (n.querySelectorAll) n.querySelectorAll("img").forEach(enqueue);
        }
      }
    });
    observer.observe(document.documentElement, { childList: true, subtree: true });
  }

  function stop() {
    if (observer) observer.disconnect();
    observer = null;
    // Cancel any pending idle batch and drop queued work so nothing runs after
    // teardown.
    if (scheduled) { cancelRic(scheduled); scheduled = 0; }
    queue.length = 0;
    if (sizeObserver) { sizeObserver.disconnect(); sizeObserver = null; }
    waiting = null;
  }

  N.image = { cssRules, start, stop, processWithin, cleanupWithin };
})();
