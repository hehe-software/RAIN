// name: no-window-open-if
// aliases: nowoif, window.open-defuser
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var needle = "{{1}}";
    var orig = window.open;
    window.open = rainWrap(function(url) {
      var s = String(url || '');
      var hit = !needle || needle.indexOf('{{') === 0 || s.indexOf(needle) !== -1;
      if (hit) return null;
      return orig.apply(this, arguments);
    }, orig);
  } catch (e) {}
})();
