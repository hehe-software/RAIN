// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// Adapted from Moonflower's content entry point for Rain's isolated world.
(function () {
  "use strict";
  const N = (window.__rainDark = window.__rainDark || {});
  if (N.start) return;
  let config = null, currentFix = null, lastSig = null, lastState = "off";
  const top = window === window.top;
  // A frame the page writes itself (srcdoc, about:blank: editors, mail bodies, widgets)
  // has an about: URL; it belongs to the page and follows its config and its fix.
  const pageFrame = !top && location.protocol === "about:";
  const systemDark = () => window.matchMedia("(prefers-color-scheme: dark)").matches;
  const normalize = fix => fix ? N.fixes.normalize(fix) : null;
  function post(message) {
    try { return window.webkit.messageHandlers[config.handler].postMessage(Object.assign({ document: config.document }, message)); }
    catch (_) { return Promise.resolve(null); }
  }
  N.post = post;
  function state(value) {
    if (lastState === value) return;
    lastState = value;
    if (top) post({ type: "state", state: value });
  }
  let nativeOn = null; // { classes:[{el,c}], attrs:[{el,name,had,prev}] }

  function parseNative(sel) {
    const classes = (sel.replace(/\[[^\]]*\]/g, "").match(/\.[A-Za-z0-9_\-]+/g) || []).map((s) => s.slice(1));
    const attrs = [];
    const re = /\[([A-Za-z0-9_\-]+)(?:\s*=\s*(?:"([^"\]]*)"|'([^'\]]*)'|([^\s\]]+)))?\s*\]/g;
    let m;
    while ((m = re.exec(sel))) {
      if (["style", "class"].includes(m[1].toLowerCase())) continue;
      attrs.push({ name: m[1], value: m[2] ?? m[3] ?? m[4] ?? "" });
    }
    return { classes, attrs };
  }

  function applyNative(sel) {
    const { classes, attrs } = parseNative(sel);
    const targets = [document.documentElement, document.body].filter(Boolean);
    const rec = { classes: [], attrs: [] };
    for (const el of targets) {
      for (const c of classes) {
        if (!el.classList.contains(c)) { el.classList.add(c); rec.classes.push({ el, c }); }
      }
      for (const a of attrs) {
        const had = el.hasAttribute(a.name);
        if (!had || el.getAttribute(a.name) !== a.value) {
          rec.attrs.push({ el, name: a.name, had, prev: had ? el.getAttribute(a.name) : null, value: a.value });
          el.setAttribute(a.name, a.value);
        }
      }
    }
    nativeOn = rec;
  }

  function clearNative() {
    if (!nativeOn) return;
    for (const r of nativeOn.classes) { try { r.el.classList.remove(r.c); } catch (e) {} }
    for (const r of nativeOn.attrs) {
      try {
        // Only while the value is still the one set here: the site may have chosen its own since.
        if (r.el.getAttribute(r.name) !== r.value) continue;
        r.had ? r.el.setAttribute(r.name, r.prev) : r.el.removeAttribute(r.name);
      } catch (e) {}
    }
    nativeOn = null;
  }


  let wasActive = false, nativeDetected = false, nativeSelected = false;
  // The site list names a switch for the site's own dark theme (a class or an attribute).
  // Not every page of a listed site ships that theme (a search home page, a signed-out
  // landing page): the switch was set, the engine stayed off and the page stayed white.
  // Once the page has loaded and still renders light, the switch is taken back and the
  // engine darkens the page, for the rest of this document.
  let nativeFailed = false, nativeVerified = false, nativeTimer = 0;
  function nativeTookEffect(probe) {
    // Judged once, in the top document: a frame can be hidden or transparent, and a page
    // that passed isn't judged again by where it is scrolled when the appearance changes.
    if (!top || nativeVerified || !probe || !document.body || document.readyState === "loading") return true;
    if (N.manager.pageIsNativelyDark()) {
      if (document.readyState === "complete") { nativeVerified = true; clearTimeout(nativeTimer); nativeTimer = 0; }
      return true;
    }
    // Style sheets can still be arriving at DOMContentLoaded: judge again at load, or
    // 1.5 s on for a page whose load is held up.
    if (document.readyState !== "complete" && nativeTimer !== -1) {
      if (!nativeTimer) nativeTimer = setTimeout(() => { nativeTimer = -1; apply(true); }, 1500);
      return true;
    }
    clearTimeout(nativeTimer); nativeTimer = 0;
    return false;
  }
  function apply(probe = false, live = false) {
    if (!config || !document.documentElement) return;
    const fix = currentFix;
    const active = (["http:", "https:", "file:"].includes(location.protocol) || pageFrame) &&
      (config.mode === "on" || (config.mode === "auto" && systemDark()));
    const shouldProbe = probe || (active && !wasActive);
    wasActive = active;
    const nativeOps = fix && fix.nativeDark ? parseNative(fix.nativeDark) : null;
    if (active && !nativeFailed && nativeOps && (nativeOps.classes.length || nativeOps.attrs.length) && !fix.disable) {
      const sig = "native|" + fix.nativeDark;
      if (sig !== lastSig) {
        clearNative(); N.manager.disable(); applyNative(fix.nativeDark); lastSig = sig;
      } else if (document.body && !nativeOn.classes.some(r => r.el === document.body) &&
                 !nativeOn.attrs.some(r => r.el === document.body)) {
        // Body might not have existed at document_start.
        clearNative(); applyNative(fix.nativeDark);
      }
      if (nativeTookEffect(shouldProbe)) { state("native"); return; }
      nativeFailed = true;
    }
    clearNative();
    let theme = active && !(fix && fix.disable) ? config.theme : null;
    // A curated theme uses the native-owned table, sent alongside the chosen theme.
    if (theme && fix && fix.theme && config.themes && config.themes[fix.theme]) theme = config.themes[fix.theme];
    const advanced = { dynamicColors: !(fix && fix.disableDynamic), backgroundImages: true,
                       imageInversion: true, motion: config.motion };
    if (theme && shouldProbe) {
      let selectorMatches = false;
      if (nativeOps && !nativeOps.classes.length && !nativeOps.attrs.length) {
        try {
          selectorMatches = [document.documentElement, document.body].filter(Boolean)
            .some(el => el.matches(fix.nativeDark));
        } catch (_) { /* Invalid selectors cannot establish a native dark theme. */ }
      }
      nativeSelected = selectorMatches;
      nativeDetected = N.manager.pageIsNativelyDark();
    }
    // A site set to On is darkened even when it renders dark itself; a per-site fix
    // that names the site's own dark theme still applies.
    const native = theme && ((fix && fix.darkType === "dynamic" && systemDark()) || nativeSelected ||
      (nativeDetected && !config.ignoreNative));
    if (native) theme = null;
    state(theme ? "on" : native ? "native" : "off");
    const css = theme && fix ? N.fixes.buildCSS(fix, N.themes.poles(theme)) : "";
    const sig = theme ? JSON.stringify([theme, advanced, css]) : "off";
    if (sig === lastSig) return;
    lastSig = sig;
    const change = () => {
      if (theme) {
        N.manager.setFixIgnores(fix && fix.ignoreInlineStyle, fix && fix.ignoreImageAnalysis);
        N.manager.setFix(css);
        N.manager.enable(theme, advanced);
      } else N.manager.disable();
    };
    if (live) N.manager.liveChange(change, config.motion);
    else change();
  }
  N.start = function (cfg) {
    config = cfg;
    if (top || pageFrame) currentFix = normalize(cfg.mainFix);
    apply(); // authoritative config, before any async bridge round trip
    post({ type: "hello", host: location.hostname }).then(reply => {
      if (!top && !pageFrame && reply && "fix" in reply) { currentFix = normalize(reply.fix); apply(); }
      // Also publish Off when it was the initial state.
      if (top) post({ type: "state", state: lastState });
    }).catch(() => {});
  };
  N.update = function (cfg) {
    config = cfg;
    if (top || pageFrame) currentFix = normalize(cfg.mainFix);
    apply(false, true);
  };
  N.state = () => lastState;
  window.matchMedia("(prefers-color-scheme: dark)").addEventListener("change", () => apply(true));
  document.addEventListener("DOMContentLoaded", () => apply(true), { once: true });
  window.addEventListener("load", () => apply(true), { once: true });
  window.addEventListener("pageshow", event => {
    if (!event.isTrusted || !event.persisted) return;
    // Page-cache documents retain their old config; native reissues the token.
    post({ type: "restored" }).then(reply => {
      if (!reply || !reply.cfg) return;
      N.update(Object.assign({}, reply.cfg, { document: reply.document }));
      if (top) post({ type: "state", state: lastState });
    }).catch(() => {});
  });
})();
