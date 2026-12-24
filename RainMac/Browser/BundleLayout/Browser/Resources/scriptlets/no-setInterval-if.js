// name: no-setInterval-if
// aliases: nosiif
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var needle = "{{1}}";
    var delayNeedle = "{{2}}";
    var orig = window.setInterval;
    window.setInterval = rainWrap(function(fn, delay) {
      var text = typeof fn === 'string' ? fn : (fn && fn.toString()) || '';
      var hit = needle && needle.indexOf('{{') !== 0 && text.indexOf(needle) !== -1;
      var delayHit = delayNeedle && delayNeedle.indexOf('{{') !== 0 && String(delay || 0) === delayNeedle;
      if (hit || delayHit) return 0;
      return orig.apply(this, arguments);
    }, orig);
  } catch (e) {}
})();
