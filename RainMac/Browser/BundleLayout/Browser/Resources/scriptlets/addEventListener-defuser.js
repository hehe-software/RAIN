// name: addEventListener-defuser
// aliases: aeld
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var typeN = "{{1}}";
    var needle = "{{2}}";
    var orig = EventTarget.prototype.addEventListener;
    EventTarget.prototype.addEventListener = rainWrap(function(type, listener, opts) {
      var t = String(type || '');
      var text = typeof listener === 'string' ? listener : (listener && listener.toString()) || '';
      var typeHit = !typeN || typeN.indexOf('{{') === 0 || t === typeN;
      var fnHit = !needle || needle.indexOf('{{') === 0 || text.indexOf(needle) !== -1;
      if (typeHit && fnHit) return;
      return orig.call(this, type, listener, opts);
    }, orig);
  } catch (e) {}
})();
