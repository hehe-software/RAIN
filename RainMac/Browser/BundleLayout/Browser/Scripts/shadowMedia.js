// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//
//  shadowMedia.js
//  Rain
//
//  Shadow roots for mediaObserver.js and mediaDetection.js. Open roots are
//  walked only when a light-DOM query finds nothing new, or a mutation queued
//  a subtree. Closed roots come from attachShadow's return value. The bridge
//  lives on a non-enumerable symbol keyed by this launch's token prefix.
//

"use strict";

(function () {
  var rainWrap = $<native_helper>;
  var slot = Symbol.for("$<shadow_slot>");
  try {
    if (window[slot]) return;
  } catch (e0) {}

  var bridge;
  try {
    bridge = createBridge();
  } catch (e1) {
    bridge = inertBridge();
  }
  try {
    Object.defineProperty(window, slot, {
      enumerable: false,
      configurable: false,
      writable: false,
      value: bridge
    });
  } catch (e2) {
    try { window[slot] = bridge; } catch (e3) {}
  }

  function inertBridge() {
    return {
      watch: function() {},
      noteMutations: function() {},
      rootFor: function(el) {
        try { return (el && el.shadowRoot) || null; } catch (e) { return null; }
      },
      collect: function(root) {
        return queryList(root || document);
      }
    };
  }

  function queryList(root) {
    var out = [];
    try {
      var nodes = root.querySelectorAll("video, audio");
      for (var i = 0; i < nodes.length; i++) out.push(nodes[i]);
    } catch (e) {}
    return out;
  }

  function createBridge() {
    var shadowRoots = [];
    var rootByHost = typeof WeakMap === "function" ? new WeakMap() : null;
    var watchers = [];
    var pending = [];
    var lightSeen = [];
    var didWalk = false;
    var forceFull = false;
    var walkStamp = 0;
    var collecting = false;

    function openShadow(el) {
      try { return el && el.shadowRoot ? el.shadowRoot : null; } catch (e) { return null; }
    }

    function adopt(host, root) {
      if (!root || shadowRoots.indexOf(root) !== -1) return;
      var owner = null;
      try { owner = host && host.ownerDocument; } catch (e) {}
      if (owner && owner !== document) return;
      shadowRoots.push(root);
      if (host && rootByHost) {
        try { rootByHost.set(host, root); } catch (e2) {}
      }
      for (var i = 0; i < watchers.length; i++) {
        try { watchers[i](root); } catch (e3) {}
      }
    }

    function noteMutations(mutations) {
      if (!mutations) return;
      for (var i = 0; i < mutations.length; i++) {
        var added = mutations[i] && mutations[i].addedNodes;
        if (!added) continue;
        for (var j = 0; j < added.length; j++) {
          var node = added[j];
          if (!node || node.nodeType !== 1) continue;
          if (pending.indexOf(node) === -1) pending.push(node);
          // The added node itself is cheap to check. Descendants wait for
          // the gated walk so a busy page does not querySelectorAll("*").
          var shadow = openShadow(node);
          if (shadow) adopt(node, shadow);
        }
      }
      if (pending.length > 200) {
        pending.length = 0;
        forceFull = true;
      }
    }

    function walkOpen(node, depth) {
      if (!node || depth > 16) return;
      if (node.nodeType === 1) {
        var own = openShadow(node);
        if (own) {
          adopt(node, own);
          walkOpen(own, depth + 1);
        }
      }
      var hosts = null;
      try { hosts = node.querySelectorAll ? node.querySelectorAll("*") : null; } catch (e) { return; }
      if (!hosts) return;
      for (var i = 0; i < hosts.length; i++) {
        var shadow = openShadow(hosts[i]);
        if (!shadow) continue;
        adopt(hosts[i], shadow);
        walkOpen(shadow, depth + 1);
      }
    }

    function drain(scope) {
      if (!didWalk || forceFull) {
        walkOpen(scope, 0);
        didWalk = true;
        forceFull = false;
        pending.length = 0;
        return;
      }
      if (!pending.length) return;
      var batch = pending.splice(0, pending.length);
      for (var i = 0; i < batch.length; i++) walkOpen(batch[i], 0);
    }

    // Skip the "*" walk while the light DOM is still producing new media.
    // A burst of both scripts (observer, then detection) shares one decision.
    function allowWalk(lightNodes) {
      var now = Date.now();
      if (now - walkStamp < 250) return false;
      walkStamp = now;
      var anyNew = false;
      for (var i = 0; i < lightNodes.length; i++) {
        if (lightSeen.indexOf(lightNodes[i]) === -1) {
          if (lightSeen.length > 1000) lightSeen.shift();
          lightSeen.push(lightNodes[i]);
          anyNew = true;
        }
      }
      if (anyNew) return false;
      return !didWalk || forceFull || pending.length > 0;
    }

    function appendMedia(out, seen, node) {
      if (!node || !node.querySelectorAll) return;
      var found = null;
      try { found = node.querySelectorAll("video, audio"); } catch (e) { return; }
      for (var i = 0; i < found.length; i++) {
        if (seen.indexOf(found[i]) !== -1) continue;
        seen.push(found[i]);
        out.push(found[i]);
      }
    }

    function pureWalk(node, out, seen, depth) {
      if (!node || depth > 16) return;
      appendMedia(out, seen, node);
      var hosts = null;
      try { hosts = node.querySelectorAll ? node.querySelectorAll("*") : null; } catch (e) { return; }
      if (!hosts) return;
      for (var i = 0; i < hosts.length; i++) {
        var shadow = openShadow(hosts[i]);
        if (shadow) pureWalk(shadow, out, seen, depth + 1);
      }
    }

    function belongs(scope, shadow) {
      var host = null;
      try { host = shadow.host; } catch (e) { return false; }
      if (!host) return false;
      if (!scope || scope.nodeType === 9) return host.ownerDocument === (scope || document);
      try { return scope.contains(host); } catch (e2) { return false; }
    }

    function collect(root, why) {
      if (collecting) return queryList(root || document);
      collecting = true;
      try {
        return collectNow(root, why);
      } finally {
        collecting = false;
      }
    }

    function collectNow(root, why) {
      root = root || document;
      if (root.nodeType === 9 && root !== document) {
        var foreign = [];
        var foreignSeen = [];
        pureWalk(root, foreign, foreignSeen, 0);
        return foreign;
      }
      var out = [];
      var seen = [];
      appendMedia(out, seen, root);
      if (why === "point" || (why === "scan" && allowWalk(out))) drain(root);
      for (var i = 0; i < shadowRoots.length; i++) {
        if (belongs(root, shadowRoots[i])) appendMedia(out, seen, shadowRoots[i]);
      }
      return out;
    }

    function rootFor(el) {
      if (!el || el.nodeType !== 1) return null;
      var open = openShadow(el);
      if (open) return open;
      if (!rootByHost) return null;
      try { return rootByHost.get(el) || null; } catch (e) { return null; }
    }

    function watch(fn) {
      if (typeof fn !== "function") return;
      watchers.push(fn);
      for (var i = 0; i < shadowRoots.length; i++) {
        try { fn(shadowRoots[i]); } catch (e) {}
      }
    }

    function patchAttach() {
      var proto = window.Element && Element.prototype;
      if (!proto || typeof proto.attachShadow !== "function") return;
      var desc = null;
      try { desc = Object.getOwnPropertyDescriptor(proto, "attachShadow"); } catch (e) {}
      var native = desc && typeof desc.value === "function" ? desc.value : proto.attachShadow;
      if (typeof native !== "function") return;
      // Prints as the native function (nativeMask.js), with its name and length.
      var wrapper = rainWrap(function(init) {
        var root = native.apply(this, arguments);
        try { adopt(this, root); } catch (err) {}
        return root;
      }, native);
      try {
        if (desc && desc.configurable) {
          Object.defineProperty(proto, "attachShadow", {
            configurable: desc.configurable,
            enumerable: desc.enumerable,
            writable: desc.writable,
            value: wrapper
          });
        } else {
          proto.attachShadow = wrapper;
        }
      } catch (e2) {
        try { proto.attachShadow = wrapper; } catch (e3) {}
      }
    }

    patchAttach();
    var api = {
      watch: watch,
      noteMutations: noteMutations,
      rootFor: rootFor,
      collect: collect
    };
    try { Object.freeze(api); } catch (e) {}
    return api;
  }
})();
