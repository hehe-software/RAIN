// name: nano-setInterval-booster
// aliases: nano-sib
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var needle = "{{1}}";
    var delayNeedle = "{{2}}";
    var boostRaw = "{{3}}";
    var boost = parseFloat(boostRaw);
    if (!isFinite(boost) || boost <= 0) boost = 0.05;
    var orig = window.setInterval;
    window.setInterval = rainWrap(function(fn, delay) {
      var text = typeof fn === 'string' ? fn : (fn && fn.toString()) || '';
      var d = delay || 0;
      var hit = !needle || needle.indexOf('{{') === 0 || text.indexOf(needle) !== -1;
      var delayHit = !delayNeedle || delayNeedle.indexOf('{{') === 0 || String(d) === delayNeedle;
      if (hit && delayHit) d = Math.ceil(d * boost);
      return orig.call(this, fn, d);
    }, orig);
  } catch (e) {}
})();
