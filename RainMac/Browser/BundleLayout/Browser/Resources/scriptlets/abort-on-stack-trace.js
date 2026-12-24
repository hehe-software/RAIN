// name: abort-on-stack-trace
// aliases: aost
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var chain = "{{1}}";
    var needle = "{{2}}";
    if (!chain || chain.indexOf('{{') === 0) return;
    var magic = 'rain-' + Math.random().toString(36).slice(2);
    var prev = window.onerror;
    window.onerror = function(msg) {
      if (typeof msg === 'string' && msg.indexOf(magic) !== -1) return true;
      if (typeof prev === 'function') return prev.apply(this, arguments);
    };
    function check() {
      var stack = '';
      try { throw new Error(); } catch (e) { stack = e.stack || ''; }
      if (!needle || needle.indexOf('{{') === 0 || stack.indexOf(needle) !== -1) throw new ReferenceError(magic);
    }
    function trap(obj, parts, i) {
      var p = parts[i];
      if (i === parts.length - 1) {
        var desc = Object.getOwnPropertyDescriptor(obj, p);
        var get = desc && desc.get, val = desc ? desc.value : obj[p];
        try {
          Object.defineProperty(obj, p, {
            configurable: true,
            get: function() { check(); return get ? get.call(obj) : val; },
            set: function(v) { check(); val = v; }
          });
        } catch (e) {}
        return;
      }
      var next = obj[p];
      if (next && (typeof next === 'object' || typeof next === 'function')) trap(next, parts, i + 1);
    }
    trap(window, chain.split('.'), 0);
  } catch (e) {}
})();
