// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Isolated-world transport. Page JavaScript cannot see these handlers.
// A page-world node is only a hint to look again. The posted report is read
// from the real video or audio element in this world: currentSrc, duration,
// and live state. The page URL is this frame's location, never the hint.

"use strict";

(function () {
  var detectHandler = "$<detect_handler>";
  var mediaHandler = "$<media_handler>";
  var token = "$<token>";
  var documentID = "$<document_id>";
  var lastDetect = Object.create(null);
  var scanQueued = false;
  var liveDurationFloor = 365 * 24 * 60 * 60;
  // This world's constructor, captured before any page script can run here.
  // An SVG `video` matches the selector and is not an HTMLMediaElement.
  var nativeHTMLMediaElement = HTMLMediaElement;

  function isNativeMedia(el) {
    try { return !!nativeHTMLMediaElement && el instanceof nativeHTMLMediaElement; }
    catch (e) { return false; }
  }

  function handlerName(kind) {
    if (kind === "detect") return detectHandler;
    if (kind === "media") return mediaHandler;
    return "";
  }

  function isSkipped(url) {
    if (!url || typeof url !== "string") return true;
    var lower = url.toLowerCase();
    return lower.indexOf("blob:") === 0 || lower.indexOf("mediasource:") === 0
      || lower.indexOf("data:") === 0 || lower.indexOf("javascript:") === 0;
  }

  function resolveURL(value) {
    if (!value) return null;
    try { return new URL(value, document.baseURI).href; } catch (e) { return null; }
  }

  function isUsable(url) {
    if (isSkipped(url)) return false;
    if (url === location.href) return false;
    return /^https?:/i.test(url);
  }

  function pickSrc(el) {
    var candidates = [];
    try { candidates.push(el.currentSrc); } catch (e0) {}
    try { candidates.push(el.src); } catch (e1) {}
    for (var i = 0; i < candidates.length; i++) {
      var resolved = resolveURL(candidates[i]);
      if (resolved && isUsable(resolved)) return resolved;
    }
    var sources = [];
    try { sources = el.querySelectorAll("source"); } catch (e2) { sources = []; }
    for (var j = 0; j < sources.length; j++) {
      var raw = sources[j].src || sources[j].getAttribute("src");
      var href = resolveURL(raw);
      if (href && isUsable(href)) return href;
    }
    return null;
  }

  function isLiveDuration(value) {
    return value === Infinity || (typeof value === "number" && value > liveDurationFloor);
  }

  function durationOf(el) {
    var value;
    try { value = el.duration; } catch (e) { return null; }
    if (typeof value !== "number" || value !== value || !isFinite(value) || value < 0) return null;
    if (value > liveDurationFloor) return null;
    return value;
  }

  function mimeOf(el, src) {
    var sources = [];
    try { sources = el.querySelectorAll("source"); } catch (e) { sources = []; }
    for (var i = 0; i < sources.length; i++) {
      var href = resolveURL(sources[i].src || sources[i].getAttribute("src"));
      if (href === src && sources[i].type) return String(sources[i].type).slice(0, 128);
    }
    if (el instanceof HTMLVideoElement) return "video";
    if (el instanceof HTMLAudioElement) return "audio";
    return "";
  }

  function posterOf(el) {
    var raw = "";
    try { raw = el.poster || ""; } catch (e) { raw = ""; }
    var resolved = resolveURL(raw);
    if (resolved && /^https?:/i.test(resolved)) return resolved;
    return "";
  }

  function walk(root, out, depth) {
    if (!root || depth > 8 || !root.querySelectorAll) return;
    var nodes = [];
    try { nodes = root.querySelectorAll("video, audio"); } catch (e) { nodes = []; }
    for (var i = 0; i < nodes.length; i++) {
      if (isNativeMedia(nodes[i])) out.push(nodes[i]);
    }
    var all = [];
    try { all = root.querySelectorAll("*"); } catch (e2) { return; }
    for (var j = 0; j < all.length; j++) {
      var host = all[j];
      var tag = "";
      try { tag = host.nodeName || ""; } catch (e3) { tag = ""; }
      // A media element's shadow root is the user-agent controls tree.
      // Walking it crashes the document. Author shadows are on other hosts.
      if (tag === "VIDEO" || tag === "AUDIO" || isNativeMedia(host)) continue;
      var shadow = null;
      try { shadow = host.shadowRoot; } catch (e4) { shadow = null; }
      if (shadow) walk(shadow, out, depth + 1);
    }
  }

  function factsFor(el) {
    var src = pickSrc(el);
    var title = "";
    try { title = document.title || ""; } catch (e) { title = ""; }
    var name = "";
    try { name = el.title || ""; } catch (e2) { name = ""; }
    if (!name) name = title;
    var duration = durationOf(el);
    var live = false;
    try { live = isLiveDuration(el.duration); } catch (e3) { live = false; }
    return {
      name: String(name).slice(0, 300),
      src: src || "",
      pageSrc: String(location.href || ""),
      pageTitle: String(title).slice(0, 300),
      duration: duration,
      live: live === true,
      mimeType: mimeOf(el, src || ""),
      poster: posterOf(el),
      detected: true,
      verified: true,
      pageOnly: !src
    };
  }

  function post(kind, body) {
    var name = handlerName(kind);
    if (!name || !body) return;
    body.token = token;
    body.document = documentID;
    try { window.webkit.messageHandlers[name].postMessage(body); } catch (e) {}
  }

  function publishVerified() {
    var elements = [];
    walk(document, elements, 0);
    var seen = 0;
    for (var i = 0; i < elements.length && seen < 32; i++) {
      var facts = factsFor(elements[i]);
      var id = facts.src || ("page\n" + facts.pageSrc + "\n" + i);
      var sig = id + "\n" + (facts.live ? "1" : "0") + "\n" + String(facts.duration);
      if (lastDetect[id] === sig) continue;
      lastDetect[id] = sig;
      seen += 1;
      post("detect", facts);
    }
  }

  function scheduleVerify() {
    if (scanQueued) return;
    scanQueued = true;
    setTimeout(function () {
      scanQueued = false;
      publishVerified();
    }, 0);
  }

  function takeHint(node) {
    if (!node || node.nodeType !== 1) return;
    var type = "";
    try { type = node.getAttribute("type") || ""; } catch (e0) { return; }
    if (type !== "application/rain-media") return;
    var kind = "";
    var raw = "";
    try {
      kind = node.getAttribute("data-rain-kind") || "";
      raw = node.textContent || "";
    } catch (e1) {
      raw = "";
    }
    try { node.remove(); } catch (e2) {}
    // Page-authored state is never a native media report. Detection hints only
    // request a fresh read of real elements in this isolated world.
    if (kind !== "detect") return;
    scheduleVerify();
  }

  function scan(root) {
    if (!root || !root.querySelectorAll) return;
    var nodes;
    try { nodes = root.querySelectorAll('script[type="application/rain-media"]'); } catch (e) { return; }
    for (var i = 0; i < nodes.length; i++) takeHint(nodes[i]);
  }

  var observer = new MutationObserver(function (mutations) {
    for (var i = 0; i < mutations.length; i++) {
      var added = mutations[i] && mutations[i].addedNodes;
      if (!added) continue;
      for (var j = 0; j < added.length; j++) {
        var node = added[j];
        if (!node || node.nodeType !== 1) continue;
        var type = "";
        try { type = node.getAttribute("type") || ""; } catch (e) {}
        if (type === "application/rain-media") takeHint(node);
        else scan(node);
      }
    }
  });

  function start() {
    var root = document.documentElement || document;
    scan(root);
    try { observer.observe(root, { childList: true, subtree: true }); } catch (e) {}
  }

  if (document.documentElement) start();
  else document.addEventListener("DOMContentLoaded", start);
})();
