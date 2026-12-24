// name: trusted-replace-outbound-text
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var chain = "{{1}}";
    var pattern = "{{2}}";
    var replacement = "{{3}}";
    var extra = rainExtraArgs(["{{4}}", "{{5}}", "{{6}}", "{{7}}", "{{8}}", "{{9}}"]);
    if (!chain || rainUnreplaced(chain)) return;
    if (rainUnreplaced(pattern)) pattern = '';
    if (rainUnreplaced(replacement)) replacement = '';
    if (replacement.indexOf('json:') === 0) {
      try {
        var decoded = JSON.parse(replacement.slice(5));
        replacement = typeof decoded === 'string' ? decoded : JSON.stringify(decoded);
      } catch (e) { return; }
    } else if (replacement.length > 2 && replacement.charAt(0) === '/' && replacement.charAt(replacement.length - 1) === '/') {
      replacement = replacement.slice(1, -1);
    }
    var condition = extra.condition;
    var encoding = extra.encoding;
    var stackNeedle = extra.stack;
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
    function stackOk() {
      if (!stackNeedle || rainUnreplaced(stackNeedle)) return true;
      var neg = stackNeedle.charAt(0) === '!';
      var needle = neg ? stackNeedle.slice(1) : stackNeedle;
      var stack = '';
      try { stack = (new Error()).stack || ''; } catch (e) {}
      var hit = rainValueTest(needle)(stack);
      return neg ? !hit : hit;
    }
    var wrapped = rainWrap(function() {
      var result = orig.apply(this, arguments);
      if (typeof result !== 'string' || !pattern || !stackOk()) return result;
      var text = result;
      if (encoding === 'base64') {
        try { text = atob(text); } catch (e) { return result; }
      }
      if (!rainIncludesOk(condition, text)) return result;
      var out = rainReplace(pattern, replacement, text);
      if (encoding === 'base64') {
        try { out = btoa(out); } catch (e) { return result; }
      }
      return out;
    }, orig);
    try {
      Object.defineProperty(owner, name, { configurable: true, writable: true, value: wrapped });
    } catch (e) {
      try { owner[name] = wrapped; } catch (e2) {}
    }
  } catch (e) {}
})();
