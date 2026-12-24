// name: trusted-override-element-method
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var chain = "{{1}}";
    var selector = "{{2}}";
    var disposition = "{{3}}";
    if (!chain || rainUnreplaced(chain)) return;
    if (rainUnreplaced(selector)) selector = '';
    if (rainUnreplaced(disposition)) disposition = '';
    if (selector) {
      try { document.querySelector(selector); } catch (e) { return; }
    }
    var how = 'empty';
    var constant;
    if (disposition === 'throw') how = 'throw';
    else if (disposition === 'debug') how = 'debug';
    else if (disposition) {
      var parsed = rainParseConstant(disposition);
      var recognized = disposition === 'undefined' || disposition === 'null' || disposition === 'true' ||
        disposition === 'false' || disposition === '' || disposition === '[]' || disposition === '{}' ||
        disposition === 'noopFunc' || disposition === 'trueFunc' || disposition === 'falseFunc' ||
        disposition === 'throwFunc' || /^-?\d+$/.test(disposition) ||
        ((disposition.charAt(0) === '"' || disposition.charAt(0) === "'") &&
          disposition.charAt(disposition.length - 1) === disposition.charAt(0));
      if (!parsed.ok || !recognized) how = 'empty';
      else { how = 'constant'; constant = parsed.value; }
    }
    var parts = chain.split('.');
    var owner = window;
    for (var i = 0; i < parts.length - 1; i++) {
      if (owner == null) return;
      owner = owner[parts[i]];
    }
    if (owner == null) return;
    var name = parts[parts.length - 1];
    var orig = owner[name];
    if (typeof orig !== 'function') return;
    var wrapped = rainWrap(function() {
      var hit = true;
      if (selector) {
        try { hit = !!(this && this.matches && this.matches(selector)); }
        catch (e) { hit = false; }
      }
      if (!hit) return orig.apply(this, arguments);
      if (how === 'debug') return orig.apply(this, arguments);
      if (how === 'throw') throw new ReferenceError();
      if (how === 'constant') return constant;
      return undefined;
    }, orig);
    try {
      Object.defineProperty(owner, name, { configurable: true, writable: true, value: wrapped });
    } catch (e) {
      try { owner[name] = wrapped; } catch (e2) {}
    }
  } catch (e) {}
})();
