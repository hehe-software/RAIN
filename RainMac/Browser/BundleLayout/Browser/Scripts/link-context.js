// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

/* rain-link-context */
"use strict";

(function () {
  var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers["$<link_handler>"];
  if (!handler || window.__rainLinkCapture) return;
  window.__rainLinkCapture = true;
  // One document, one token. Two same-URL iframes do not share it. pagehide unregisters it.
  var frameToken = Math.random().toString(36).slice(2) + "-" + Math.random().toString(36).slice(2);

  var arm = null;
  var sequence = 0;
  window.__rainArmLink = function (nonce, nextSequence, type) {
    if (typeof nonce !== "string" || !nonce || nextSequence <= sequence) return;
    sequence = nextSequence;
    arm = { nonce: nonce, sequence: sequence, type: type };
  };
  // Register the actual WKFrameInfo before any pointer gesture can arm this document.
  window.__rainRegisterLink = function () {
    arm = null;
    handler.postMessage({ ready: true, token: frameToken });
  };
  window.__rainRegisterLink();

  function topPoint(event) {
    var x = event.clientX, y = event.clientY, current = window;
    try {
      while (current !== current.top) {
        var element = current.frameElement;
        if (!element) return null;
        // Public DOM geometry cannot invert arbitrary transformed ancestry safely.
        for (var node = element; node; node = node.parentElement) {
          var style = current.parent.getComputedStyle(node);
          if (style.transform !== "none" || style.perspective !== "none" ||
              (style.rotate && style.rotate !== "none") ||
              (style.scale && style.scale !== "none") ||
              (style.translate && style.translate !== "none") ||
              (style.zoom && style.zoom !== "1" && style.zoom !== "normal")) return null;
        }
        var box = element.getBoundingClientRect();
        x += box.left + element.clientLeft;
        y += box.top + element.clientTop;
        current = current.parent;
      }
      return { x: x, y: y,
        left: current.visualViewport ? current.visualViewport.offsetLeft : 0,
        top: current.visualViewport ? current.visualViewport.offsetTop : 0 };
    } catch (e) { return null; }
  }

  function textOf(node) {
    var raw = "";
    try {
      raw = node.innerText || node.textContent || node.alt || "";
      raw = String(raw);
    } catch (e) {
      raw = "";
    }
    raw = raw.replace(/\s+/g, " ").replace(/^\s+|\s+$/g, "");
    return raw.slice(0, 200);
  }

  function absoluteHref(node) {
    var href = "";
    try {
      if (typeof node.href === "string") href = node.href;
    } catch (e) {
      href = "";
    }
    if (!href || href === "[object SVGAnimatedString]") {
      try {
        var raw = node.getAttribute("href") || "";
        href = raw ? new URL(raw, document.baseURI).href : "";
      } catch (e2) {
        href = "";
      }
    }
    return href;
  }

  function linkFrom(target) {
    var node = target;
    while (node && node !== document) {
      var tag = node.tagName;
      if (tag === "A" || tag === "AREA" || tag === "a" || tag === "area") {
        var href = absoluteHref(node);
        if (!href) return null;
        return { href: href, text: textOf(node) };
      }
      node = node.parentNode;
    }
    return null;
  }

  function frameHref() {
    try { return String(location.href || ""); } catch (e) { return ""; }
  }

  // Trusted pointer events only. A synthetic dispatchEvent is not a gesture.
  // A non-link target tells the native side this gesture is not a link.
  // Only events observed after the native arm can echo that identity.
  function post(event) {
    if (!event || event.isTrusted === false) return;
    var identity = arm && arm.type === event.type ? arm : null;
    if (identity) arm = null;
    var point = topPoint(event);
    var body = {
      frame: frameHref(),
      token: frameToken,
      type: event.type,
      nonce: identity ? identity.nonce : "",
      sequence: identity ? identity.sequence : 0,
      altKey: !!event.altKey,
      shiftKey: !!event.shiftKey,
      metaKey: !!event.metaKey,
      ctrlKey: !!event.ctrlKey,
      x: event.clientX,
      y: event.clientY,
      viewportOffsetLeft: point ? point.left : 0,
      viewportOffsetTop: point ? point.top : 0,
      viewportScale: window.visualViewport ? window.visualViewport.scale : 1
    };
    if (point) { body.pageX = point.x; body.pageY = point.y; }
    var image = event.target;
    if (image && image.tagName === "IMG") {
      var src = image.currentSrc || "";
      try {
        var parsed = new URL(src);
        if (["http:", "https:", "data:"].indexOf(parsed.protocol) >= 0 &&
            new TextEncoder().encode(src).length < 2 * 1024 * 1024) body.image = src;
      } catch (e) {}
    }
    var link = linkFrom(event.target);
    if (link) {
      body.href = link.href;
      body.text = link.text;
    } else {
      body.clear = true;
    }
    try { handler.postMessage(body); } catch (e) {}
    if (event.type === "contextmenu") {
      // A task runs after dispatch, including every page listener that can cancel it.
      setTimeout(function () {
        try {
          handler.postMessage({
            dispatchComplete: true,
            cancelled: event.defaultPrevented,
            frame: body.frame,
            token: body.token,
            type: body.type,
            nonce: body.nonce,
            sequence: body.sequence,
            x: body.x,
            y: body.y
          });
        } catch (e) {}
      }, 0);
    }
  }

  // Navigation and removal both hide the document. A synthetic pagehide is ignored.
  function drop(event) {
    if (!event || event.isTrusted === false) return;
    arm = null;
    try {
      handler.postMessage({
        drop: true,
        frame: frameHref(),
        token: frameToken,
        timeStamp: event.timeStamp || 0,
        x: 0,
        y: 0
      });
    } catch (e) {}
  }

  document.addEventListener("contextmenu", post, true);
  document.addEventListener("mousedown", post, true);
  document.addEventListener("click", post, true);
  window.addEventListener("pagehide", drop, true);
  window.addEventListener("pageshow", function (event) {
    if (event.isTrusted === false || !event.persisted) return;
    // Keep the sequence high-water mark, but never restore an old arm.
    window.__rainRegisterLink();
  }, true);
})();
