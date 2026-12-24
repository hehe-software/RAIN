// Copyright (c) 2022 The Brave Authors. All rights reserved.
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this file,
// You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Ported from Brave iOS CookieControlScript.js. Setter no-op only;
// localStorage and sessionStorage are left untouched.

"use strict";

(function() {
  if (!window.__rain__) {
    return;
  }
  var payload = $<payload>;
  if (!payload || payload.cookies !== "all") {
    return;
  }
  if (window.__rainCookieBlock) {
    return;
  }
  Object.defineProperty(window, "__rainCookieBlock", {
    enumerable: false,
    configurable: false,
    writable: false,
    value: true
  });

  window.__rain__.execute(function() {
    var desc = Object.getOwnPropertyDescriptor(Document.prototype, "cookie") ||
      Object.getOwnPropertyDescriptor(HTMLDocument.prototype, "cookie");
    if (!desc || !desc.configurable) {
      return;
    }
    var getter = desc.get;
    Object.defineProperty(document, "cookie", {
      configurable: true,
      enumerable: true,
      get: getter ? function() { return getter.call(document); } : function() { return ""; },
      set: function() {}
    });
  });
})();
