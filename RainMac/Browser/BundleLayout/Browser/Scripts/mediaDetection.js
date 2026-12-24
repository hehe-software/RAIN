// Copyright (c) 2022 The Brave Authors. All rights reserved.
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this file,
// You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Ported from Brave iOS

"use strict";

window.__rain__.execute(function() {
  var timer = null;
  var posted = {};
  var bridge = window[Symbol.for("$<shadow_slot>")];
  if (!bridge) return;

  function isSkipped(url) {
    if (!url || typeof url !== "string") {
      return true;
    }
    var lower = url.toLowerCase();
    return lower.indexOf("blob:") === 0 || lower.indexOf("mediasource:") === 0;
  }

  function resolveURL(value) {
    if (!value) {
      return null;
    }
    try {
      return new URL(value, document.baseURI).href;
    } catch (e) {
      return null;
    }
  }

  function isUsable(url) {
    if (isSkipped(url)) {
      return false;
    }
    if (url === location.href) {
      return false;
    }
    return true;
  }

  function pickSrc(el) {
    var candidates = [el.currentSrc, el.src];
    for (var i = 0; i < candidates.length; i++) {
      var resolved = resolveURL(candidates[i]);
      if (resolved && isUsable(resolved)) {
        return resolved;
      }
    }
    var sources = el.querySelectorAll("source");
    for (var j = 0; j < sources.length; j++) {
      var raw = sources[j].src || sources[j].getAttribute("src");
      var href = resolveURL(raw);
      if (href && isUsable(href)) {
        return href;
      }
    }
    return null;
  }

  function mimeTypeOf(el, src) {
    var sources = el.querySelectorAll("source");
    for (var i = 0; i < sources.length; i++) {
      var href = resolveURL(sources[i].src || sources[i].getAttribute("src"));
      if (href === src && sources[i].type) {
        return sources[i].type;
      }
    }
    if (el instanceof HTMLVideoElement) {
      return "video";
    }
    if (el instanceof HTMLAudioElement) {
      return "audio";
    }
    return "";
  }

  // Live HLS reports Infinity natively; MSE players use a huge finite
  // sentinel instead (2^63 ms, ~292 000 years). Anything past a year is
  // not a duration a user can reach.
  var liveDurationFloor = 365 * 24 * 60 * 60;

  function isLiveDuration(value) {
    return value === Infinity || (typeof value === "number" && value > liveDurationFloor);
  }

  function durationOf(el) {
    var value = el.duration;
    if (typeof value !== "number" || value !== value || !isFinite(value) || value < 0) {
      return null;
    }
    if (value > liveDurationFloor) {
      return null;
    }
    return value;
  }

  // Artwork for the Playlist row: the element's poster, else the page's
  // share image. Absolute http(s) only.
  function posterOf(el, doc) {
    var candidates = [];
    try { if (el.poster) candidates.push(el.poster); } catch (e) {}
    try {
      var top = doc.defaultView && doc.defaultView.top && doc.defaultView.top.document;
      var docs = top ? [top, doc] : [doc];
      for (var d = 0; d < docs.length; d++) {
        var meta = docs[d].querySelector('meta[property="og:image"], meta[name="twitter:image"]');
        if (meta && meta.content) candidates.push(meta.content);
      }
    } catch (e) {}
    for (var i = 0; i < candidates.length; i++) {
      var resolved = resolveURL(candidates[i]);
      if (resolved && /^https?:/i.test(resolved)) return resolved;
    }
    return "";
  }

  function pageTitle() {
    try {
      return window.top.document.title || document.title || "";
    } catch (e) {
      return document.title || "";
    }
  }

  function report(el) {
    var data = payload(el);
    if (!data) {
      return;
    }
    // `live` is part of the key: the loadstart report (duration NaN) and
    // the loadedmetadata report of a live stream (duration Infinity) both
    // carry duration null and would otherwise collapse into one post.
    var key = (data.pageOnly
      ? ("pageOnly\t" + String(data.pageSrc))
      : (data.src + "\t" + String(data.duration)))
      + (data.live ? "\tlive" : "");
    if (posted[key]) {
      return;
    }
    posted[key] = true;
    // The page world has no message handler. The isolated transport reads this.
    var post = window[Symbol.for("$<media_post_slot>")];
    if (typeof post === "function") post("detect", data);
  }

  function payload(el) {
    var src = pickSrc(el);
    var pageOnly = !src;
    if (!src) {
      src = "";
    }
    var doc = el.ownerDocument || document;
    var title = "";
    try {
      title = (doc.defaultView && doc.defaultView.top && doc.defaultView.top.document.title)
        || doc.title
        || pageTitle();
    } catch (e) {
      title = doc.title || pageTitle();
    }
    var name = el.title;
    if (!name) {
      name = title;
    }
    return {
      name: name,
      src: src,
      pageSrc: (doc.location && doc.location.href) || location.href,
      pageTitle: title,
      duration: durationOf(el),
      // Infinity = live stream (HLS without an end): shown in the strip,
      // never offered to the Playlist.
      live: isLiveDuration(el.duration),
      mimeType: mimeTypeOf(el, src),
      poster: posterOf(el, doc),
      detected: true,
      pageOnly: pageOnly
    };
  }

  function isVisible(el) {
    if (!el) {
      return false;
    }
    try {
      var view = (el.ownerDocument && el.ownerDocument.defaultView) || window;
      var style = view.getComputedStyle(el);
      if (!style || style.display === "none" || style.visibility === "hidden") {
        return false;
      }
      if (parseFloat(style.opacity) === 0) {
        return false;
      }
      var rect = el.getBoundingClientRect();
      return rect.width > 0 && rect.height > 0;
    } catch (e) {
      return false;
    }
  }

  function mediaFromNode(node) {
    if (!node) {
      return null;
    }
    if (node instanceof HTMLVideoElement || node instanceof HTMLAudioElement) {
      return node;
    }
    if (node.closest) {
      return node.closest("video, audio");
    }
    return null;
  }

  function mediaAtPointInDocument(doc, x, y) {
    var stack = [];
    try {
      stack = doc.elementsFromPoint(x, y) || [];
    } catch (e) {}
    for (var i = 0; i < stack.length; i++) {
      var node = stack[i];
      var media = mediaFromNode(node);
      if (media && isVisible(media)) {
        var data = payload(media);
        if (data) {
          return data;
        }
      }
      var shadow = null;
      try { shadow = bridge.rootFor(node); } catch (e) {}
      if (shadow) {
        var fromShadow = mediaInShadow(shadow, x, y, 0);
        if (fromShadow) return fromShadow;
      }
      var tag = node.tagName;
      if (tag === "IFRAME" || tag === "FRAME") {
        try {
          var innerDoc = node.contentDocument;
          if (innerDoc) {
            var rect = node.getBoundingClientRect();
            var inner = mediaAtPointInDocument(innerDoc, x - rect.left, y - rect.top);
            if (inner) {
              return inner;
            }
          }
        } catch (e) {}
      }
    }
    return null;
  }

  function mediaInShadow(shadow, x, y, depth) {
    if (!shadow || depth > 8) return null;
    var stack = [];
    try {
      if (shadow.elementsFromPoint) stack = shadow.elementsFromPoint(x, y) || [];
    } catch (e) {}
    for (var i = 0; i < stack.length; i++) {
      var media = mediaFromNode(stack[i]);
      if (media && isVisible(media)) {
        var data = payload(media);
        if (data) return data;
      }
      var nested = null;
      try { nested = bridge.rootFor(stack[i]); } catch (e2) {}
      if (nested && nested !== shadow) {
        var inner = mediaInShadow(nested, x, y, depth + 1);
        if (inner) return inner;
      }
    }
    return null;
  }

  function firstAudioPayload() {
    var docs = [document];
    var frames = document.querySelectorAll("iframe, frame");
    for (var i = 0; i < frames.length; i++) {
      try {
        if (frames[i].contentDocument) {
          docs.push(frames[i].contentDocument);
        }
      } catch (e) {}
    }
    for (var d = 0; d < docs.length; d++) {
      var nodes = bridge.collect(docs[d], "point");
      for (var j = 0; j < nodes.length; j++) {
        if (!(nodes[j] instanceof HTMLAudioElement)) continue;
        var data = payload(nodes[j]);
        if (data) {
          return data;
        }
      }
    }
    return null;
  }

  function mediaAtPoint(x, y) {
    var found = mediaAtPointInDocument(document, x, y);
    if (found) {
      return found;
    }
    return firstAudioPayload();
  }

  window.__rainMediaAtPoint = mediaAtPoint;

  function scan() {
    var nodes = bridge.collect(document, "scan");
    for (var i = 0; i < nodes.length; i++) {
      report(nodes[i]);
    }
  }

  function schedule() {
    if (timer) {
      clearTimeout(timer);
    }
    timer = setTimeout(scan, 300);
  }

  function onMutations(mutations) {
    try { bridge.noteMutations(mutations); } catch (e) {}
    schedule();
  }

  var observer = new MutationObserver(onMutations);
  observer.observe(document, {
    childList: true,
    subtree: true,
    attributes: true,
    attributeFilter: ["src"]
  });

  function onMediaEvent(e) {
    if (e.target instanceof HTMLMediaElement) schedule();
  }
  document.addEventListener("loadedmetadata", onMediaEvent, true);
  document.addEventListener("loadstart", onMediaEvent, true);

  var boundRoots = [];
  function bindRoot(root) {
    if (!root || boundRoots.indexOf(root) !== -1) return;
    boundRoots.push(root);
    try {
      var shadowObserver = new MutationObserver(onMutations);
      shadowObserver.observe(root, {
        childList: true,
        subtree: true,
        attributes: true,
        attributeFilter: ["src"]
      });
    } catch (e) {}
    root.addEventListener("loadedmetadata", onMediaEvent, true);
    root.addEventListener("loadstart", onMediaEvent, true);
    schedule();
  }
  bridge.watch(bindRoot);

  if (document.readyState === "complete" || document.readyState === "interactive") {
    schedule();
  } else {
    document.addEventListener("DOMContentLoaded", schedule);
  }
  window.addEventListener("load", schedule);
});
