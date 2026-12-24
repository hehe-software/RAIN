// name: no-eval-if
// aliases: noeval-if
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var needle = "{{1}}";
    var orig = window.eval;
    window.eval = rainWrap(function(code) {
      var s = String(code || '');
      if (needle && needle.indexOf('{{') !== 0 && s.indexOf(needle) !== -1) return;
      return orig.call(this, code);
    }, orig);
  } catch (e) {}
})();
