// Copyright (c) 2022 The Brave Authors. All rights reserved.
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this file,
// You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Ported from Brave iOS RequestBlockingScript.js

"use strict";

(function() {
  var rainWrap = $<native_helper>;
  var construct = Reflect.construct;
  if (!window.__rain__) {
    return;
  }
  if (window.__rainRequestBlocking) {
    return;
  }
  Object.defineProperty(window, "__rainRequestBlocking", {
    enumerable: false,
    configurable: false,
    writable: false,
    value: true
  });

  window.__rain__.execute(function() {
    var CACHE_CAP = 500;
    var blockingCache = new Map();
    var inflight = new Map();

    var EventConstructor = CustomEvent;
    var dispatch = document.dispatchEvent.bind(document);
    var listen = document.addEventListener.bind(document);
    var listenWindow = window.addEventListener.bind(window);
    var schedule = setTimeout.bind(window);
    var cancel = clearTimeout.bind(window);
    var requestEvent = "rain-req-$<event_prefix>";
    var replyEvent = "rain-rep-$<event_prefix>";
    var invalidateEvent = "rain-inv-$<event_prefix>";
    var pending = new Map();
    var nextID = 0;
    var observedURLs = new Set();
    var OBSERVED_CAP = 400;
    function invalidate() { blockingCache.clear(); observedURLs.clear(); }
    listen(invalidateEvent, invalidate, true);
    listenWindow("pagehide", function(e) { if (e.isTrusted) invalidate(); }, true);
    listenWindow("pageshow", function(e) { if (e.isTrusted && e.persisted) invalidate(); }, true);
    listen(replyEvent, function(e) {
      var d = e.detail;
      if (!d || typeof d.id !== "string") return;
      var item = pending.get(d.id);
      if (!item) return;
      pending.delete(d.id); cancel(item.timer);
      if (typeof d.blocked === "boolean") item.resolve(d.blocked);
      else item.reject(new Error(d.error || "invalid"));
    }, true);
    function postRequest(body) {
      return new Promise(function(resolve, reject) {
        var id = "q" + (++nextID).toString(36);
        var timer = schedule(function() { pending.delete(id); reject(new Error("timeout")); }, 3000);
        pending.set(id, {resolve: resolve, reject: reject, timer: timer});
        dispatch(new EventConstructor(requestEvent, {detail: {id: id, url: body.resourceURL,
          type: body.resourceType, observed: !!body.observed}}));
      });
    }

    function shouldIgnore(url) {
      var protocol = url.protocol;
      return protocol === "data:" || protocol === "blob:" || protocol === "about:" || protocol === "javascript:";
    }

    function cacheGet(href) {
      if (!blockingCache.has(href)) {
        return undefined;
      }
      var value = blockingCache.get(href);
      blockingCache.delete(href);
      blockingCache.set(href, value);
      return value;
    }

    function cacheSet(href, blocked) {
      if (blockingCache.has(href)) {
        blockingCache.delete(href);
      }
      blockingCache.set(href, blocked);
      while (blockingCache.size > CACHE_CAP) {
        var oldest = blockingCache.keys().next().value;
        blockingCache.delete(oldest);
      }
    }

    function resolveURL(value) {
      // about:blank/srcdoc descendants inherit a base URL even though their
      // location cannot resolve relative URLs. Match fetch's document base.
      return new URL(value, document.baseURI);
    }

    function sendMessage(resourceURL, resourceType) {
      var href = resourceURL.href;
      var cached = cacheGet(href);
      if (cached !== undefined) {
        return Promise.resolve(cached);
      }
      if (inflight.has(href)) {
        return inflight.get(href);
      }
      var pending = postRequest({
        resourceURL: href,
        resourceType: resourceType
      }).then(function(blocked) {
        inflight.delete(href);
        var flag = blocked === true;
        if (typeof blocked === "boolean") cacheSet(href, flag);
        return flag;
      }, function() {
        inflight.delete(href);
        return false;
      });
      inflight.set(href, pending);
      return pending;
    }

    var originalFetch = window.fetch;
    window.fetch = rainWrap(function() {
      var resource = arguments[0];
      var urlString;
      if (typeof resource === "string") {
        urlString = resource;
      } else if (typeof Request !== "undefined" && resource instanceof Request) {
        urlString = resource.url;
      } else if (typeof URL !== "undefined" && resource instanceof URL) {
        urlString = resource.href;
      } else {
        return originalFetch.apply(this, arguments);
      }
      var url;
      try {
        url = resolveURL(urlString);
      } catch (e) {
        return originalFetch.apply(this, arguments);
      }
      if (shouldIgnore(url)) {
        return originalFetch.apply(this, arguments);
      }
      var args = arguments;
      var target = this;
      return sendMessage(url, "xmlhttprequest").then(function(blocked) {
        if (blocked) {
          return Promise.reject(new TypeError("Failed to fetch"));
        }
        return originalFetch.apply(target, args);
      });
    }, originalFetch);

    var localURLProp = Symbol("url");
    var originalOpen = XMLHttpRequest.prototype.open;
    XMLHttpRequest.prototype.open = rainWrap(function() {
      var isAsync = arguments[2];
      if (isAsync !== undefined && !isAsync) {
        return originalOpen.apply(this, arguments);
      }
      this[localURLProp] = arguments[1];
      return originalOpen.apply(this, arguments);
    }, originalOpen);

    var originalSend = XMLHttpRequest.prototype.send;
    XMLHttpRequest.prototype.send = rainWrap(function() {
      if (this[localURLProp] === undefined) {
        return originalSend.apply(this, arguments);
      }
      var resourceURL;
      try {
        resourceURL = resolveURL(this[localURLProp]);
      } catch (e) {
        return originalSend.apply(this, arguments);
      }
      if (shouldIgnore(resourceURL)) {
        return originalSend.apply(this, arguments);
      }
      var xhr = this;
      var args = arguments;
      sendMessage(resourceURL, "xmlhttprequest").then(function(blocked) {
        if (!blocked) {
          originalSend.apply(xhr, args);
          return;
        }
        try {
          Object.defineProperties(xhr, {
            readyState: { configurable: true, get: function() { return 4; } },
            status: { configurable: true, get: function() { return 0; } },
            statusText: { configurable: true, get: function() { return ""; } },
            response: { configurable: true, get: function() { return ""; } },
            responseText: { configurable: true, get: function() { return ""; } }
          });
        } catch (e) {}
        xhr.dispatchEvent(new Event("readystatechange"));
        xhr.dispatchEvent(new ProgressEvent("error"));
        xhr.dispatchEvent(new ProgressEvent("loadend"));
      });
    }, originalSend);

    if (typeof navigator.sendBeacon === "function") {
      var originalSendBeacon = navigator.sendBeacon.bind(navigator);
      Navigator.prototype.sendBeacon = rainWrap(function(url, data) {
        var resourceURL;
        try {
          resourceURL = resolveURL(url);
        } catch (e) {
          return originalSendBeacon(url, data);
        }
        if (shouldIgnore(resourceURL)) {
          return originalSendBeacon(url, data);
        }
        var href = resourceURL.href;
        var cached = cacheGet(href);
        if (cached === true) {
          return false;
        }
        if (cached === false) {
          return originalSendBeacon(url, data);
        }
        if (inflight.has(href)) {
          return false;
        }
        sendMessage(resourceURL, "ping").then(function(blocked) {
          if (!blocked) {
            try {
              originalSendBeacon(url, data);
            } catch (e) {}
          }
        });
        return false;
      }, Navigator.prototype.sendBeacon);
    }

    var OriginalWebSocket = window.WebSocket;
    if (typeof OriginalWebSocket === "function") {
      // A Proxy keeps the native name, length, constants and prototype; nativeMask.js prints it.
      var WrappedWebSocket = rainWrap(new Proxy(OriginalWebSocket, {
        construct: function(target, args, newTarget) {
          var resourceURL;
          try {
            resourceURL = resolveURL(args[0]);
          } catch (e) {
            return construct(target, args, newTarget);
          }
          if (shouldIgnore(resourceURL)) {
            return construct(target, args, newTarget);
          }
          var cached = cacheGet(resourceURL.href);
          if (cached === true) {
            throw new DOMException("SecurityError");
          }
          var ws = construct(target, args, newTarget);
          if (cached !== false) {
            sendMessage(resourceURL, "websocket").then(function(blocked) {
              if (blocked) {
                try {
                  ws.close();
                } catch (e) {}
              }
            });
          }
          return ws;
        }
      }), OriginalWebSocket, "proxy");
      try {
        Object.defineProperty(OriginalWebSocket.prototype, "constructor", {
          configurable: true, enumerable: false, writable: true, value: WrappedWebSocket
        });
      } catch (e) {}
      window.WebSocket = WrappedWebSocket;
    }

    function reportObserved(resourceURL, resourceType, attempt) {
      var href = resourceURL.href;
      if (observedURLs.has(href) || observedURLs.size >= OBSERVED_CAP) return;
      var origin = "";
      try { origin = location.origin; } catch (e) { return; }
      if (!origin || origin === "null") return;
      observedURLs.add(href);
      var pending;
      try {
        pending = postRequest({
          resourceURL: href,
          resourceType: resourceType,
          observed: true
        });
      } catch (e) {
        observedURLs.delete(href);
        return;
      }
      if (!pending || typeof pending.then !== "function") return;
      pending.then(function(decision) {
        if (decision === "unready" && attempt < 4) {
          observedURLs.delete(href);
          window.setTimeout(function() {
            reportObserved(resourceURL, resourceType, attempt + 1);
          }, 400 * (attempt + 1));
        }
      }, function(error) {
        observedURLs.delete(href);
        if (attempt < 4 && /unready/.test(error && error.message || "")) {
          schedule(function() { reportObserved(resourceURL, resourceType, attempt + 1); }, 400 * (attempt + 1));
        }
      });
    }

    function resourceKind(el) {
      if (!el || el.nodeType !== 1) return "";
      var tag = el.tagName;
      if (tag === "SCRIPT") return "script";
      if (tag === "IMG") return "image";
      if (tag === "IFRAME") return "sub_frame";
      if (tag === "LINK") {
        var rel = String(el.rel || (el.getAttribute && el.getAttribute("rel")) || "").toLowerCase();
        if (rel.indexOf("stylesheet") === -1) return "";
        return "stylesheet";
      }
      if (tag === "VIDEO" || tag === "AUDIO" || tag === "SOURCE") return "media";
      if (tag === "EMBED" || tag === "OBJECT") return "object";
      return "";
    }

    function resourceAddress(el) {
      if (el.currentSrc) return el.currentSrc;
      if (!el.getAttribute) return "";
      return el.getAttribute("src") || el.getAttribute("href") || el.getAttribute("data") || "";
    }

    function reportElement(el, kind) {
      var type = kind || resourceKind(el);
      if (!type) return;
      var raw = resourceAddress(el);
      if (!raw) return;
      var url;
      try { url = resolveURL(raw); } catch (e) { return; }
      if (shouldIgnore(url)) return;
      reportObserved(url, type, 0);
    }

    function elementAlreadyFailed(el) {
      var tag = el.tagName;
      if (tag === "IMG") return !!(el.complete && el.naturalWidth === 0 && resourceAddress(el));
      if (tag === "VIDEO" || tag === "AUDIO" || tag === "SOURCE") return !!el.error;
      return false;
    }

    function scanFailedResources(root) {
      if (!root || !root.querySelectorAll) return;
      var nodes = root.querySelectorAll("img,video,audio,source");
      var n = nodes.length > 200 ? 200 : nodes.length;
      for (var i = 0; i < n; i++) {
        if (elementAlreadyFailed(nodes[i])) reportElement(nodes[i]);
      }
    }

    window.addEventListener("error", function(event) {
      var el = event.target;
      if (!el || el === window || el.nodeType !== 1) return;
      reportElement(el);
    }, true);

    var NativeImage = window.Image;
    if (typeof NativeImage === "function") {
      // Detached images never reach the window error listener, so keep a constructor hook.
      window.Image = rainWrap(new Proxy(NativeImage, {
        construct: function(target, args, newTarget) {
          var img = construct(target, args, newTarget);
          img.addEventListener("error", function() {
            reportElement(img, "image");
          });
          return img;
        }
      }), NativeImage, "proxy");
    }

    scanFailedResources(document);
    if (document.readyState === "loading") {
      document.addEventListener("DOMContentLoaded", function() {
        scanFailedResources(document);
      }, { once: true });
    }
    window.addEventListener("load", function() {
      scanFailedResources(document);
    }, { once: true });
  });
})();
