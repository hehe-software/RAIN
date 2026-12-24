// name: no-xhr-if
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var needle = "{{1}}";
    if (!needle || needle.indexOf('{{') === 0) needle = '';
    var re = null;
    if (needle.charAt(0) === '/' && needle.lastIndexOf('/') > 0) {
      var k = needle.lastIndexOf('/');
      try { re = new RegExp(needle.slice(1, k), needle.slice(k + 1)); } catch (e) {}
    }
    function blocked(u) {
      var s = String(u || '');
      if (!needle) return true;
      return re ? re.test(s) : s.indexOf(needle) !== -1;
    }
    var open = XMLHttpRequest.prototype.open;
    XMLHttpRequest.prototype.open = rainWrap(function(method, url) {
      if (blocked(url)) {
        this.open = function() {};
        this.send = function() {};
        return;
      }
      return open.apply(this, arguments);
    }, open);
  } catch (e) {}
})();
