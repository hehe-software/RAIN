// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// Rain replaces some page functions (fetch, timers, XMLHttpRequest and others) to
// block requests and run filter-list rules. A page can tell a replaced function from
// a native one by printing it, and WebKit prints even a Proxy differently
// ("function ProxyObject"). This installs one Function.prototype.toString that prints
// each registered replacement as the function it replaced. It runs first in every
// frame's page world. The other scripts register through `nativeHelper.js`, by
// calling this function with a per-launch token as `this`, so no global is needed.
(function() {
  "use strict";
  var TOKEN = "$<native_token>";
  var nativeToString = Function.prototype.toString;
  var apply = Reflect.apply;
  var known = new WeakMap();
  var get = WeakMap.prototype.get;
  var set = WeakMap.prototype.set;
  var has = WeakMap.prototype.has;
  var describe = Object.getOwnPropertyDescriptor;
  var define = Object.defineProperty;
  // A same-origin parent knows the replacements made in its own realm, and a page
  // can print them with this frame's toString.
  var up = null;
  try {
    if (window.parent !== window) up = window.parent.Function.prototype.toString;
  } catch (e) {}

  // `native` is the realm's own toString: it prints what isn't registered and throws
  // that realm's TypeError for a value that isn't a function.
  function makeMask(native, parent) {
    return {
      toString() {
        if (this === TOKEN) {
          register(arguments[0], arguments[1]);
          return undefined;
        }
        if (typeof this === "function") {
          var text = apply(get, known, [this]);
          if (text !== undefined) return text;
          if (parent) {
            try { return apply(parent, this, []); } catch (e) {}
          }
        }
        return apply(native, this, []);
      }
    }.toString;
  }

  function register(replacement, original) {
    if (typeof replacement !== "function") return;
    var text = typeof original === "string" ? original : apply(mask, original, []);
    apply(set, known, [replacement, text]);
    // A parent frame can print this frame's functions too.
    if (up) {
      try { apply(up, TOKEN, [replacement, text]); } catch (e) {}
    }
  }

  function install(prototype, replacement, native) {
    register(replacement, apply(native, native, []));
    var descriptor = describe(prototype, "toString");
    define(prototype, "toString", {
      configurable: descriptor.configurable,
      enumerable: descriptor.enumerable,
      writable: descriptor.writable,
      value: replacement
    });
  }

  var mask = makeMask(nativeToString, up);
  try {
    install(Function.prototype, mask, nativeToString);
  } catch (e) {
    return;
  }

  // A frame's first, empty document gets no user scripts until it navigates (a frame
  // with `src` or `srcdoc`, or one that can't run scripts), so its toString would print
  // this page's replacements as they are. Give that realm a mask when the page reaches
  // for it. The usual way in is `contentWindow` or `contentDocument`.
  var rainWrap = $<native_helper>;
  function cover(frameWindow) {
    try {
      if (!frameWindow || frameWindow === window) return;
      var prototype = frameWindow.Function.prototype;
      var current = prototype.toString;
      if (typeof current !== "function" || apply(has, known, [current])) return;
      install(prototype, makeMask(current, mask), current);
    } catch (e) {}
  }
  ["HTMLIFrameElement", "HTMLFrameElement", "HTMLObjectElement"].forEach(function(name) {
    var owner = window[name] && window[name].prototype;
    if (!owner) return;
    ["contentWindow", "contentDocument"].forEach(function(key) {
      try {
        var descriptor = describe(owner, key);
        if (!descriptor || typeof descriptor.get !== "function" || !descriptor.configurable) return;
        var native = descriptor.get;
        define(owner, key, {
          configurable: descriptor.configurable,
          enumerable: descriptor.enumerable,
          get: rainWrap(function() {
            var value = apply(native, this, []);
            cover(key === "contentWindow" ? value : value && value.defaultView);
            return value;
          }, native),
          set: descriptor.set
        });
      } catch (e) {}
    });
  });
})();
