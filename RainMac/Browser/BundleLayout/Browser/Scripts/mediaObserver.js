// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//
//  mediaObserver.js
//  Rain
//
//  Original work.
//

"use strict";

(function() {
  var rainWrap = $<native_helper>;
  if (!window.__rain__) {
    return;
  }
  if (window.__rainMediaObserver) {
    return;
  }
  Object.defineProperty(window, "__rainMediaObserver", {
    enumerable: false,
    configurable: false,
    writable: false,
    value: true
  });

  window.__rain__.execute(function() {
    // Diagnostics: remember who called pause() last (page scripts run in
    // this same world, so the prototype wrap sees the site's own calls).
    var lastPauseOrigin = "";
    try {
      var nativePause = HTMLMediaElement.prototype.pause;
      HTMLMediaElement.prototype.pause = rainWrap(function() {
        try {
          var stack = (new Error()).stack || "";
          // Past this function, the native apply and the replacement that calls it.
          var frames = stack.split("\n").slice(3, 6).map(function(line) {
            return line.replace(/\?[^\s)]*/g, "").replace(/^\s+/, "").slice(0, 90);
          });
          lastPauseOrigin = frames.join(" < ");
        } catch (err) {
          lastPauseOrigin = "?";
        }
        return nativePause.apply(this, arguments);
      }, nativePause);
    } catch (err) {}

    function detail(el) {
      var parts = [];
      try {
        parts.push("t=" + Math.round((el.currentTime || 0) * 10) / 10);
        parts.push("rs=" + el.readyState);
        parts.push("ns=" + el.networkState);
        parts.push("err=" + (el.error ? el.error.code : 0));
        parts.push("hidden=" + (document.hidden ? 1 : 0));
        parts.push("src=" + ((el.currentSrc || "").indexOf("blob:") === 0 ? "blob" : "url"));
      } catch (err) {}
      return parts.join(" ");
    }

    var bridge = window[Symbol.for("$<shadow_slot>")];
    if (!bridge) return;
    // A slotted light-DOM element can show up on both the shadow root and
    // the document. One event object, one report.
    var seenMediaEvents = typeof WeakSet === "function" ? new WeakSet() : null;
    var events = ["play", "playing", "pause", "ended", "waiting", "stalled", "error", "abort", "emptied"];
    var bindings = [];
    for (var i = 0; i < events.length; i++) {
      (function(event) {
        var handler = function(e) {
          if (!(e.target instanceof HTMLMediaElement)) {
            return;
          }
          if (seenMediaEvents) {
            try {
              if (seenMediaEvents.has(e)) return;
              seenMediaEvents.add(e);
            } catch (err) {}
          }
          if (event === "play" || event === "playing") {
            window.__rainMediaTarget = e.target;
          }
          var info = detail(e.target);
          if (event === "pause") {
            info += " origin=" + (lastPauseOrigin || "native/none");
            lastPauseOrigin = "";
          }
          var post = window[Symbol.for("$<media_post_slot>")];
          if (typeof post === "function") post("media", { event: event, detail: info });
        };
        bindings.push({ event: event, handler: handler });
      })(events[i]);
    }

    function bindTarget(target) {
      for (var n = 0; n < bindings.length; n++) {
        target.addEventListener(bindings[n].event, bindings[n].handler, true);
      }
    }
    bindTarget(document);

    var boundRoots = [];
    function bindRoot(root) {
      if (!root || boundRoots.indexOf(root) !== -1) return;
      boundRoots.push(root);
      bindTarget(root);
    }
    bridge.watch(bindRoot);

    var discoverTimer = null;
    function scheduleDiscover() {
      if (discoverTimer) clearTimeout(discoverTimer);
      discoverTimer = setTimeout(function() {
        discoverTimer = null;
        try { bridge.collect(document, "scan"); } catch (err) {}
      }, 300);
    }
    try {
      var discoverObserver = new MutationObserver(function(mutations) {
        try { bridge.noteMutations(mutations); } catch (err) {}
        scheduleDiscover();
      });
      discoverObserver.observe(document, { childList: true, subtree: true });
    } catch (err) {}
    if (document.readyState === "complete" || document.readyState === "interactive") {
      scheduleDiscover();
    } else {
      document.addEventListener("DOMContentLoaded", scheduleDiscover);
    }
    window.addEventListener("load", scheduleDiscover);
  });
})();
