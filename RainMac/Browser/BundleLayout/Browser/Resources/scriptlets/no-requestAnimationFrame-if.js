// name: no-requestAnimationFrame-if
// aliases: norafif, prevent-requestAnimationFrame
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var needle = "{{1}}";
    if (rainUnreplaced(needle)) return;
    var neg = false;
    if (needle.charAt(0) === '!') {
      neg = true;
      needle = needle.slice(1);
    }
    var test = needle ? rainValueTest(needle) : function() { return true; };
    var orig = window.requestAnimationFrame;
    window.requestAnimationFrame = rainWrap(function(callback) {
      var text = typeof callback === 'string' ? callback : (callback && callback.toString()) || '';
      var hit = test(text);
      if (neg) hit = !hit;
      if (hit) return 0;
      return orig.apply(this, arguments);
    }, orig);
  } catch (e) {}
})();
