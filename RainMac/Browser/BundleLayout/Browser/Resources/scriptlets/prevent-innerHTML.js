// name: prevent-innerHTML
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var selector = "{{1}}";
    var pattern = "{{2}}";
    var replacement = "{{3}}";
    if (rainUnreplaced(selector)) selector = '';
    if (rainUnreplaced(pattern)) pattern = '';
    var replace = !rainUnreplaced(replacement);
    var neg = false;
    if (pattern.charAt(0) === '!') {
      neg = true;
      pattern = pattern.slice(1);
    }
    var test = pattern ? rainValueTest(pattern) : function() { return true; };
    function affected(el, value) {
      if (selector) {
        try { if (!el || !el.matches || !el.matches(selector)) return false; }
        catch (e) { return false; }
      }
      var hit = test(value == null ? '' : String(value));
      return neg ? !hit : hit;
    }
    var proto = Element.prototype;
    var desc = Object.getOwnPropertyDescriptor(proto, 'innerHTML');
    if (!desc || typeof desc.get !== 'function' || typeof desc.set !== 'function') return;
    Object.defineProperty(proto, 'innerHTML', {
      configurable: true,
      enumerable: desc.enumerable,
      get: rainWrap(function() {
        var value = desc.get.call(this);
        // Ordinary replacements can only suppress HTML, never supply it.
        if (replace && affected(this, value)) return '';
        return value;
      }, desc.get),
      set: rainWrap(function(value) {
        if (affected(this, value)) return;
        desc.set.call(this, value);
      }, desc.set)
    });
  } catch (e) {}
})();
