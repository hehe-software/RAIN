// name: abort-on-property-write
// aliases: aopw
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var chain = "{{1}}";
    if (!chain || chain.indexOf('{{') === 0) return;
    var magic = 'rain-' + Math.random().toString(36).slice(2);
    var prev = window.onerror;
    window.onerror = function(msg) {
      if (typeof msg === 'string' && msg.indexOf(magic) !== -1) return true;
      if (typeof prev === 'function') return prev.apply(this, arguments);
    };
    function abort() { throw new ReferenceError(magic); }
    function trap(obj, parts, i) {
      var p = parts[i];
      if (i === parts.length - 1) {
        var cur = obj[p];
        try {
          Object.defineProperty(obj, p, { configurable: true, get: function() { return cur; }, set: abort });
        } catch (e) {}
        return;
      }
      var next = obj[p];
      if (next && (typeof next === 'object' || typeof next === 'function')) { trap(next, parts, i + 1); return; }
      try {
        Object.defineProperty(obj, p, {
          configurable: true,
          get: function() { return next; },
          set: function(v) {
            next = v;
            if (v && (typeof v === 'object' || typeof v === 'function')) trap(v, parts, i + 1);
          }
        });
      } catch (e) {}
    }
    trap(window, chain.split('.'), 0);
  } catch (e) {}
})();
