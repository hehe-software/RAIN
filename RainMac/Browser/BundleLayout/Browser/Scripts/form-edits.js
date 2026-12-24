// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// Tells Rain whether a field the person typed into still holds their unsent text, so the
// tab isn't put to sleep with it (mac-tab-sleep D6). Runs in its own content world in
// every frame: a page can't see it, reach its handler, or count as typed into, since only
// trusted input counts.
//
// A field counts while its text differs from what it held just before the person's first
// edit, or since they last sent it (Return in a one-line field, or a form submitted), and
// isn't empty. The page's own `defaultValue` isn't used: frameworks rewrite it as the
// person types. It reports on each edit, when the page hides (so a field the page cleared
// after sending counts as empty), and when the page comes back from the back-forward cache.
(() => {
  'use strict';
  const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.rainFormEdits;
  if (!handler) return;
  const key = Math.random().toString(36).slice(2, 14);
  const textTypes = new Set(['', 'text', 'search', 'email', 'url', 'tel', 'password', 'number']);
  const baseline = new Map();
  let typed = null;

  function field(target) {
    if (target instanceof HTMLTextAreaElement) return target;
    if (target instanceof HTMLInputElement) {
      return textTypes.has((target.getAttribute('type') || '').toLowerCase()) ? target : null;
    }
    if (target instanceof HTMLElement && target.isContentEditable) {
      let root = target;
      while (root.parentElement && root.parentElement.isContentEditable) root = root.parentElement;
      return root;
    }
    return null;
  }

  function text(element) {
    if (element instanceof HTMLInputElement || element instanceof HTMLTextAreaElement) return element.value;
    return element.textContent || '';
  }

  function target(event) {
    return field(typeof event.composedPath === 'function' ? event.composedPath()[0] : event.target);
  }

  function report(force) {
    let now = false;
    for (const [element, before] of baseline) {
      if (!element.isConnected) { baseline.delete(element); continue; }
      const current = text(element);
      if (current !== before && current.trim() !== '') { now = true; break; }
    }
    if (now === typed && !force) return;
    typed = now;
    handler.postMessage({ key, typed });
  }

  // The text before the person's first edit of a field is what counts as not typed.
  addEventListener('beforeinput', (event) => {
    if (!event.isTrusted) return;
    const element = target(event);
    if (element && !baseline.has(element) && baseline.size < 256) baseline.set(element, text(element));
  }, true);
  addEventListener('input', (event) => {
    if (event.isTrusted && target(event)) report(false);
  }, true);
  // Sent: Return in a one-line field, or a form submitted.
  addEventListener('keydown', (event) => {
    if (!event.isTrusted || event.key !== 'Enter' || event.isComposing) return;
    const element = target(event);
    if (element instanceof HTMLInputElement && baseline.has(element)) {
      baseline.set(element, text(element));
      report(false);
    }
  }, true);
  addEventListener('submit', (event) => {
    if (!event.isTrusted || !(event.target instanceof HTMLFormElement)) return;
    for (const element of baseline.keys()) {
      if (event.target.contains(element)) baseline.set(element, text(element));
    }
    report(false);
  }, true);
  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState === 'hidden') report(false);
  }, true);
  addEventListener('pagehide', () => report(false), true);
  // Back from the back-forward cache: Rain forgot this document's report at the commit.
  addEventListener('pageshow', (event) => { if (event.persisted) report(true); }, true);
})();
