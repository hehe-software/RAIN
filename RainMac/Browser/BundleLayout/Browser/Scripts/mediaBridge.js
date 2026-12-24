// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Page-world side of media detection. Writes a DOM node the isolated world
// treats as a hint. The handler name and token never enter this world.
// Detection hints are coalesced per element and are not capped by the
// diagnostic event budget.

"use strict";

(function () {
  var slot = Symbol.for("$<media_post_slot>");
  try {
    if (window[slot]) return;
  } catch (e0) {}

  var mediaSeq = 0;
  var pending = Object.create(null);

  function publish(kind, body) {
    var root = document.documentElement;
    if (!root) return;
    var diagnostic = kind === "media";
    if (diagnostic) {
      if (mediaSeq > 40) return;
      mediaSeq += 1;
      append(root, "media", body, null);
      return;
    }
    var key = hintKey(body);
    var existing = pending[key];
    if (existing && existing.parentNode) {
      try { existing.textContent = json(body); } catch (e1) {}
      return;
    }
    var node = append(root, "detect", body, key);
    if (node) pending[key] = node;
  }

  function hintKey(body) {
    if (!body || typeof body !== "object") return "hint";
    if (body.src) return "src\n" + String(body.src);
    if (body.pageOnly) return "page\n" + String(body.pageSrc || "");
    return "hint\n" + String(body.pageSrc || "");
  }

  function json(body) {
    var text = "";
    try { text = JSON.stringify(body || {}); } catch (e) { text = ""; }
    if (text.length > 8192) return "";
    return text;
  }

  function append(root, kind, body, key) {
    var text = json(body);
    if (!text) return null;
    var node = document.createElement("script");
    node.setAttribute("type", "application/rain-media");
    node.setAttribute("data-rain-kind", kind);
    if (key) node.setAttribute("data-rain-key", key);
    node.textContent = text;
    root.appendChild(node);
    return node;
  }

  try {
    Object.defineProperty(window, slot, {
      enumerable: false,
      configurable: false,
      writable: false,
      value: publish
    });
  } catch (e2) {
    try { window[slot] = publish; } catch (e3) {}
  }
})();
