// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Derived from the Moonflower dark mode engine by the same author.
// Rain dark mode — Shadow DOM support.
// Document-level <style> overrides don't pierce shadow boundaries, so each open
// shadow root needs its own injected override stylesheet built from that root's
// own sheets (including adoptedStyleSheets). Closed shadow roots are
// inaccessible from a content script and can't be darkened.
//
// KNOWN LIMITATION: attachShadow() called on an element that is ALREADY in the
// document, with no subsequent document mutation, is undetectable — there is no
// event for it, and patching Element.prototype.attachShadow from a content
// script is useless (the isolated world's prototype isn't the page's). The
// manager's timed catch-up rebuilds (1.2s/3.5s) cover most of those.
(function () {
  "use strict";
  const N = (window.__rainDark = window.__rainDark || {});

  let poles = null;
  let advanced = null;
  let observer = null;
  let flushTimer = null;
  const roots = new Map(); // ShadowRoot -> injected <style>
  const dirty = new Set(); // roots with pending interior changes, coalesced
  const pendingScan = new Set(); // added subtrees awaiting a (coalesced) shadow scan

  // Drop roots whose host left the DOM: an SPA that destroys a shadow-hosting
  // component would otherwise pin the ShadowRoot, its injected <style>, and the
  // observer's target on that root forever (unbounded growth on route churn).
  function pruneDetached() {
    for (const [root, el] of roots) {
      if (!root.host || !root.host.isConnected) {
        try { el.remove(); } catch (e) {}
        roots.delete(root);
      }
    }
  }

  function processRoot(root) {
    const { css, crossOrigin } = N.css.buildFromRoot(root, poles, advanced);
    let el = roots.get(root);
    if (!el) {
      el = document.createElement("style");
      el.className = "rain-dark-style";
      el.dataset.rainDark = "shadow";
      root.appendChild(el);
      roots.set(root, el);
      // Shadow interiors are invisible to document-level observers: watch each
      // processed root so late <style> injection / content changes re-darken.
      // One observer instance can watch many targets; disconnect() drops all.
      if (observer) {
        try { observer.observe(root, { childList: true, subtree: true }); } catch (e) {}
      }
    }
    if (el.textContent !== css) el.textContent = css;
    if (crossOrigin.length && N.manager.fetchCSSList) {
      N.manager.fetchCSSList(crossOrigin).then((extra) => {
        if (extra && roots.has(root)) el.textContent += "\n" + extra;
      });
    }
    // Darken images living inside the shadow tree too.
    if (N.image && N.image.processWithin) N.image.processWithin(root, advanced);
  }

  // One coalescing timer drains BOTH the interior-rebuild queue (chatty
  // components) and the shadow-host scan queue (new subtrees). Coalescing the
  // scan is the key perf win: onMutations no longer runs querySelectorAll("*")
  // synchronously for every inserted node on every mutation — bursts collapse
  // into one scan per 300ms, matching the manager's timed-rebuild philosophy.
  function scheduleFlush() {
    if (flushTimer) return;
    flushTimer = setTimeout(flush, 300);
  }
  function flush() {
    flushTimer = null;
    pruneDetached();
    const scan = Array.from(pendingScan);
    pendingScan.clear();
    for (const node of scan) if (node.isConnected) scanSubtree(node);
    const pending = Array.from(dirty);
    dirty.clear();
    for (const r of pending) if (roots.has(r)) processRoot(r);
  }
  function markDirty(root) { dirty.add(root); scheduleFlush(); }

  // Discover shadow roots on a node itself + its whole subtree (deepWalk covers
  // descendants; the node itself is checked here).
  function scanSubtree(node) {
    if (node.shadowRoot && !roots.has(node.shadowRoot)) {
      processRoot(node.shadowRoot);
      deepWalk(node.shadowRoot);
    }
    deepWalk(node);
  }

  // Find every open shadow root within a subtree (recursing through nested roots).
  function deepWalk(node) {
    let hosts;
    try {
      hosts = node.querySelectorAll ? node.querySelectorAll("*") : [];
    } catch (e) { return; }
    for (const el of hosts) {
      const sr = el.shadowRoot;
      if (sr && !roots.has(sr)) {
        processRoot(sr);
        deepWalk(sr);
      }
    }
  }

  function onMutations(records) {
    for (const rec of records) {
      for (const node of rec.addedNodes) {
        if (node.nodeType !== 1) continue;
        // Our own injected sheets must not re-trigger processing (feedback loop).
        if (node.classList && node.classList.contains("rain-dark-style")) continue;
        // Defer the (expensive) shadow-host scan of this new subtree — flush()
        // coalesces it. Direct + nested roots are all found there.
        pendingScan.add(node);
        // Change INSIDE a processed root: restyle new stylesheets (coalesced)
        // and analyze any images the document-level image observer can't see.
        const home = node.getRootNode ? node.getRootNode() : null;
        if (home && roots.has(home)) {
          if (node.tagName === "STYLE" || node.tagName === "LINK" ||
              (node.querySelector && node.querySelector("style,link[rel~=stylesheet]"))) {
            dirty.add(home);
          }
          if (N.image && N.image.processWithin) {
            N.image.processWithin(node.parentNode || node, advanced);
          }
        }
      }
    }
    if (pendingScan.size || dirty.size) scheduleFlush();
  }

  function start(p, adv) {
    poles = p;
    advanced = adv;
    observer = new MutationObserver(onMutations);
    deepWalk(document); // registers each discovered root with the observer too
    observer.observe(document.documentElement, { childList: true, subtree: true });
  }

  function rebuild() {
    pruneDetached();
    for (const root of roots.keys()) processRoot(root);
    deepWalk(document);
  }

  function stop() {
    if (observer) observer.disconnect(); // drops document + every shadow-root target
    observer = null;
    if (flushTimer) { clearTimeout(flushTimer); flushTimer = null; }
    dirty.clear();
    pendingScan.clear();
    for (const [root, el] of roots) {
      // Clear engine residue inside the root (invert classes, skip markers) so
      // a disabled page's shadow trees serialize as the author built them.
      try { if (N.image && N.image.cleanupWithin) N.image.cleanupWithin(root); } catch (e) {}
      el.remove();
    }
    roots.clear();
  }

  N.shadow = { start, stop, rebuild };
})();
