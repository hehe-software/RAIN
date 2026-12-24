// name: abort-current-inline-script
// aliases: acs, abort-current-script, acis
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var chain = "{{1}}";
    var needle = "{{2}}";
    if (!chain || chain.indexOf('{{') === 0) return;
    var re = null;
    if (needle && needle.indexOf('{{') !== 0) {
      if (needle.charAt(0) === '/' && needle.lastIndexOf('/') > 0) {
        var k = needle.lastIndexOf('/');
        try { re = new RegExp(needle.slice(1, k), needle.slice(k + 1)); } catch (e) { re = null; }
      }
    }
    var magic = 'rain-' + Math.random().toString(36).slice(2);
    var prev = window.onerror;
    window.onerror = function(msg) {
      if (typeof msg === 'string' && msg.indexOf(magic) !== -1) return true;
      if (typeof prev === 'function') return prev.apply(this, arguments);
    };
    function hit() {
      var s = document.currentScript;
      if (!s || s.src) return;
      var text = s.textContent || '';
      if (re) { if (!re.test(text)) return; }
      else if (needle && needle.indexOf('{{') !== 0 && text.indexOf(needle) === -1) return;
      throw new ReferenceError(magic);
    }
    function trap(obj, parts, i) {
      var p = parts[i];
      var desc = Object.getOwnPropertyDescriptor(obj, p);
      var last = i === parts.length - 1;
      if (last) {
        var get = desc && desc.get, val = desc ? desc.value : obj[p];
        try {
          Object.defineProperty(obj, p, {
            configurable: true,
            get: function() { hit(); return get ? get.call(obj) : val; },
            set: function(v) { hit(); val = v; }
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
