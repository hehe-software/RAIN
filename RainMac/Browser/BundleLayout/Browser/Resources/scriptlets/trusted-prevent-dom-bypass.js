// name: trusted-prevent-dom-bypass
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Arguments: first, the method to intercept, as a dotted path from window
// (for example Node.prototype.appendChild); second, optionally, a dotted path
// whose current value is given to every new same-origin browsing context the
// call creates (for example fetch or JSON.parse). Without the second, the new
// frame's contentWindow answers with this window.
//
// Pages can take a pristine fetch, Request or JSON.parse from a fresh
// about:blank iframe and so step around the page's scriptlets. After the
// intercepted call returns, this hands each new frame the page's values.
// Written for Rain from the documented behaviour (2026-11-12, task 3b.8).
(function() {
  try {
    var methodPath = "{{1}}";
    var targetPath = "{{2}}";
    if (!methodPath || rainUnreplaced(methodPath)) return;
    if (rainUnreplaced(targetPath)) targetPath = '';
    var parts = methodPath.split('.');
    var name = parts.pop();
    var holder = window;
    for (var i = 0; i < parts.length; i++) {
      if (holder == null) return;
      holder = holder[parts[i]];
    }
    if (holder == null || typeof holder[name] !== 'function') return;
    var original = holder[name];

    function frameWindow(el) {
      try {
        var win = el.contentWindow;
        if (!win || win === window) return null;
        var href = win.location.href;
        if (href !== 'about:blank' && href !== window.location.href) return null;
        return win;
      } catch (e) {
        return null;
      }
    }
    function forward(el) {
      var win = frameWindow(el);
      if (!win) return;
      if (!targetPath) {
        try { Object.defineProperty(el, 'contentWindow', { configurable: true, get: function() { return window; } }); } catch (e) {}
        return;
      }
      var chain = targetPath.split('.');
      var last = chain.pop();
      var from = window, to = win;
      for (var c = 0; c < chain.length; c++) {
        if (from == null || to == null) return;
        from = from[chain[c]];
        to = to[chain[c]];
      }
      if (from == null || to == null) return;
      try {
        to[last] = from[last];
        if (to[last] !== from[last]) {
          Object.defineProperty(to, last, { configurable: true, writable: true, value: from[last] });
        }
      } catch (e) {}
    }
    function framesIn(node, out) {
      if (!node || node.nodeType !== 1 && node.nodeType !== 11) return;
      if (node.nodeType === 1 && 'contentWindow' in node) out.push(node);
      if (typeof node.querySelectorAll === 'function') {
        var nested = node.querySelectorAll('iframe, frame, object, embed');
        for (var n = 0; n < nested.length; n++) out.push(nested[n]);
      }
    }

    holder[name] = rainProxy(original, {
      apply: function(target, thisArg, args) {
        // Collect first: an appended fragment is empty once its children have moved.
        var frames = [];
        try { for (var a = 0; a < args.length; a++) framesIn(args[a], frames); } catch (e) {}
        var result = Reflect.apply(target, thisArg, args);
        try { for (var f = 0; f < frames.length; f++) forward(frames[f]); } catch (e) {}
        return result;
      }
    });
  } catch (e) {}
})();
